import { MatrixAuthorityError, unavailable, type Rpc } from "./matrix-authority.ts";
import { CompanyAIHandlerError } from "./company-ai-identity.ts";
import { UUID_LOWER_RE as UUID, isPlainObject as isObject } from "./http-guards.ts";

// The authoritative Matrix re-fetch for Company AI intake and company-board
// evidence. The controller only claims (executor|company+channel, room, event);
// every fact used by SQL is derived here from Synapse's own copy and the
// platform's read-only fact function. Nothing in the controller body is trusted.
//
// Two Synapse reads, both on the dedicated room-verifier bearer:
//   * the admin room-state snapshot proves the immutable channel binding
//     (`io.atum.company_channel.v1` create content) and current sender/agent
//     membership;
//   * the zero-window admin event-context read returns the exact event, its
//     stream position and the room state at that event. The sender must be
//     joined in both snapshots, and both snapshots must retain the frozen
//     company-channel `shared` history scope. A missing event is a 404; every
//     other failure is unavailable.
// A mismatch fails closed before SQL sees a fact.

const ROOM = /^![!-9;-~]{1,255}:[!-~]{1,255}$/u;
const EVENT = /^\$[!-~]{1,1023}$/u;
const USER = /^@[!-9;-~]{1,255}:[!-~]{1,255}$/u;
const MEMBER_REF = /^[A-Za-z0-9_-]{43}$/u;
const DIGEST = /^[a-f0-9]{64}$/u;
const CHANNEL_ROOM_TYPE = "io.atum.company_channel.v1";
// The create content nests the ids under this key (atum-app apps/desktop/shared/matrix-company-channel-room.ts
// MATRIX_COMPANY_CHANNEL_BINDING; the room manager creates rooms with exactly that shape).
const CHANNEL_BINDING = "io.atum.company_channel";
const GROUP_ROOM_TYPE = "io.atum.company_conversation.v1";
const GROUP_BINDING = "io.atum.company_conversation";
interface VerifiedChannelBinding { companyId: string; channelId: string; participantSetDigest?: string }
const sameChannelBinding = (a: VerifiedChannelBinding, b: VerifiedChannelBinding) =>
  a.companyId === b.companyId && a.channelId === b.channelId && a.participantSetDigest === b.participantSetDigest;
const SHARED_HISTORY = "shared";
const asArray = (value: unknown): unknown[] => Array.isArray(value) ? value : [];
const positive = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 1;
const nonNegative = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 0;

export interface CompanyVerifiedSynapse {
  roomState(roomId: string): Promise<unknown | null>;
  roomEvent(roomId: string, eventId: string): Promise<unknown | null>;
}

export interface CompanyVerifiedEventDeps {
  rpc: Rpc;
  synapse: CompanyVerifiedSynapse;
}

type Refusal = "denied" | "invalid" | "unavailable";

function refuse(code: Refusal): never {
  if (code === "unavailable") throw unavailable("mas_unavailable");
  throw new MatrixAuthorityError(code === "denied" ? 403 : 400);
}

function stateEvents(state: unknown): Record<string, unknown>[] {
  if (!isObject(state) || !Array.isArray(state.state) || state.state.length > 512) refuse("unavailable");
  return asArray(state.state).filter(isObject);
}

/** Parse the immutable binding candidate. Each caller must match the authoritative SQL room
 * binding before accepting any facts. A group origin uses its original ID, even in pre-adoption events. */
