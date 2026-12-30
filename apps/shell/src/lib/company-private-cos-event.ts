import {
  consoleDiagnostics,
  MatrixAuthorityError,
  unavailable,
  type MatrixDiagnostics,
  type Rpc,
} from "./matrix-authority.ts";
import { unavailableReasonOf, type UnavailableReason } from "./matrix-503-log.ts";
import type { CompanyVerifiedSynapse } from "./company-verified-event.ts";

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;
const ROOM = /^![!-9;-~]{1,255}:[!-~]{1,255}$/u;
const EVENT = /^\$[!-~]{1,1023}$/u;
const USER = /^@[!-9;-~]{1,255}:[!-~]{1,255}$/u;
const DIGEST = /^[a-f0-9]{64}$/u;
const ROOM_TYPE = "io.atum.assistant";
const MARKER_TYPE = "io.atum.company_private_cos";
const PROTECTED_STATE_EVENTS = [
  "m.room.join_rules", "m.room.power_levels", "m.room.history_visibility",
  "m.room.encryption", "m.room.guest_access", "m.room.name", "m.room.avatar",
  "m.room.topic", MARKER_TYPE, "m.room.server_acl", "m.room.tombstone",
] as const;
type ObjectValue = Record<string, unknown>;
const object = (value: unknown): value is ObjectValue =>
  value !== null && typeof value === "object" && !Array.isArray(value);

function deny(): never { throw new MatrixAuthorityError(403); }
function broken(): never { throw unavailable("mas_unavailable"); }
function events(value: unknown): ObjectValue[] {
  if (!object(value) || !Array.isArray(value.state) || value.state.length > 64) broken();
  return value.state.filter(object);
}
function streamPosition(value: unknown): number {
  if (typeof value !== "string") broken();
  const match = /^[st]?([0-9]+)$/u.exec(value);
  const number = match ? Number(match[1]) : Number.NaN;
  if (!Number.isSafeInteger(number) || number < 0) broken();
  return number;
}

interface PrivateFacts {
  schemaVersion: 1;
  companyId: string;
  memberPrincipal: string;
  membershipIncarnation: string;
  executorId: string;
  attemptId: string;
  membershipEpoch: number;
  authorityEpoch: number;
  contextEpoch: number;
  homeGeneration: number;
  agentPrincipal: string;
  agentUserId: string;
  memberUserId: string;
  managerUserId: string;
  roomId: string;
  profileDigest: string;
}
function facts(value: unknown): PrivateFacts {
  if (!object(value) || value.schemaVersion !== 1
    || !UUID.test(String(value.companyId)) || !UUID.test(String(value.memberPrincipal))
    || !UUID.test(String(value.membershipIncarnation)) || !UUID.test(String(value.executorId))
    || !UUID.test(String(value.attemptId))
    || !UUID.test(String(value.agentPrincipal))
    || !USER.test(String(value.agentUserId)) || !USER.test(String(value.memberUserId))
    || !USER.test(String(value.managerUserId))
    || !ROOM.test(String(value.roomId)) || !DIGEST.test(String(value.profileDigest))
    || ![value.membershipEpoch, value.authorityEpoch, value.contextEpoch, value.homeGeneration]
      .every(item => typeof item === "number" && Number.isSafeInteger(item) && item >= 1)) broken();
  return value as unknown as PrivateFacts;
}

export function privateCosPowersSafe(content: ObjectValue,
  expected: Pick<PrivateFacts, "managerUserId" | "memberUserId" | "agentUserId">): boolean {
  const users = object(content.users) ? content.users : {};
  const thresholds = object(content.events) ? content.events : {};
  const safeLevel = (value: unknown): boolean =>
    typeof value === "number" && Number.isSafeInteger(value) && value >= 100;
  const stateDefault = content.state_default;
  const effective = (type: string): unknown =>
    Object.hasOwn(thresholds, type) ? thresholds[type] : stateDefault;
  return safeLevel(stateDefault)
    && PROTECTED_STATE_EVENTS.every(type => safeLevel(effective(type)))
    && [content.invite, content.kick, content.ban, content.redact].every(safeLevel)
    && content.users_default === 0 && content.events_default === 0
    && Object.keys(users).sort().join(",") === [expected.agentUserId, expected.managerUserId,
      expected.memberUserId].sort().join(",")
    && users[expected.managerUserId] === 100
    && users[expected.memberUserId] === 0 && users[expected.agentUserId] === 0;
}

