import { isPlainObject as isRecord } from "./http-guards.ts";
import {
  GroupClaimRequestSchema,
  GroupClaimResponseSchema,
  GroupFenceRequestSchema,
  GroupFenceResponseSchema,
  GroupPublishRequestSchema,
  GroupPublishResponseSchema,
  type GroupAudienceMember,
  type GroupClaimFacts,
  type GroupFenceFacts,
  type GroupMemberKind,
  type GroupMembership,
  type GroupPublishFacts,
} from "../../../../packages/protocol/src/cloud-group.ts";
import { ChatViewError, type MatrixHttp, type MatrixHttpResponse } from "./chat-view.ts";
import { chatViewSessions } from "./chat-view-session.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import type { MasAuthority, MatrixDiagnostics, Rpc } from "./matrix-authority.ts";

export type CloudGroupOperation = "claim" | "fence" | "publish";

interface CloudGroupBinding {
  kind: "cloud";
  issuer: string;
  ownerMasUser: string;
  ownerPrincipal: string;
  agentPrincipal: string;
  userId: string;
}

export interface CloudGroupPlatformDeps {
  rpc: Rpc;
  mas: Pick<MasAuthority, "session" | "userMatrixId">;
  homeserverUrl(): string | undefined;
  fetch?: typeof fetch;
  now?: () => number;
  report?: MatrixDiagnostics;
}

export interface CloudGroupPlatformCall {
  operation: CloudGroupOperation;
  controller: string;
  digest: string;
  executor: string;
  binding: CloudGroupBinding;
  request: unknown;
}

interface MatrixEvent {
  type?: unknown;
  event_id?: unknown;
  sender?: unknown;
  state_key?: unknown;
  origin_server_ts?: unknown;
  content?: unknown;
}

interface Snapshot {
  state: MatrixEvent[];
  membershipEvents: Array<{ eventId: string; userId: string; membership: GroupMembership; streamPosition: number | null }>;
  observedToken: string | null;
  observedPosition: number | null;
  complete: boolean;
  readAt: number;
}

interface Classification {
  ownerPrincipal: string;
  agentPrincipal: string;
  users: Array<{ userId: string; kind: GroupMemberKind }>;
  usualCapabilities: Record<string, boolean>;
}

const ROOM = /^![!-~]{1,1023}$/u;
const EVENT = /^\$[!-~]{1,1023}$/u;
const USER = /^@[^:\s]+:\S+$/u;
const MEMBERSHIPS = new Set<GroupMembership>(["join", "invite", "leave", "ban", "knock"]);
const MEMBERS_HARD_MAX = 500;
const records = (value: unknown): Record<string, unknown>[] => Array.isArray(value) ? value.filter(isRecord) : [];

function unavailable(reason = "unavailable"): never {
  throw new CloudAuthorityError(503, reason);
}

function matrixPosition(token: string | null): number | null {
  if (!token) return null;
  const match = /^(?:s)?([0-9]+)/u.exec(token);
  const value = match ? Number(match[1]) : Number.NaN;
  return Number.isSafeInteger(value) && value >= 0 ? value : null;
}

function membershipOf(value: unknown): GroupMembership | null {
  return typeof value === "string" && MEMBERSHIPS.has(value as GroupMembership) ? value as GroupMembership : null;
}

function roomEventsFromSync(json: unknown, roomId: string): { events: MatrixEvent[]; limited: boolean } {
  if (!isRecord(json) || !isRecord(json.rooms)) return { events: [], limited: false };
  const joined = isRecord(json.rooms.join) ? json.rooms.join[roomId] : undefined;
  const left = isRecord(json.rooms.leave) ? json.rooms.leave[roomId] : undefined;
  const room = isRecord(joined) ? joined : isRecord(left) ? left : undefined;
  if (!isRecord(room)) return { events: [], limited: false };
  const state = isRecord(room.state) ? records(room.state.events) : [];
  const timeline = isRecord(room.timeline) ? records(room.timeline.events) : [];
  return { events: [...state, ...timeline], limited: isRecord(room.timeline) && room.timeline.limited === true };
}

function membershipEvents(events: MatrixEvent[], position: number | null) {
  const found = new Map<string, { eventId: string; userId: string; membership: GroupMembership; streamPosition: number | null }>();
  for (const event of events) {
    if (event.type !== "m.room.member" || typeof event.event_id !== "string" || !EVENT.test(event.event_id)
      || typeof event.state_key !== "string" || !USER.test(event.state_key) || !isRecord(event.content)) continue;
    const membership = membershipOf(event.content.membership);
    if (!membership) continue;
    const eventPosition = position;
    found.set(event.event_id, { eventId: event.event_id, userId: event.state_key, membership,
      streamPosition: eventPosition });
  }
  return [...found.values()];
}