export function verifiedChannelBinding(state: unknown, roomId: string, historical = false): VerifiedChannelBinding | null {
  if (!ROOM.test(roomId)) return null;
  let events: Record<string, unknown>[];
  try { events = stateEvents(state); } catch (error) {
    // An oversized or unreadable snapshot is a dependency failure, not a
    // binding mismatch. Rethrow its 503 so callers never downgrade an
    // unavailable room-state read into 403 denied.
    if (error instanceof MatrixAuthorityError) throw error;
    return null;
  }
  let binding: VerifiedChannelBinding | null = null;
  for (const event of events) {
    if (event.type === "m.room.tombstone") return null;
    if (event.type !== "m.room.create" || event.state_key !== "") continue;
    if (binding) return null;
    const content = isObject(event.content) ? event.content : null;
    if (content?.type === GROUP_ROOM_TYPE) {
      const ids = content[GROUP_BINDING];
      if (content.room_version !== "11" || !USER.test(String(event.sender))
        || content.predecessor !== undefined || content.additional_creators !== undefined
        || !isObject(ids) || Object.keys(ids).sort().join(",") !== "companyId,conversationId,conversationKind,participantSetDigest"
        || ids.conversationKind !== "group_dm" || !UUID.test(String(ids.companyId))
        || !UUID.test(String(ids.conversationId)) || !DIGEST.test(String(ids.participantSetDigest))) return null;
      if (!historical) {
        const markers = events.filter(item => item.type === "io.atum.company_channel_adoption" && item.state_key === "");
        const marker = markers[0];
        if (markers.length !== 1 || marker?.sender !== event.sender || !isObject(marker?.content)
          || marker.content.channelId !== ids.conversationId
          || marker.content.participantSetDigest !== ids.participantSetDigest) return null;
      }
      binding = { companyId: String(ids.companyId), channelId: String(ids.conversationId),
        participantSetDigest: String(ids.participantSetDigest) };
      continue;
    }
    const ids = content && isObject(content[CHANNEL_BINDING]) ? content[CHANNEL_BINDING] as Record<string, unknown> : null;
    if (!content || content.type !== CHANNEL_ROOM_TYPE || !ids
      || typeof ids.companyId !== "string" || !UUID.test(ids.companyId)
      || typeof ids.channelId !== "string" || !UUID.test(ids.channelId)) return null;
    binding = { companyId: ids.companyId, channelId: ids.channelId };
  }
  return binding;
}

function memberJoined(events: Record<string, unknown>[], userId: string): boolean {
  let joined = false;
  for (const event of events) {
    if (event.type !== "m.room.member" || event.state_key !== userId) continue;
    const content = isObject(event.content) ? event.content : null;
    joined = content?.membership === "join";
  }
  return joined;
}

function sharedHistory(events: Record<string, unknown>[]): boolean {
  let shared = false;
  let found = false;
  for (const event of events) {
    if (event.type !== "m.room.history_visibility" || event.state_key !== "") continue;
    if (found) return false;
    found = true;
    const content = isObject(event.content) ? event.content : null;
    shared = content?.history_visibility === SHARED_HISTORY;
  }
  return found && shared;
}

function positionOf(token: unknown): number | null {
  if (typeof token !== "string" || token.length > 1024) return null;
  const match = /^[st]?([0-9]+)/u.exec(token);
  const value = match ? Number(match[1]) : Number.NaN;
  return Number.isSafeInteger(value) && value >= 0 ? value : null;
}

interface NormalizedEvent {
  eventId: string; roomId: string; sender: string; type: string;
  msgtype: string | null; content: Record<string, unknown>;
  originServerTs: number; relation: "top_level" | "thread";
  threadRootEventId: string; inReplyToEventId: string | null;
  mentionedUserIds: string[]; redacted: boolean; edited: boolean;
  endPosition: number;
}

function relationOf(content: Record<string, unknown>): Record<string, unknown> {
  return isObject(content["m.relates_to"]) ? content["m.relates_to"] : {};
}