function verifyState(state: ObjectValue[], roomId: string, expected: PrivateFacts): void {
  let create = 0; let marker = 0; let joinedHistory = false; let hasEncryption = false;
  let inviteOnly = false; let guestsForbidden = false; let roomName = false; let powerLevelsSafe = false;
  const members = new Map<string, unknown>();
  for (const event of state) {
    if (event.type === "m.room.tombstone") deny();
    if (event.type === "m.room.third_party_invite") deny();
    if (event.type === "m.room.create" && event.state_key === "") {
      create += 1;
      const content = object(event.content) ? event.content : {};
      if (content.type !== ROOM_TYPE) deny();
    }
    if (event.type === MARKER_TYPE && event.state_key === "") {
      marker += 1;
      const content = object(event.content) ? event.content : {};
      if (content.v !== 1 || content.classification !== "company_private_cos"
        || content.companyId !== expected.companyId
        || content.membershipIncarnation !== expected.membershipIncarnation
        || content.executorId !== expected.executorId || content.attemptId !== expected.attemptId) deny();
    }
    if (event.type === "m.room.history_visibility" && event.state_key === "") {
      const content = object(event.content) ? event.content : {};
      joinedHistory = content.history_visibility === "joined";
    }
    if (event.type === "m.room.encryption" && event.state_key === "") {
      hasEncryption = true;
    }
    if (event.type === "m.room.join_rules" && event.state_key === "") {
      const content = object(event.content) ? event.content : {};
      inviteOnly = content.join_rule === "invite";
    }
    if (event.type === "m.room.guest_access" && event.state_key === "") {
      const content = object(event.content) ? event.content : {};
      guestsForbidden = content.guest_access === "forbidden";
    }
    if (event.type === "m.room.name" && event.state_key === "") {
      const content = object(event.content) ? event.content : {};
      roomName = content.name === "Chief of Staff";
    }
    if (event.type === "m.room.power_levels" && event.state_key === "") {
      const content = object(event.content) ? event.content : {};
      powerLevelsSafe = privateCosPowersSafe(content, expected);
    }
    if (event.type === "m.room.member" && typeof event.state_key === "string") {
      const content = object(event.content) ? event.content : {};
      members.set(event.state_key, content.membership);
    }
  }
  if ([...members.keys()].some(user => ![expected.memberUserId, expected.agentUserId,
      expected.managerUserId].includes(user))
    || create !== 1 || marker !== 1 || !joinedHistory || hasEncryption || !inviteOnly
    || !guestsForbidden || !roomName || !powerLevelsSafe
    || members.get(expected.memberUserId) !== "join" || members.get(expected.agentUserId) !== "join"
    || members.get(expected.managerUserId) !== "leave"
    || expected.roomId !== roomId) deny();
}

export interface CompanyPrivateCosEventReader {
  room(input: Readonly<{ executorId: string; controller: string;
    credentialDigest: string }>): Promise<unknown>;
  read(input: Readonly<{ executorId: string; roomId: string; eventId: string;
    controller: string; credentialDigest: string }>): Promise<unknown>;
  /** Facts of one exact event in the bound private room, or null when it does not exist. */
  welcome(input: Readonly<{ executorId: string; eventId: string;
    controller: string; credentialDigest: string }>): Promise<unknown>;
}

export type PrivateCosEventFailurePhase =
  | "room_facts_rpc"
  | "room_facts_validate"
  | "room_verify_synapse"
  | "room_verify_state_shape";

function isUnavailableFailure(error: unknown): boolean {
  return !(error instanceof MatrixAuthorityError) || error.status >= 500;
}