async function expectJson(http: MatrixHttp, path: string, what: string, options?: Parameters<MatrixHttp>[2]): Promise<unknown> {
  let response: MatrixHttpResponse;
  try { response = await http("GET", path, options); }
  catch (error) {
    if (error instanceof ChatViewError) unavailable(error.reason);
    unavailable(`${what}_unavailable`);
  }
  if (response.status !== 200) unavailable(`${what}_${response.status >= 500 ? "5xx" : response.status}`);
  return response.json;
}

function roomState(json: unknown): MatrixEvent[] {
  if (!Array.isArray(json)) unavailable("room_state_shape");
  return json.filter(isRecord);
}

function eventShape(json: unknown): MatrixEvent {
  if (!isRecord(json)) unavailable("event_shape");
  return json;
}

function eventKind(event: MatrixEvent): GroupClaimFacts["eventKind"] {
  if (event.type === "m.room.redaction") return "redaction";
  if (event.type === "m.reaction") return "reaction";
  if (event.type !== "m.room.message" || !isRecord(event.content)) return "file";
  const relation = isRecord(event.content["m.relates_to"]) ? event.content["m.relates_to"] : {};
  if (relation.rel_type === "m.replace") return "edit";
  if (relation.rel_type === "m.thread") return "thread";
  if (event.content.msgtype === "m.notice") return "notice";
  return event.content.msgtype === "m.text" ? "text" : "file";
}

function relationOf(event: MatrixEvent): Record<string, unknown> {
  return isRecord(event.content) && isRecord(event.content["m.relates_to"]) ? event.content["m.relates_to"] : {};
}

function mentionsOf(event: MatrixEvent): { users: string[]; room: boolean } {
  const mentions = isRecord(event.content) && isRecord(event.content["m.mentions"]) ? event.content["m.mentions"] : {};
  return {
    users: Array.isArray(mentions.user_ids) ? mentions.user_ids.filter((id): id is string => typeof id === "string" && USER.test(id)) : [],
    room: mentions.room === true,
  };
}

function unique(values: string[]): string[] {
  return [...new Set(values)];
}