function normalizedEvent(context: unknown, roomId: string, eventId: string): NormalizedEvent {
  if (!isObject(context) || !isObject(context.event)) refuse("unavailable");
  const event = context.event;
  if (event.room_id !== roomId || event.event_id !== eventId || typeof event.sender !== "string"
    || !USER.test(event.sender) || typeof event.type !== "string" || !isObject(event.content)
    || !nonNegative(event.origin_server_ts) || event.state_key !== undefined) refuse("denied");
  const end = positionOf(context.end);
  if (end === null) refuse("unavailable");
  const content = event.content;
  const relation = relationOf(content);
  const reply = isObject(relation["m.in_reply_to"]) ? relation["m.in_reply_to"] : {};
  if ((relation.room_id !== undefined && relation.room_id !== roomId)
    || (reply.room_id !== undefined && reply.room_id !== roomId)) refuse("denied");
  const inReplyTo = typeof reply.event_id === "string" && EVENT.test(reply.event_id) ? reply.event_id : null;
  const threaded = relation.rel_type === "m.thread";
  if (threaded && (typeof relation.event_id !== "string" || !EVENT.test(relation.event_id)
    || relation.event_id === eventId)) refuse("denied");
  const mentions = isObject(content["m.mentions"]) ? content["m.mentions"] : {};
  const mentionedUserIds = Array.isArray(mentions.user_ids)
    ? mentions.user_ids.filter((value): value is string => typeof value === "string" && USER.test(value)) : [];
  if (Array.isArray(mentions.user_ids) && mentionedUserIds.length !== mentions.user_ids.length) refuse("denied");
  return {
    eventId, roomId, sender: event.sender, type: event.type,
    msgtype: typeof content.msgtype === "string" ? content.msgtype : null,
    content, originServerTs: event.origin_server_ts,
    relation: threaded ? "thread" : "top_level",
    threadRootEventId: threaded ? String(relation.event_id) : eventId,
    inReplyToEventId: inReplyTo,
    mentionedUserIds, redacted: isObject(event.unsigned) && event.unsigned.redacted_because !== undefined,
    edited: relation.rel_type === "m.replace",
    endPosition: end,
  };
}

/** One more authoritative read for the thread root or the reply target. */
async function verifiedParent(
  synapse: CompanyVerifiedSynapse, roomId: string, eventId: string, what: "root" | "reply",
  expectedBinding: VerifiedChannelBinding,
): Promise<void> {
  let context: unknown | null;
  try { context = await synapse.roomEvent(roomId, eventId); }
  catch { throw unavailable("mas_unavailable"); }
  if (context === null) refuse("denied");
  const parent = normalizedEvent(context, roomId, eventId);
  const state = stateEvents(context);
  const binding = verifiedChannelBinding({ state }, roomId, true);
  if (parent.type !== "m.room.message" || parent.msgtype !== "m.text" || parent.edited
    || parent.redacted || parent.roomId !== roomId || !binding
    || !sameChannelBinding(binding, expectedBinding)
    || !sharedHistory(state) || !memberJoined(state, parent.sender)) refuse("denied");
  if (what === "root" && parent.relation !== "top_level") refuse("denied");
}

/** Verify thread root and reply target concurrently while preserving root-before-reply error precedence. */
async function verifiedParents(
  synapse: CompanyVerifiedSynapse,
  roomId: string,
  event: Pick<NormalizedEvent, "relation" | "threadRootEventId" | "inReplyToEventId">,
  expectedBinding: VerifiedChannelBinding,
): Promise<void> {
  const checks: Array<Promise<void>> = [];
  if (event.relation === "thread") {
    checks.push(verifiedParent(synapse, roomId, event.threadRootEventId, "root", expectedBinding));
  }
  if (event.inReplyToEventId) {
    checks.push(verifiedParent(synapse, roomId, event.inReplyToEventId, "reply", expectedBinding));
  }
  if (checks.length === 0) return;
  const outcomes = await Promise.allSettled(checks);
  for (const outcome of outcomes) {
    if (outcome.status === "rejected") throw outcome.reason;
  }
}

interface AiFacts {
  companyId: string; channelId: string; roomId: string;
  senderPrincipal: string; senderMemberRef: string; senderUserId: string;
  agentPrincipal: string; agentUserId: string;
  requesterMembershipEpoch: number; channelAdmissionGeneration: number;
  authorityGeneration: number; channelGeneration: number;
}