export function companyPrivateCosEventReader(deps: {
  rpc: Rpc;
  synapse: CompanyVerifiedSynapse;
  report?: MatrixDiagnostics;
}): CompanyPrivateCosEventReader {
  const report = deps.report ?? consoleDiagnostics;
  const emitFailure = (operation: "room" | "read", phase: PrivateCosEventFailurePhase, reason: UnavailableReason) => {
    try {
      report("atum_private_cos_event_failure", {
        route: "company-private-cos",
        operation,
        phase,
        status: 503,
        reason,
      });
    } catch { /* diagnostics never change the outcome */ }
  };
  const expected = async (
    operation: "room" | "read",
    input: { executorId: string; controller: string; credentialDigest: string },
  ) => {
    let rawFacts: unknown;
    try {
      rawFacts = await deps.rpc("company_private_cos_event_facts", {
        p_controller: input.controller, p_credential_digest: input.credentialDigest,
        p_executor: input.executorId,
      });
    } catch (error) {
      if (isUnavailableFailure(error)) emitFailure(operation, "room_facts_rpc", unavailableReasonOf(error));
      throw error;
    }
    try {
      return facts(rawFacts);
    } catch (error) {
      if (isUnavailableFailure(error)) emitFailure(operation, "room_facts_validate", unavailableReasonOf(error));
      throw error;
    }
  };
  return {
    room: async input => {
      if (!UUID.test(input.executorId)) throw new MatrixAuthorityError(400);
      const binding = await expected("room", input);
      let current: unknown | null;
      try { current = await deps.synapse.roomState(binding.roomId); } catch (error) {
        emitFailure("room", "room_verify_synapse", unavailableReasonOf(error));
        broken();
      }
      if (current === null) deny();
      let currentState: ObjectValue[];
      try { currentState = events(current); } catch (error) {
        if (isUnavailableFailure(error)) emitFailure("room", "room_verify_state_shape", unavailableReasonOf(error));
        throw error;
      }
      verifyState(currentState, binding.roomId, binding);
      return { roomId: binding.roomId, memberUserId: binding.memberUserId,
        agentUserId: binding.agentUserId };
    },
    welcome: async input => {
      if (!UUID.test(input.executorId) || !EVENT.test(input.eventId)) throw new MatrixAuthorityError(400);
      const binding = await expected("read", input);
      let context: unknown | null;
      try { context = await deps.synapse.roomEvent(binding.roomId, input.eventId); } catch (error) {
        emitFailure("read", "room_verify_synapse", unavailableReasonOf(error));
        broken();
      }
      if (context === null) return null;
      if (!object(context) || !object(context.event)) broken();
      const event = context.event;
      const content = object(event.content) ? event.content : {};
      const mentions = object(content["m.mentions"]) ? content["m.mentions"] : {};
      return { schemaVersion: 1, roomId: event.room_id, eventId: event.event_id,
        senderUserId: event.sender, eventType: event.type, messageType: content.msgtype,
        body: content.body, formattedBody: content.formatted_body, mentionedUserIds: mentions.user_ids,
        redacted: object(event.unsigned) && event.unsigned.redacted_because !== undefined };
    },
    read: async input => {
    if (!UUID.test(input.executorId) || !ROOM.test(input.roomId) || !EVENT.test(input.eventId)) {
      throw new MatrixAuthorityError(400);
    }
    const binding = await expected("read", input);
    if (binding.roomId !== input.roomId) deny();
    let current: unknown | null; let context: unknown | null;
    try {
      [current, context] = await Promise.all([
        deps.synapse.roomState(input.roomId), deps.synapse.roomEvent(input.roomId, input.eventId),
      ]);
    } catch (error) {
      emitFailure("read", "room_verify_synapse", unavailableReasonOf(error));
      broken();
    }
    if (current === null || context === null || !object(context) || !object(context.event)) deny();
    let currentState: ObjectValue[];
    let eventState: ObjectValue[];
    try {
      currentState = events(current);
      eventState = events(context);
    } catch (error) {
      if (isUnavailableFailure(error)) emitFailure("read", "room_verify_state_shape", unavailableReasonOf(error));
      throw error;
    }
    verifyState(currentState, input.roomId, binding);
    verifyState(eventState, input.roomId, binding);
    const event = context.event;
    const content = object(event.content) ? event.content : {};
    const mentions = object(content["m.mentions"]) ? content["m.mentions"] : {};
    const users = Array.isArray(mentions.user_ids) ? mentions.user_ids : [];
    if (event.room_id !== input.roomId || event.event_id !== input.eventId
      || event.sender !== binding.memberUserId || event.type !== "m.room.message"
      || content.msgtype !== "m.text" || !users.includes(binding.agentUserId)
      || object(event.unsigned) && event.unsigned.redacted_because !== undefined) deny();
    const relation = object(content["m.relates_to"]) ? content["m.relates_to"] : {};
    const root = relation.rel_type === "m.thread" && EVENT.test(String(relation.event_id))
      ? String(relation.event_id) : input.eventId;
    let position: number;
    try { position = streamPosition(context.end); } catch (error) {
      if (isUnavailableFailure(error)) emitFailure("read", "room_verify_state_shape", unavailableReasonOf(error));
      throw error;
    }
    return { schemaVersion: 1, companyId: binding.companyId,
      memberPrincipal: binding.memberPrincipal, membershipIncarnation: binding.membershipIncarnation,
      membershipEpoch: binding.membershipEpoch, authorityEpoch: binding.authorityEpoch,
      contextEpoch: binding.contextEpoch, homeGeneration: binding.homeGeneration,
      roomId: input.roomId, eventId: input.eventId, threadRootEventId: root,
      senderPrincipal: binding.memberPrincipal, senderUserId: binding.memberUserId,
      agentPrincipal: binding.agentPrincipal, agentUserId: binding.agentUserId,
      eventType: "m.room.message", messageType: "m.text", original: true,
      mentionedAgent: true, observedStreamPosition: position, factsStreamPosition: position };
  } };
}