export function cloudGroupPlatform(deps: CloudGroupPlatformDeps) {
  const now = deps.now ?? Date.now;
  let sessions: { origin: string; value: ReturnType<typeof chatViewSessions> } | undefined;

  function sessionsFor(origin: string) {
    if (sessions?.origin !== origin) sessions = { origin, value: chatViewSessions({
      mas: deps.mas, rpc: deps.rpc, homeserverUrl: origin,
      ...(deps.fetch ? { fetch: deps.fetch } : {}), ...(deps.report ? { report: deps.report } : {}), now,
    }) };
    return sessions.value;
  }

  async function snapshot(http: MatrixHttp, roomId: string, since: string | null): Promise<Snapshot> {
    const filter = JSON.stringify({ presence: { types: [] }, account_data: { types: [] }, room: {
      rooms: [roomId], ephemeral: { types: [] }, account_data: { types: [] },
      state: { types: ["m.room.member"], lazy_load_members: false },
      timeline: { limit: MEMBERS_HARD_MAX, types: ["m.room.member"], lazy_load_members: false },
    } });
    const syncJson = await expectJson(http, "/_matrix/client/v3/sync", "sync", {
      query: { filter, timeout: "0", set_presence: "offline", ...(since ? { since } : {}) },
      ...(since ? { sinceSync: true } : {}),
    });
    const observedToken = isRecord(syncJson) && typeof syncJson.next_batch === "string" ? syncJson.next_batch : null;
    const observedPosition = matrixPosition(observedToken);
    const streamed = roomEventsFromSync(syncJson, roomId);
    const state = roomState(await expectJson(http,
      `/_matrix/client/v3/rooms/${encodeURIComponent(roomId)}/state`, "room_state"));
    const stateMembership = state.filter((event) => event.type === "m.room.member");
    const rawEvents = membershipEvents([...streamed.events, ...stateMembership], observedPosition);
    const complete = !streamed.limited && observedPosition !== null
      && stateMembership.length <= MEMBERS_HARD_MAX && rawEvents.length <= MEMBERS_HARD_MAX;
    const events = rawEvents.slice(0, MEMBERS_HARD_MAX);
    return { state, membershipEvents: events, observedToken, observedPosition, complete, readAt: now() };
  }

  async function observe(call: CloudGroupPlatformCall, ownerUserId: string, snapshotValue: Snapshot) {
    return deps.rpc("cloud_group_audience_observe", {
      p_controller: call.controller, p_executor: call.executor, p_credential_digest: call.digest,
      p_agent_user: call.binding.userId, p_owner_user: ownerUserId,
      p_room: (call.request as { roomId: string }).roomId, p_events: snapshotValue.membershipEvents,
      p_observed_stream_position: snapshotValue.observedPosition,
      p_facts_stream_position: snapshotValue.observedPosition,
      p_observed_stream_token: snapshotValue.observedToken,
      p_facts_stream_token: snapshotValue.observedToken,
    }) as Promise<{ audienceEpoch: number }>;
  }

  return async (call: CloudGroupPlatformCall): Promise<unknown> => {
    const schema = call.operation === "claim" ? GroupClaimRequestSchema
      : call.operation === "fence" ? GroupFenceRequestSchema : GroupPublishRequestSchema;
    const parsed = schema.safeParse(call.request);
    if (!parsed.success || call.binding.kind !== "cloud" || parsed.data.agentUserId !== call.binding.userId
      || !ROOM.test(parsed.data.roomId)) throw new CloudAuthorityError(400, "invalid");
    const request = parsed.data;
    try {
    const originValue = deps.homeserverUrl();
    if (!originValue) unavailable("not_configured");
    let origin: URL;
    try { origin = new URL(originValue); } catch { unavailable("not_configured"); }
    if (origin.protocol !== "https:" || origin.pathname !== "/" || origin.search || origin.hash) unavailable("not_configured");
    const session = sessionsFor(origin.origin);
    const owner = { principal: call.binding.ownerPrincipal, issuer: call.binding.issuer, masUser: call.binding.ownerMasUser };
    const ownerUserId = await session.matrixUserId(owner);
    const http = session.http(owner);

    // Read the durable epoch/token first, then consume membership-stream deltas
    // and one authoritative current-state snapshot. This removes the bounded
    // history window while preserving the claim ordering and monotonic epoch.
    const epochBefore = await deps.rpc("cloud_group_epoch_read", {
      p_controller: call.controller, p_executor: call.executor, p_credential_digest: call.digest,
      p_agent_user: call.binding.userId, p_room: request.roomId,
    }) as { audienceEpoch?: unknown; observedStreamToken?: unknown };
    if (!Number.isSafeInteger(epochBefore?.audienceEpoch) || Number(epochBefore.audienceEpoch) < 0
      || !(epochBefore.observedStreamToken === null || typeof epochBefore.observedStreamToken === "string")) unavailable("epoch_shape");
    const current = await snapshot(http, request.roomId, epochBefore.observedStreamToken);
    const observed = await observe(call, ownerUserId, current);
    if (!Number.isSafeInteger(observed?.audienceEpoch) || observed.audienceEpoch < 0) unavailable("epoch_shape");

    const states = current.state.filter((event) => event.type === "m.room.member"
      && typeof event.state_key === "string" && USER.test(event.state_key) && isRecord(event.content));
    const stateByUser = new Map(states.map((event) => [event.state_key as string, membershipOf((event.content as Record<string, unknown>).membership) ?? "leave"]));
    const audienceRaw = states.filter((event) => event.state_key !== ownerUserId && event.state_key !== call.binding.userId);
    const audienceComplete = current.complete && audienceRaw.length <= 100;
    const audience = audienceRaw.slice(0, 100);

    let trigger: MatrixEvent | null = null;
    let replySender: string | null = null;
    let mentionUsers: string[] = [];
    if (call.operation === "claim") {
      trigger = eventShape(await expectJson(http,
        `/_matrix/client/v3/rooms/${encodeURIComponent(request.roomId)}/event/${encodeURIComponent(request.eventId)}`, "event"));
      const relation = relationOf(trigger);
      const reply = isRecord(relation["m.in_reply_to"]) ? relation["m.in_reply_to"] : {};
      if (typeof reply.event_id === "string" && EVENT.test(reply.event_id)) {
        const target = eventShape(await expectJson(http,
          `/_matrix/client/v3/rooms/${encodeURIComponent(request.roomId)}/event/${encodeURIComponent(reply.event_id)}`, "reply_event"));
        replySender = typeof target.sender === "string" && USER.test(target.sender) ? target.sender : null;
      }
      mentionUsers = mentionsOf(trigger).users;
    }

    const userIds = unique([ownerUserId, call.binding.userId, ...audience.map((event) => String(event.state_key)),
      ...(trigger && typeof trigger.sender === "string" ? [trigger.sender] : []), ...(replySender ? [replySender] : []), ...mentionUsers]);
    const classified = await deps.rpc("cloud_group_classify", {
      p_controller: call.controller, p_executor: call.executor, p_credential_digest: call.digest,
      p_agent_user: call.binding.userId, p_owner_user: ownerUserId, p_users: userIds,
    }) as Classification;
    if (!isRecord(classified) || classified.ownerPrincipal !== call.binding.ownerPrincipal
      || classified.agentPrincipal !== call.binding.agentPrincipal || !Array.isArray(classified.users)
      || !isRecord(classified.usualCapabilities)) unavailable("classification_shape");
    const kindByUser = new Map(classified.users.map((entry) => [entry.userId, entry.kind]));
    const members: GroupAudienceMember[] = audience.map((event) => ({
      userId: String(event.state_key), membership: stateByUser.get(String(event.state_key)) ?? "leave",
      kind: (kindByUser.get(String(event.state_key)) ?? "human") as GroupAudienceMember["kind"],
    }));
    const common = {
      roomId: request.roomId, eventId: request.eventId, agentUserId: request.agentUserId,
      encrypted: current.state.some((event) => event.type === "m.room.encryption" && (event.state_key ?? "") === ""),
      agentMembership: stateByUser.get(call.binding.userId) ?? "leave",
      ownerMembership: stateByUser.get(ownerUserId) ?? "leave",
      // A bounded history/state fallback is not an authoritative complete read.
      // Mark both positions unknown so claim/publish/fence all fail closed under
      // the contract's one freshness rule; in particular the fence must not
      // proceed merely because an overflow hid the join that should bump epoch.
      freshness: current.complete ? { source: "authoritative" as const }
        : { source: "projected" as const, observedStreamPosition: null, factsStreamPosition: null },
    };

    let facts: GroupClaimFacts | GroupFenceFacts | GroupPublishFacts;
    if (call.operation === "claim") {
      const sender = typeof trigger?.sender === "string" ? trigger.sender : "";
      const mentions = mentionsOf(trigger as MatrixEvent);
      const replyKind = replySender === call.binding.userId ? "self"
        : replySender && kindByUser.get(replySender) === "owner_agent" ? "own_agent"
        : replySender && kindByUser.get(replySender) === "other_agent" ? "other_agent"
        : replySender && kindByUser.get(replySender) === "app_bot" ? "app_bot"
        : replySender ? "person" : "none";
      facts = { ...common,
        senderKind: (kindByUser.get(sender) ?? "human") as GroupMemberKind,
        senderVerified: true, eventKind: eventKind(trigger as MatrixEvent),
        mentionsAgent: mentions.users.includes(call.binding.userId),
        mentionsOtherOwnAgent: mentions.users.some((id) => id !== call.binding.userId && kindByUser.get(id) === "owner_agent"),
        mentionsRoom: mentions.room, replyTarget: replyKind, eventAlreadyInvoked: false,
        members, audienceComplete, audienceEpoch: observed.audienceEpoch,
      };
      const result = await deps.rpc("cloud_group_claim", {
        p_controller: call.controller, p_executor: call.executor, p_credential_digest: call.digest,
        p_request: request, p_facts: facts, p_capabilities: classified.usualCapabilities,
        p_membership_read_at: current.readAt,
      });
      const response = GroupClaimResponseSchema.safeParse(result);
      if (!response.success) unavailable("claim_response_shape");
      return response.data;
    }
    if (call.operation === "fence") {
      const fenceRequest = GroupFenceRequestSchema.parse(request);
      facts = { ...common, effect: fenceRequest.effect, invocationProfile: "full",
        claimEpoch: Number(epochBefore.audienceEpoch), audienceEpoch: observed.audienceEpoch,
        ...(fenceRequest.childRunId ? { childRunId: fenceRequest.childRunId } : {}) };
      const result = await deps.rpc("cloud_group_fence", {
        p_controller: call.controller, p_executor: call.executor, p_credential_digest: call.digest,
        p_request: request, p_facts: facts,
      });
      const response = GroupFenceResponseSchema.safeParse(result);
      if (!response.success) unavailable("fence_response_shape");
      return response.data;
    }
    const publishRequest = GroupPublishRequestSchema.parse(request);
    facts = { ...common, profileClaimed: "full", profileUsed: publishRequest.profileUsed,
      members, audienceComplete, claimEpoch: Number(epochBefore.audienceEpoch), audienceEpoch: observed.audienceEpoch };
    const result = await deps.rpc("cloud_group_publish", {
      p_controller: call.controller, p_executor: call.executor, p_credential_digest: call.digest,
      p_request: request, p_facts: facts, p_membership_read_at: current.readAt,
    });
    const response = GroupPublishResponseSchema.safeParse(result);
    if (!response.success) unavailable("publish_response_shape");
    return response.data;
    } catch (error) {
      const readerFailure = error instanceof ChatViewError && error.status === 503
        || error instanceof CloudAuthorityError && error.status === 503 && (error.reason === "not_configured"
          || /^(?:sync|room_state|event|reply_event|session_|user_id_|homeserver_)/u.test(error.reason ?? ""));
      if (call.operation !== "fence" || !readerFailure) throw error;
      const result = await deps.rpc("cloud_group_membership_unknown", {
        p_controller: call.controller, p_executor: call.executor, p_credential_digest: call.digest, p_request: request,
      });
      const response = GroupFenceResponseSchema.safeParse(result);
      if (!response.success) unavailable("fence_response_shape");
      return response.data;
    }
  };
}