function aiFacts(value: unknown): AiFacts {
  if (!isObject(value) || value.schemaVersion !== 1 || value.roomId === undefined
    || !UUID.test(String(value.companyId)) || !UUID.test(String(value.channelId))
    || !ROOM.test(String(value.roomId)) || !UUID.test(String(value.senderPrincipal))
    || !MEMBER_REF.test(String(value.senderMemberRef)) || !USER.test(String(value.senderUserId))
    || !UUID.test(String(value.agentPrincipal)) || !USER.test(String(value.agentUserId))
    || !positive(value.requesterMembershipEpoch) || !positive(value.channelAdmissionGeneration)
    || !positive(value.authorityGeneration) || !positive(value.channelGeneration)) refuse("unavailable");
  return value as unknown as AiFacts;
}

interface BoardFacts {
  companyId: string; channelId: string; roomId: string;
  memberPrincipal: string; memberRef: string; senderUserId: string;
  agentPrincipal: string; agentUserId: string; senderRole: "owner" | "admin" | "member";
  admissionGeneration: number; authorityGeneration: number; channelGeneration: number;
  observedStreamPosition: number; factsStreamPosition: number;
  scopeDigest: string; cardAssignee: boolean;
}

function boardFacts(value: unknown): BoardFacts {
  if (!isObject(value) || value.schemaVersion !== 1
    || !UUID.test(String(value.companyId)) || !UUID.test(String(value.channelId))
    || !ROOM.test(String(value.roomId)) || !UUID.test(String(value.memberPrincipal))
    || !MEMBER_REF.test(String(value.memberRef)) || !USER.test(String(value.senderUserId))
    || !UUID.test(String(value.agentPrincipal)) || !USER.test(String(value.agentUserId))
    || !["owner", "admin", "member"].includes(String(value.senderRole))
    || !positive(value.admissionGeneration) || !positive(value.authorityGeneration)
    || !positive(value.channelGeneration) || !nonNegative(value.observedStreamPosition)
    || !nonNegative(value.factsStreamPosition) || !DIGEST.test(String(value.scopeDigest))
    || typeof value.cardAssignee !== "boolean") refuse("unavailable");
  return value as unknown as BoardFacts;
}

async function roomAndEvent(
  deps: CompanyVerifiedEventDeps, roomId: string, eventId: string,
): Promise<{ currentState: Record<string, unknown>[]; eventState: Record<string, unknown>[]; event: NormalizedEvent }> {
  if (!ROOM.test(roomId) || !EVENT.test(eventId)) refuse("invalid");
  const [stateOutcome, contextOutcome] = await Promise.allSettled([
    deps.synapse.roomState(roomId),
    deps.synapse.roomEvent(roomId, eventId),
  ]);
  if (stateOutcome.status === "rejected") throw unavailable("mas_unavailable");
  if (stateOutcome.value === null) refuse("denied");
  if (contextOutcome.status === "rejected") throw unavailable("mas_unavailable");
  if (contextOutcome.value === null) refuse("denied");
  return {
    currentState: stateEvents(stateOutcome.value),
    eventState: stateEvents(contextOutcome.value),
    event: normalizedEvent(contextOutcome.value, roomId, eventId),
  };
}

export interface CompanyAIVerifiedEventInput {
  executorId: string; roomId: string; eventId: string;
  controller: string; credentialDigest: string;
  mode?: "mention" | "proactive";
}

/** The intake reader. Returns the frozen CompanyAIVerifiedEvent facts. */
export function companyAIEventReader(deps: CompanyVerifiedEventDeps) {
  return async function readCompanyAIEvent(input: CompanyAIVerifiedEventInput): Promise<unknown> {
    // Diagnostics (owner 11-03: every real mention refused): which check refused, never event content or ids.
    let stage = "input";
    const deny = (check: string): never => { stage = check; throw new CompanyAIHandlerError(403, "denied"); };
    try {
      if (!UUID.test(input.executorId) || !UUID.test(input.controller) || !DIGEST.test(input.credentialDigest))
        throw new CompanyAIHandlerError(400, "invalid");
      stage = "room_reads";
      const { currentState, eventState, event } = await roomAndEvent(deps, input.roomId, input.eventId);
      stage = "checks";
      const binding = verifiedChannelBinding({ state: currentState }, input.roomId);
      const eventBinding = verifiedChannelBinding({ state: eventState }, input.roomId, true);
      if (!binding) deny("binding_current");
      if (!eventBinding) deny("binding_at_event");
      if (!sameChannelBinding(eventBinding!, binding!)) deny("binding_mismatch");
      if (event.type !== "m.room.message" || event.msgtype !== "m.text") deny("message_type");
      if (event.edited || event.redacted) deny("edited_or_redacted");
      if (!sharedHistory(currentState)) deny("history_current");
      if (!sharedHistory(eventState)) deny("history_at_event");
      if (!memberJoined(eventState, event.sender)) deny("sender_not_joined_at_event");
      if (!memberJoined(currentState, event.sender)) deny("sender_not_joined_now");
      if (!binding || !eventBinding) throw new CompanyAIHandlerError(403, "denied");
      stage = "facts";
      const facts = aiFacts(await deps.rpc("company_ai_verified_facts", {
        p_controller: input.controller, p_credential_digest: input.credentialDigest,
        p_executor: input.executorId, p_room: input.roomId, p_sender_user: event.sender,
      }));
      if (facts.roomId !== input.roomId || facts.senderUserId !== event.sender
        || facts.companyId !== binding.companyId || facts.channelId !== binding.channelId) deny("facts_mismatch");
      if (facts.senderPrincipal === facts.agentPrincipal) deny("sender_is_agent");
      if (!memberJoined(currentState, facts.agentUserId)) deny("agent_not_joined");
      if ((input.mode === "proactive") === event.mentionedUserIds.includes(facts.agentUserId)) deny("mention_mismatch");
      stage = "parents";
      await verifiedParents(deps.synapse, input.roomId, event, binding);
      const position = Math.max(event.endPosition, 0);
      return {
        schemaVersion: 1, companyId: facts.companyId, channelId: facts.channelId,
        roomId: input.roomId, eventId: input.eventId,
        threadRootEventId: event.threadRootEventId, inReplyToEventId: event.inReplyToEventId,
        senderPrincipal: facts.senderPrincipal, senderMemberRef: facts.senderMemberRef,
        senderUserId: facts.senderUserId, agentPrincipal: facts.agentPrincipal, agentUserId: facts.agentUserId,
        relation: event.relation, eventType: "m.room.message", messageType: "m.text",
        original: true, mentionedAgent: input.mode !== "proactive",
        requesterMembershipEpoch: facts.requesterMembershipEpoch,
        channelAdmissionGeneration: facts.channelAdmissionGeneration,
        authorityGeneration: facts.authorityGeneration, channelGeneration: facts.channelGeneration,
        observedStreamPosition: position, factsStreamPosition: position,
      };
    } catch (error) {
      console.warn(JSON.stringify({ event: "company_ai_intake_refused", stage,
        status: error instanceof CompanyAIHandlerError || error instanceof MatrixAuthorityError ? error.status : 0,
        reason: error instanceof MatrixAuthorityError ? (error.reason ?? (error as { code?: unknown }).code ?? null)
          : error instanceof CompanyAIHandlerError ? error.code : error instanceof Error ? error.name : typeof error }));
      if (error instanceof CompanyAIHandlerError) throw error;
      if (error instanceof MatrixAuthorityError) {
        throw new CompanyAIHandlerError(error.status === 403 ? 403 : error.status === 400 ? 400 : 503,
          error.status === 403 ? "denied" : error.status === 400 ? "invalid" : "unavailable");
      }
      throw new CompanyAIHandlerError(503, "unavailable");
    }
  };
}

type AcceptanceKind = "explicit_self" | "structured_action" | "owner_admin_assignment"
  | "peer_request" | "ambiguous" | "status_update" | "completion" | "redacted";

function acceptanceKind(proposal: Record<string, unknown>, role: BoardFacts["senderRole"],
  memberRef: string, assignee: boolean, redacted: boolean): AcceptanceKind {
  if (redacted) return "redacted";
  const owners = Array.isArray(proposal.owners)
    ? proposal.owners.filter((value): value is string => typeof value === "string") : [];
  const namesSelf = owners.includes(memberRef) || proposal.primaryOwner === memberRef;
  const namesOwner = owners.length > 0 || proposal.primaryOwner !== undefined;
  if (proposal.status === "done") {
    if (role === "owner" || role === "admin" || assignee) return "completion";
    return "status_update";
  }
  if (namesSelf) return "explicit_self";
  if (namesOwner && (role === "owner" || role === "admin")) return "owner_admin_assignment";
  if (proposal.status !== undefined) return "status_update";
  if (namesOwner) return "peer_request";
  return "ambiguous";
}

/** The board evidence verifier. Returns the exact 16-key verified fact object. */
export function companyBoardEvidenceVerifier(deps: CompanyVerifiedEventDeps) {
  return async function verify(input: unknown, auth: { controller: string; credentialDigest: string },
    source?: { room: string; event: string }): Promise<Record<string, unknown>> {
    try {
      if (!isObject(input) || !UUID.test(auth.controller) || !DIGEST.test(auth.credentialDigest)
        || !UUID.test(String(input.companyId)) || !UUID.test(String(input.channelId))
        || typeof input.eventId !== "string" || !EVENT.test(input.eventId)) refuse("invalid");
      const companyId = String(input.companyId), channelId = String(input.channelId);
      const cardId = typeof input.cardId === "string" && UUID.test(input.cardId) ? input.cardId : null;
      // The frozen request cannot name a room: the platform resolves the one
      // ready channel binding, then the Shell verifies that room in Synapse.
      const room = roomFacts(await deps.rpc("company_board_verified_room", {
        p_controller: auth.controller, p_credential_digest: auth.credentialDigest,
        p_company: companyId, p_channel: channelId,
      }));
      if (source && (source.room !== room.roomId || source.event !== input.eventId))
        throw new MatrixAuthorityError(403);
      const { currentState, eventState, event } = await roomAndEvent(deps, room.roomId, input.eventId);
      const binding = verifiedChannelBinding({ state: currentState }, event.roomId);
      const eventBinding = verifiedChannelBinding({ state: eventState }, event.roomId, true);
      if (!binding || binding.companyId !== companyId || binding.channelId !== channelId
        || room.companyId !== companyId || room.channelId !== channelId
        || !eventBinding || !sameChannelBinding(eventBinding, binding)
        || !sharedHistory(currentState) || !sharedHistory(eventState)
        || !memberJoined(eventState, event.sender) || !memberJoined(currentState, event.sender)
        || !memberJoined(currentState, room.agentUserId))
        throw new MatrixAuthorityError(403);
      const facts = boardFacts(await deps.rpc("company_board_verified_facts", {
        p_controller: auth.controller, p_credential_digest: auth.credentialDigest,
        p_company: companyId, p_channel: channelId, p_room: event.roomId,
        p_sender_user: event.sender, p_card: cardId,
      }));
      if (facts.companyId !== companyId || facts.channelId !== channelId || facts.roomId !== event.roomId
        || facts.senderUserId !== event.sender || facts.memberPrincipal === facts.agentPrincipal
        || facts.agentPrincipal !== room.agentPrincipal || facts.agentUserId !== room.agentUserId)
        throw new MatrixAuthorityError(403);
      if (!event.redacted && (event.type !== "m.room.message" || event.msgtype !== "m.text" || event.edited))
        throw new MatrixAuthorityError(403);
      if (event.redacted && event.type !== "m.room.message")
        throw new MatrixAuthorityError(403);
      if (source && (event.redacted || !event.mentionedUserIds.includes(room.agentUserId)))
        throw new MatrixAuthorityError(403);
      await verifiedParents(deps.synapse, event.roomId, event, binding);
      const proposal = isObject(input.proposal) ? input.proposal : {};
      const kind = source ? 'explicit_self'
        : acceptanceKind(proposal, facts.senderRole, facts.memberRef, facts.cardAssignee, event.redacted);
      const observed = Math.max(event.endPosition, facts.observedStreamPosition);
      return {
        companyId, channelId, eventId: input.eventId,
        threadRootEventId: event.threadRootEventId,
        memberPrincipal: facts.memberPrincipal, memberRef: facts.memberRef,
        agentPrincipal: facts.agentPrincipal,
        acceptanceKind: kind, admissionGeneration: facts.admissionGeneration,
        authorityGeneration: facts.authorityGeneration, channelGeneration: facts.channelGeneration,
        observedStreamPosition: observed, factsStreamPosition: Math.max(observed, facts.factsStreamPosition),
        scopeDigest: facts.scopeDigest, at: new Date(event.originServerTs).toISOString(),
        revisionEventId: null,
      };
    } catch (error) {
      if (error instanceof MatrixAuthorityError) throw error;
      throw unavailable("mas_unavailable");
    }
  };
}

interface BoardRoomFacts {
  companyId: string; channelId: string; roomId: string;
  agentPrincipal: string; agentUserId: string;
  authorityGeneration: number; channelGeneration: number;
  observedStreamPosition: number; factsStreamPosition: number; scopeDigest: string;
}

function roomFacts(value: unknown): BoardRoomFacts {
  if (!isObject(value) || value.schemaVersion !== 1
    || !UUID.test(String(value.companyId)) || !UUID.test(String(value.channelId))
    || !ROOM.test(String(value.roomId)) || !UUID.test(String(value.agentPrincipal))
    || !USER.test(String(value.agentUserId)) || !positive(value.authorityGeneration)
    || !positive(value.channelGeneration) || !nonNegative(value.observedStreamPosition)
    || !nonNegative(value.factsStreamPosition) || !DIGEST.test(String(value.scopeDigest)))
    refuse("unavailable");
  return value as unknown as BoardRoomFacts;
}

export function companyHostEvidenceSource(request: Request, source: { kind: string; room?: string; event?: string }) {
  return request.headers.has('x-atum-company-task-source') && source.kind === 'owner_turn'
    ? source as { kind: 'owner_turn'; room: string; event: string } : undefined;
}

/** Specialist channel answers reuse the authoritative Matrix event normalization.
 * Sender membership is provenance, never a member identity on the service binding. */
export async function companyAgentChannelSource(deps: CompanyVerifiedEventDeps,
  source: {room:string;event:string}, binding: {companyId:string;agent:string;channelId:string;admissionRevision:number}, credential:string) {
  const {currentState,eventState,event}=await roomAndEvent(deps,source.room,source.event);
  const current=verifiedChannelBinding({state:currentState},source.room);
  const atEvent=verifiedChannelBinding({state:eventState},source.room,true);
  if (!current || !atEvent || current.companyId!==binding.companyId || current.channelId!==binding.channelId
    || !sameChannelBinding(atEvent,current)
    || !sharedHistory(currentState) || !sharedHistory(eventState)
    || event.redacted || event.edited || event.type!=='m.room.message' || event.msgtype!=='m.text'
    || !memberJoined(currentState,event.sender) || !memberJoined(eventState,event.sender)) refuse('denied');
  const facts=await deps.rpc('company_agent_source_facts',{p_credential:credential,p_channel:binding.channelId,
    p_room:source.room,p_sender_user:event.sender});
  if (!isObject(facts) || facts.companyId!==binding.companyId || facts.channelId!==binding.channelId
    || facts.room!==source.room || facts.admissionRevision!==binding.admissionRevision
    || !UUID.test(String(facts.memberPrincipal)) || !positive(facts.admissionGeneration) || !positive(facts.channelGeneration)
    || typeof facts.agentUserId!=='string' || !USER.test(facts.agentUserId)
    || !memberJoined(currentState,facts.agentUserId) || !event.mentionedUserIds.includes(facts.agentUserId)) refuse('denied');
  await verifiedParents(deps.synapse, event.roomId, event, current);
  return {...source,channelId:binding.channelId,memberPrincipal:facts.memberPrincipal,
    admissionGeneration:facts.admissionGeneration,channelGeneration:facts.channelGeneration,
    threadRootEventId:event.threadRootEventId,originServerTs:event.originServerTs};
}
