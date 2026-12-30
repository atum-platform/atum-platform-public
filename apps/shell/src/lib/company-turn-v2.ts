import { isDeepStrictEqual } from "node:util";
import { privateCosPowersSafe } from "./company-private-cos-event.ts";
import { createHash } from "node:crypto";
import { MatrixAuthorityError, unavailable } from "./matrix-authority.ts";
import { UUID_LOWER_RE as UUID, exactKeys, isPlainObject as isObject } from "./http-guards.ts";

export const COMPANY_TURN_WIRE = "atum.company-turn/2" as const;

export const COMPANY_TURN_EVENT_FRESHNESS_MS = 180_000;
export const COMPANY_TURN_EVENT_FUTURE_SKEW_MS = 5_000;

export const COMPANY_TURN_NOTICE_KINDS = [
  "busy",
  "insufficient_funds",
  "daily_limit",
  "unavailable",
  "interrupted",
] as const;
export type CompanyTurnNoticeKind = (typeof COMPANY_TURN_NOTICE_KINDS)[number];

const ROOM_ID = /^![^\s]{2,511}$/u;
const EVENT_ID = /^\$[^\s]{1,511}$/u;
const MXID = /^@[^\s:]{1,255}:[^\s]{1,255}$/u;
const SHA256_HEX = /^[0-9a-f]{64}$/u;
const PLUGIN_REVISION = /^[A-Za-z0-9._:@/-]{1,200}$/u;
const UTC_ISO = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|\+00:00)$/u;

const PAIR_ROOM_TYPE = "io.atum.assistant";
const PAIR_MARKER_TYPE = "io.atum.company_private_cos";

/** Locked EN/VI member notice lines per spec/company-turn/notice-copy.json (Unicode NFC). */
export const LOCKED_COMPANY_TURN_NOTICE_LINES: Readonly<
  Record<CompanyTurnNoticeKind, Readonly<{ en: string; vi: string }>>
> = {
  busy: {
    en: "Still working on another request. Try again shortly.",
    vi: "Trợ lý đang xử lý một yêu cầu khác. Hãy thử lại sau giây lát.",
  },
  insufficient_funds: {
    en: "The company\u2019s balance needs a top-up before the assistant can reply.",
    vi: "Số dư của công ty cần được nạp thêm trước khi trợ lý có thể trả lời.",
  },
  daily_limit: {
    en: "Today\u2019s company limit has been reached.",
    vi: "Đã chạm hạn mức hôm nay của công ty.",
  },
  unavailable: {
    en: "This assistant is currently unavailable.",
    vi: "Trợ lý này hiện không khả dụng.",
  },
  interrupted: {
    en: "That took too long. Try asking again.",
    vi: "Yêu cầu này mất quá nhiều thời gian. Hãy hỏi lại.",
  },
};

export function companyTurnNoticeDigest(body: string): string {
  return createHash("sha256").update(body.normalize("NFC"), "utf8").digest("hex");
}

export function companyTurnReplyDigest(messageType: string, body: string): string {
  return createHash("sha256").update(`${messageType}\u0000${body}`, "utf8").digest("hex");
}

const LOCKED_NOTICE_DIGEST_TO_KIND: ReadonlyMap<string, CompanyTurnNoticeKind> = (() => {
  const map = new Map<string, CompanyTurnNoticeKind>();
  for (const kind of COMPANY_TURN_NOTICE_KINDS) {
    const pair = LOCKED_COMPANY_TURN_NOTICE_LINES[kind];
    map.set(companyTurnNoticeDigest(pair.en), kind);
    map.set(companyTurnNoticeDigest(pair.vi), kind);
  }
  return map;
})();

export function lockedNoticeKindForDigest(digest: string): CompanyTurnNoticeKind | null {
  if (!SHA256_HEX.test(digest)) return null;
  return LOCKED_NOTICE_DIGEST_TO_KIND.get(digest) ?? null;
}

export function isLockedCompanyTurnNoticeDigest(digest: string): boolean {
  return lockedNoticeKindForDigest(digest) !== null;
}

export type CompanyTurnV2Request =
  | {
      room: string;
      event: string;
      phase: "reserve";
      request: { capabilityDigest: string };
    }
  | {
      room: string;
      event: string;
      phase: "check";
      request: {
        capabilityDigest: string;
        kind: "reply" | "notice";
        chunkIndex: number;
        chunkCount: number;
        payloadDigest: string;
      };
    }
  | {
      room: string;
      event: string;
      phase: "settle";
      request: { capabilityDigest: string; answered: boolean };
    };

/** Strictly parse an atum.company-turn/2 guest_to_platform request envelope. */
export function parseCompanyTurnV2Request(raw: unknown): CompanyTurnV2Request | null {
  if (!isObject(raw) || !exactKeys(raw, ["room", "event", "phase", "request"])) return null;
  const { room, event, phase, request } = raw;
  if (typeof room !== "string" || !ROOM_ID.test(room)) return null;
  if (typeof event !== "string" || !EVENT_ID.test(event)) return null;
  if (!isObject(request)) return null;

  if (phase === "reserve") {
    if (!exactKeys(request, ["capabilityDigest"])) return null;
    if (typeof request.capabilityDigest !== "string" || !SHA256_HEX.test(request.capabilityDigest)) return null;
    return { room, event, phase, request: { capabilityDigest: request.capabilityDigest } };
  }

  if (phase === "check") {
    if (!exactKeys(request, ["capabilityDigest", "kind", "chunkIndex", "chunkCount", "payloadDigest"])) return null;
    const { capabilityDigest, kind, chunkIndex, chunkCount, payloadDigest } = request;
    if (typeof capabilityDigest !== "string" || !SHA256_HEX.test(capabilityDigest)) return null;
    if (typeof payloadDigest !== "string" || !SHA256_HEX.test(payloadDigest)) return null;
    if (typeof chunkIndex !== "number" || !Number.isSafeInteger(chunkIndex)) return null;
    if (typeof chunkCount !== "number" || !Number.isSafeInteger(chunkCount)) return null;
    if (kind === "reply") {
      if (chunkIndex < 0 || chunkIndex > 255 || chunkCount < 1 || chunkCount > 256 || chunkIndex >= chunkCount) {
        return null;
      }
      return { room, event, phase, request: { capabilityDigest, kind, chunkIndex, chunkCount, payloadDigest } };
    }
    if (kind === "notice") {
      if (chunkIndex !== 0 || chunkCount !== 1) return null;
      return { room, event, phase, request: { capabilityDigest, kind, chunkIndex, chunkCount, payloadDigest } };
    }
    return null;
  }

  if (phase === "settle") {
    if (!exactKeys(request, ["capabilityDigest", "answered"])) return null;
    if (typeof request.capabilityDigest !== "string" || !SHA256_HEX.test(request.capabilityDigest)) return null;
    if (typeof request.answered !== "boolean") return null;
    return { room, event, phase, request: { capabilityDigest: request.capabilityDigest, answered: request.answered } };
  }

  return null;
}

const RESERVE_REFUSAL_NOTICE: Readonly<Record<string, CompanyTurnNoticeKind>> = {
  busy: "busy",
  insufficient_funds: "insufficient_funds",
  daily_limit: "daily_limit",
  policy_refused: "unavailable",
  payer_stopped: "unavailable",
};

/** Strictly validate an atum.company-turn/2 platform_to_guest receipt for phase and audience. */
export function validateCompanyTurnV2Receipt(
  phase: "reserve" | "check" | "settle",
  audience: "company" | "member",
  raw: unknown,
): Record<string, unknown> | null {
  if (!isObject(raw)) return null;

  if (phase === "reserve") {
    if (raw.state === "reserved") {
      if (audience === "company") {
        if (!exactKeys(raw, ["state", "thread"]) || typeof raw.thread !== "string" || !EVENT_ID.test(raw.thread)) {
          return null;
        }
        return { state: "reserved", thread: raw.thread };
      }
      if (!exactKeys(raw, ["state"])) return null;
      return { state: "reserved" };
    }
    if (raw.state === "duplicate") {
      return exactKeys(raw, ["state"]) ? { state: "duplicate" } : null;
    }
    if (typeof raw.state === "string" && Object.hasOwn(RESERVE_REFUSAL_NOTICE, raw.state)) {
      const expectedNotice = RESERVE_REFUSAL_NOTICE[raw.state];
      if (!exactKeys(raw, ["state", "noticeKind"]) || raw.noticeKind !== expectedNotice) return null;
      return { state: raw.state, noticeKind: expectedNotice };
    }
    return null;
  }

  if (phase === "check") {
    if (raw.state === "checked") {
      if (audience === "company") {
        if (!exactKeys(raw, ["state", "thread"]) || typeof raw.thread !== "string" || !EVENT_ID.test(raw.thread)) {
          return null;
        }
        return { state: "checked", thread: raw.thread };
      }
      if (!exactKeys(raw, ["state"])) return null;
      return { state: "checked" };
    }
    if (raw.state === "closed") {
      return exactKeys(raw, ["state"]) ? { state: "closed" } : null;
    }
    return null;
  }

  if (phase === "settle") {
    if (raw.state === "closed") {
      return exactKeys(raw, ["state"]) ? { state: "closed" } : null;
    }
    if (raw.state === "settled") {
      if (raw.publication === "reply" || raw.publication === "none") {
        return exactKeys(raw, ["state", "publication"])
          ? { state: "settled", publication: raw.publication }
          : null;
      }
      if (raw.publication === "notice") {
        if (
          !exactKeys(raw, ["state", "publication", "noticeKind"])
          || typeof raw.noticeKind !== "string"
          || !(COMPANY_TURN_NOTICE_KINDS as readonly string[]).includes(raw.noticeKind)
        ) {
          return null;
        }
        return { state: "settled", publication: "notice", noticeKind: raw.noticeKind };
      }
    }
    return null;
  }

  return null;
}

export interface RoomStateSnapshot {
  state: Record<string, unknown>[];
  tombstoned: boolean;
  sharedHistory: boolean;
  joined: ReadonlySet<string>;
  invited: ReadonlySet<string>;
}

/** Extract room membership (join + invite), tombstone, and shared history from raw Synapse state. */
export function parseRoomStateSnapshot(raw: unknown): RoomStateSnapshot {
  if (!isObject(raw) || !Array.isArray(raw.state) || raw.state.length > 512) {
    throw unavailable("mas_unavailable");
  }
  const events = raw.state.filter(isObject);
  let tombstoned = false;
  let historyFound = false;
  let historyShared = false;
  const memberships = new Map<string, string>();

  for (const event of events) {
    if (event.type === "m.room.tombstone") {
      tombstoned = true;
    }
    if (event.type === "m.room.history_visibility" && event.state_key === "") {
      if (historyFound) {
        historyShared = false;
      } else {
        historyFound = true;
        const content = isObject(event.content) ? event.content : null;
        historyShared = content?.history_visibility === "shared";
      }
    }
    if (event.type === "m.room.member" && typeof event.state_key === "string") {
      const content = isObject(event.content) ? event.content : null;
      const membership = typeof content?.membership === "string" ? content.membership : "";
      memberships.set(event.state_key, membership);
    }
  }

  const joined = new Set<string>();
  const invited = new Set<string>();
  for (const [userId, membership] of memberships) {
    if (membership === "join") joined.add(userId);
    else if (membership === "invite") invited.add(userId);
  }

  return {
    state: events,
    tombstoned,
    sharedHistory: historyFound && historyShared,
    joined,
    invited,
  };
}

/** The default channel's authorized reader set, exactly as `atum.company_turn_readers` (0655 §3.2) names it. */
export interface CompanyChannelReaders {
  schemaVersion: 1;
  audience: "company";
  room: string;
  channelId: string;
  agentUserId: string;
  historyVisibility: "shared";
  managerUserId: string;
  memberUserIds: readonly string[];
  serviceUserIds: readonly string[];
}

/** The pair room's exact `io.atum.company_private_cos` marker content, as SQL names it. */
export interface CompanyPairState {
  v: 1;
  classification: "company_private_cos";
  companyId: string;
  membershipIncarnation: string;
  executorId: string;
  attemptId: string;
}

/** Legacy single-pair room reader set (`atum.company_turn_readers`, 0655 §3.2, schemaVersion 1). */
export interface CompanyMemberReadersV1 {
  schemaVersion: 1;
  audience: "member";
  room: string;
  agentUserId: string;
  memberUserId: string;
  historyVisibility: "joined";
  joinRule: "invite";
  roomType: typeof PAIR_ROOM_TYPE;
  pairState: CompanyPairState;
}

/** Multi-room shared-bot DM reader set (`atum.company_turn_readers`, 0672 S1, schemaVersion 2). */
export interface CompanyMemberReadersV2 {
  schemaVersion: 2;
  audience: "member";
  room: string;
  roomKey: string;
  roomRevision: number;
  runtimeGeneration: number;
  contextEpoch: number;
  agentUserId: string;
  memberPrincipal: string;
  managerUserId: string;
  memberUserId: string;
  membershipEpoch: number;
  historyVisibility: "joined";
  joinRule: "invite";
  roomType: typeof PAIR_ROOM_TYPE;
  pairState: CompanyPairState;
}

export type CompanyMemberReaders = CompanyMemberReadersV1 | CompanyMemberReadersV2;
export type CompanyTurnReaders = CompanyChannelReaders | CompanyMemberReaders;

function positiveSafeInt(value: unknown): number | null {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 1 ? value : null;
}

function nonnegativeSafeInt(value: unknown): number | null {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : null;
}

function mxidList(value: unknown): string[] | null {
  if (!Array.isArray(value) || value.length > 4096) return null;
  const seen = new Set<string>();
  for (const item of value) {
    if (typeof item !== "string" || !MXID.test(item) || seen.has(item)) return null;
    seen.add(item);
  }
  return [...seen];
}

function parsePairState(raw: unknown): CompanyPairState | null {
  if (
    !isObject(raw)
    || !exactKeys(raw, ["v", "classification", "companyId", "membershipIncarnation", "executorId", "attemptId"])
    || raw.v !== 1 || raw.classification !== "company_private_cos"
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || typeof raw.membershipIncarnation !== "string" || !UUID.test(raw.membershipIncarnation)
    || typeof raw.executorId !== "string" || !UUID.test(raw.executorId)
    || typeof raw.attemptId !== "string" || !UUID.test(raw.attemptId)
  ) {
    return null;
  }
  return {
    v: 1,
    classification: "company_private_cos",
    companyId: raw.companyId,
    membershipIncarnation: raw.membershipIncarnation,
    executorId: raw.executorId,
    attemptId: raw.attemptId,
  };
}

/** Strictly parse `atum.company_turn_readers(p_credential, p_room)`. Anything else is unavailable. */
export function parseCompanyTurnReaders(raw: unknown): CompanyTurnReaders {
  if (!isObject(raw)) throw unavailable("mas_unavailable");
  if (raw.schemaVersion === 1 && raw.audience === "company") {
    if (!exactKeys(raw, ["schemaVersion", "audience", "room", "channelId", "agentUserId", "historyVisibility",
      "managerUserId", "memberUserIds", "serviceUserIds"])) throw unavailable("mas_unavailable");
    const { room, channelId, agentUserId, historyVisibility, managerUserId } = raw;
    const memberUserIds = mxidList(raw.memberUserIds);
    const serviceUserIds = mxidList(raw.serviceUserIds);
    if (
      typeof room !== "string" || !ROOM_ID.test(room)
      || typeof channelId !== "string" || !UUID.test(channelId)
      || typeof agentUserId !== "string" || !MXID.test(agentUserId)
      || historyVisibility !== "shared"
      || typeof managerUserId !== "string" || !MXID.test(managerUserId)
      || !memberUserIds || !serviceUserIds
    ) {
      throw unavailable("mas_unavailable");
    }
    return {
      schemaVersion: 1, audience: "company", room, channelId, agentUserId, historyVisibility, managerUserId,
      memberUserIds, serviceUserIds,
    };
  }
  if (raw.schemaVersion === 1 && raw.audience === "member") {
    if (!exactKeys(raw, ["schemaVersion", "audience", "room", "agentUserId", "memberUserId", "historyVisibility",
      "joinRule", "roomType", "pairState"])) throw unavailable("mas_unavailable");
    const { room, agentUserId, memberUserId, historyVisibility, joinRule, roomType } = raw;
    const pairState = parsePairState(raw.pairState);
    if (
      typeof room !== "string" || !ROOM_ID.test(room)
      || typeof agentUserId !== "string" || !MXID.test(agentUserId)
      || typeof memberUserId !== "string" || !MXID.test(memberUserId)
      || agentUserId === memberUserId
      || historyVisibility !== "joined" || joinRule !== "invite" || roomType !== PAIR_ROOM_TYPE
      || !pairState
    ) {
      throw unavailable("mas_unavailable");
    }
    return {
      schemaVersion: 1, audience: "member", room, agentUserId, memberUserId, historyVisibility, joinRule, roomType,
      pairState,
    };
  }
  if (raw.schemaVersion === 2 && raw.audience === "member") {
    if (!exactKeys(raw, [
      "schemaVersion", "audience", "room", "roomKey", "roomRevision", "runtimeGeneration", "contextEpoch",
      "agentUserId", "memberPrincipal", "managerUserId", "memberUserId", "membershipEpoch",
      "historyVisibility", "joinRule", "roomType", "pairState",
    ])) throw unavailable("mas_unavailable");
    const { room, roomKey, agentUserId, memberPrincipal, memberUserId, historyVisibility, joinRule, roomType } = raw;
    const managerUserId = raw.managerUserId;
    const roomRevision = positiveSafeInt(raw.roomRevision);
    const runtimeGeneration = positiveSafeInt(raw.runtimeGeneration);
    const contextEpoch = positiveSafeInt(raw.contextEpoch);
    const membershipEpoch = positiveSafeInt(raw.membershipEpoch);
    const pairState = parsePairState(raw.pairState);
    if (
      typeof room !== "string" || !ROOM_ID.test(room)
      || typeof roomKey !== "string" || !UUID.test(roomKey)
      || roomRevision === null || runtimeGeneration === null || contextEpoch === null || membershipEpoch === null
      || typeof agentUserId !== "string" || !MXID.test(agentUserId)
      || typeof memberPrincipal !== "string" || !UUID.test(memberPrincipal)
      || typeof managerUserId !== "string" || !MXID.test(managerUserId)
      || managerUserId === memberUserId || managerUserId === agentUserId
      || typeof memberUserId !== "string" || !MXID.test(memberUserId)
      || agentUserId === memberUserId
      || historyVisibility !== "joined" || joinRule !== "invite" || roomType !== PAIR_ROOM_TYPE
      || !pairState
    ) {
      throw unavailable("mas_unavailable");
    }
    return {
      schemaVersion: 2,
      audience: "member",
      room,
      roomKey,
      roomRevision,
      runtimeGeneration,
      contextEpoch,
      agentUserId,
      memberPrincipal,
      managerUserId,
      memberUserId,
      membershipEpoch,
      historyVisibility,
      joinRule,
      roomType,
      pairState,
    };
  }
  throw unavailable("mas_unavailable");
}

export type ReaderProofResult = { ok: true } | { ok: false; reason: string };

/**
 * Plan Rev 4 §4.2.1 & R3-3: Default channel live reader-set proof against `company_turn_readers`.
 * - Room must not be tombstoned and must have the history visibility SQL names ("shared").
 * - The active room manager for the witnessed assignment MUST be joined (absent or only invited => fail).
 * - Bound agent MUST be joined.
 * - The verified senderUserId MUST be joined and one of SQL's memberUserIds.
 * - Every joined AND every invited user must be inside the authorized set:
 *   memberUserIds, the bound agent, the active manager, and the recorded joined serviceUserIds.
 * - Obsolete manager MXID, extra joined user, or pending invite to outsider => fail closed.
 */
export function verifyDefaultChannelLiveReaders(
  snapshot: RoomStateSnapshot,
  readers: CompanyChannelReaders,
  expected: { channelId: string; roomId: string; senderUserId: unknown },
): ReaderProofResult {
  if (readers.channelId !== expected.channelId || readers.room !== expected.roomId) {
    return { ok: false, reason: "authorized_scope_mismatch" };
  }
  if (snapshot.tombstoned) return { ok: false, reason: "room_tombstoned" };
  if (!snapshot.sharedHistory) return { ok: false, reason: "history_not_shared" };
  if (!snapshot.joined.has(readers.managerUserId)) {
    return {
      ok: false,
      reason: snapshot.invited.has(readers.managerUserId) ? "manager_only_invited" : "manager_absent",
    };
  }
  if (!snapshot.joined.has(readers.agentUserId)) {
    return { ok: false, reason: "agent_not_joined" };
  }
  if (typeof expected.senderUserId !== "string" || !snapshot.joined.has(expected.senderUserId)
    || !readers.memberUserIds.includes(expected.senderUserId)) {
    return { ok: false, reason: "sender_not_authorized" };
  }
  const allowed = new Set<string>([
    readers.agentUserId,
    readers.managerUserId,
    ...readers.memberUserIds,
    ...readers.serviceUserIds,
  ]);
  for (const userId of snapshot.joined) {
    if (!allowed.has(userId)) return { ok: false, reason: "extra_joined_user" };
  }
  for (const userId of snapshot.invited) {
    if (!allowed.has(userId)) return { ok: false, reason: "extra_invited_user" };
  }
  return { ok: true };
}

/**
 * Plan Rev 4 §4.2.1: Private pair room proof (two-party rule, manager NOT joined) against `company_turn_readers`.
 * - SQL's reader set names this room, this company and the live binding's membership incarnation.
 * - No tombstone, no third_party_invite, no encryption.
 * - Exactly one m.room.create whose type is SQL's roomType.
 * - Exactly one io.atum.company_private_cos state event whose content equals SQL's pairState.
 * - join_rule and history_visibility equal SQL's; guest_access === "forbidden".
 * - joined === { memberUserId, agentUserId } and invited === empty (manager or any third user => fail).
 */
export function verifyPairRoomState(
  snapshot: RoomStateSnapshot,
  readers: CompanyMemberReaders,
  expected: { companyId: string; membershipIncarnation: string; roomId: string },
): ReaderProofResult {
  if (
    readers.room !== expected.roomId
    || readers.pairState.companyId !== expected.companyId
    || readers.pairState.membershipIncarnation !== expected.membershipIncarnation
  ) {
    return { ok: false, reason: "pair_scope_mismatch" };
  }
  if (snapshot.tombstoned) return { ok: false, reason: "room_tombstoned" };

  let createCount = 0;
  let createValid = false;
  let markerCount = 0;
  let markerValid = false;
  let joinRuleOk = false;
  let historyOk = false;
  let guestForbidden = false;
  const marker = readers.pairState;
  if (readers.schemaVersion === 2) {
    const seen = new Set<string>();
    let managerLeft = false;
    for (const event of snapshot.state) {
      if (event.room_id !== undefined && event.room_id !== expected.roomId) {
        return { ok: false, reason: "pair_scope_mismatch" };
      }
      const key = JSON.stringify([event.type, event.state_key]);
      if (seen.has(key)) return { ok: false, reason: "duplicate_state" };
      seen.add(key);
      if (event.type === "m.room.member" && event.state_key === readers.managerUserId) {
        managerLeft = isObject(event.content) && event.content.membership === "leave";
      }
    }
    const powers = snapshot.state.find(e => e.type === "m.room.power_levels" && e.state_key === "");
    if (!managerLeft || !isObject(powers?.content) || !privateCosPowersSafe(powers.content, readers)) {
      return { ok: false, reason: "invalid_private_room_powers" };
    }
  }

  for (const event of snapshot.state) {
    if (event.type === "m.room.third_party_invite") return { ok: false, reason: "third_party_invite" };
    if (event.type === "m.room.encryption" && event.state_key === "") return { ok: false, reason: "encrypted_room" };
    if (event.type === "m.room.create" && event.state_key === "") {
      createCount += 1;
      const content = isObject(event.content) ? event.content : null;
      createValid = content?.type === readers.roomType && (readers.schemaVersion === 1
        || (content.room_version === "11" && event.sender === readers.managerUserId));
    }
    if (event.type === PAIR_MARKER_TYPE && event.state_key === "") {
      markerCount += 1;
      const content = isObject(event.content) ? event.content : null;
      markerValid = !!content
        && exactKeys(content, ["v", "classification", "companyId", "membershipIncarnation", "executorId", "attemptId"])
        && content.v === marker.v
        && content.classification === marker.classification
        && content.companyId === marker.companyId
        && content.membershipIncarnation === marker.membershipIncarnation
        && content.executorId === marker.executorId
        && content.attemptId === marker.attemptId;
    }
    if (event.type === "m.room.join_rules" && event.state_key === "") {
      const content = isObject(event.content) ? event.content : null;
      joinRuleOk = content?.join_rule === readers.joinRule;
    }
    if (event.type === "m.room.history_visibility" && event.state_key === "") {
      const content = isObject(event.content) ? event.content : null;
      historyOk = content?.history_visibility === readers.historyVisibility;
    }
    if (event.type === "m.room.guest_access" && event.state_key === "") {
      const content = isObject(event.content) ? event.content : null;
      guestForbidden = content?.guest_access === "forbidden";
    }
  }

  if (createCount !== 1 || !createValid) return { ok: false, reason: "invalid_room_type" };
  if (markerCount !== 1 || !markerValid) return { ok: false, reason: "invalid_incarnation_marker" };
  if (!joinRuleOk) return { ok: false, reason: "invalid_join_rule" };
  if (!historyOk) return { ok: false, reason: "invalid_history_visibility" };
  if (!guestForbidden) return { ok: false, reason: "invalid_guest_access" };

  if (snapshot.invited.size !== 0) return { ok: false, reason: "extra_invited_user" };
  if (
    snapshot.joined.size !== 2
    || !snapshot.joined.has(readers.memberUserId)
    || !snapshot.joined.has(readers.agentUserId)
  ) {
    return { ok: false, reason: "pair_membership_mismatch" };
  }

  return { ok: true };
}

export interface VerifiedPairEvent {
  room: string;
  event: string;
  senderUserId: string;
  originServerTs: number;
}

/** Verify a pair DM event context (m.room.message + m.text from the pair's human member, unedited, unredacted). */
export function verifyPairRoomEvent(
  context: unknown,
  readers: CompanyMemberReaders,
  room: string,
  eventId: string,
): VerifiedPairEvent {
  if (!isObject(context) || !isObject(context.event)) throw unavailable("mas_unavailable");
  const eventState = parseRoomStateSnapshot(context);
  const stateProof = verifyPairRoomState(eventState, readers, {
    companyId: readers.pairState.companyId,
    membershipIncarnation: readers.pairState.membershipIncarnation,
    roomId: room,
  });
  if (!stateProof.ok) throw new MatrixAuthorityError(403);

  const ev = context.event;
  if (
    ev.room_id !== room
    || ev.event_id !== eventId
    || ev.sender !== readers.memberUserId
    || ev.type !== "m.room.message"
    || ev.state_key !== undefined
    || typeof ev.origin_server_ts !== "number"
    || !Number.isSafeInteger(ev.origin_server_ts)
    || ev.origin_server_ts < 0
    || !isObject(ev.content)
    || ev.content.msgtype !== "m.text"
    || (readers.schemaVersion === 2 && (typeof ev.content.body !== "string" || !ev.content.body.trim()
      || ev.content["m.new_content"] !== undefined))
  ) {
    throw new MatrixAuthorityError(403);
  }
  const relation = isObject(ev.content["m.relates_to"]) ? ev.content["m.relates_to"] : {};
  if (relation.rel_type === "m.replace") throw new MatrixAuthorityError(403);
  // Reject cross-room relations on DM text before hydration (S1 §2).
  // Shared-bot text ingress has no relation hydration. A target ID alone cannot prove same-room origin.
  if (readers.schemaVersion === 2 && ev.content["m.relates_to"] !== undefined) throw new MatrixAuthorityError(403);
  if (relation.room_id !== undefined && relation.room_id !== room) throw new MatrixAuthorityError(403);
  if (isObject(relation["m.in_reply_to"])) {
    const replyRoom = relation["m.in_reply_to"].room_id;
    if (replyRoom !== undefined && replyRoom !== room) throw new MatrixAuthorityError(403);
  }
  if (isObject(ev.unsigned) && ev.unsigned.redacted_because !== undefined) throw new MatrixAuthorityError(403);

  return { room, event: eventId, senderUserId: readers.memberUserId, originServerTs: ev.origin_server_ts };
}

export function isFreshTurnEvent(originServerTs: unknown, nowMs: number = Date.now()): boolean {
  return (
    typeof originServerTs === "number"
    && Number.isSafeInteger(originServerTs)
    && nowMs - originServerTs <= COMPANY_TURN_EVENT_FRESHNESS_MS
    && originServerTs <= nowMs + COMPANY_TURN_EVENT_FUTURE_SKEW_MS
  );
}

/** The exact `p_report` of `atum.company_s2_health_report` (0655 §3.5 v1 + 0672 S1 complete v2). */
export type CompanyS2HealthReport =
  | {
      schemaVersion: 1;
      healthy: boolean;
      pluginRevision: string;
      imageLabel: boolean;
      joinedRooms: string[];
      pendingInvites: string[];
      containerStartedAt: string;
    }
  | {
      schemaVersion: 2;
      complete: true;
      healthy: boolean;
      pluginRevision: string;
      imageLabel: boolean;
      joinedRooms: string[];
      pendingInvites: string[];
      containerStartedAt: string;
    };

const HEALTH_REPORT_V1_KEYS = [
  "schemaVersion",
  "healthy",
  "pluginRevision",
  "imageLabel",
  "joinedRooms",
  "pendingInvites",
  "containerStartedAt",
] as const;

const HEALTH_REPORT_V2_KEYS = [
  "schemaVersion",
  "complete",
  "healthy",
  "pluginRevision",
  "imageLabel",
  "joinedRooms",
  "pendingInvites",
  "containerStartedAt",
] as const;

function parseUniqueRoomList(value: unknown, maxLen: number): string[] | null {
  if (!Array.isArray(value) || value.length > maxLen) return null;
  const seen = new Set<string>();
  const out: string[] = [];
  for (const item of value) {
    if (typeof item !== "string" || !ROOM_ID.test(item) || seen.has(item)) return null;
    seen.add(item);
    out.push(item);
  }
  return out;
}

/** Strictly parse a §4.7 / 0672 host health report (v1 up to 256 rooms; v2 complete up to 4096 rooms). */
export function parseCompanyS2HealthReport(raw: unknown): CompanyS2HealthReport | null {
  if (!isObject(raw)) return null;
  const version = raw.schemaVersion;
  let maxRooms: number;
  if (version === 1) {
    if (!exactKeys(raw, HEALTH_REPORT_V1_KEYS)) return null;
    maxRooms = 255; // Existing reporters truncate at 256. Require explicit v2 completeness at the boundary.
  } else if (version === 2) {
    if (!exactKeys(raw, HEALTH_REPORT_V2_KEYS) || raw.complete !== true) return null;
    maxRooms = 4096;
  } else {
    return null;
  }
  const { healthy, pluginRevision, imageLabel, joinedRooms, pendingInvites, containerStartedAt } = raw;
  if (typeof healthy !== "boolean" || typeof imageLabel !== "boolean") return null;
  if (typeof pluginRevision !== "string" || !PLUGIN_REVISION.test(pluginRevision)) return null;
  const parsedJoined = parseUniqueRoomList(joinedRooms, maxRooms);
  const parsedInvites = parseUniqueRoomList(pendingInvites, maxRooms);
  if (!parsedJoined || !parsedInvites || new Set([...parsedJoined, ...parsedInvites]).size
    !== parsedJoined.length + parsedInvites.length) return null;
  if (typeof containerStartedAt !== "string" || !UTC_ISO.test(containerStartedAt) || !Number.isFinite(Date.parse(containerStartedAt))) {
    return null;
  }
  if (version === 2) {
    return {
      schemaVersion: 2,
      complete: true,
      healthy,
      pluginRevision,
      imageLabel,
      joinedRooms: parsedJoined,
      pendingInvites: parsedInvites,
      containerStartedAt,
    };
  }
  return {
    schemaVersion: 1,
    healthy,
    pluginRevision,
    imageLabel,
    joinedRooms: parsedJoined,
    pendingInvites: parsedInvites,
    containerStartedAt,
  };
}

export interface CompanyAgentRoomManifestEntry {
  roomKey: string;
  roomId: string;
  kind: "channel" | "dm";
  phase: "open" | "pending";
  joinOnly: boolean;
  channelId: string | null;
  memberPrincipal: string | null;
  membershipIncarnation: string | null;
  admissionEpoch: number | null;
  scopeEpoch: number;
  contextEpoch: number;
  storageId: string;
  storeGeneration: number;
  roomRevision: number;
}

export interface CompanyAgentRoomManifest {
  schemaVersion: 1;
  companyId: string;
  agentPrincipal: string;
  agentUserId: string;
  generation: number;
  contextEpoch: number;
  manifestRevision: number;
  defaultChannelRoom: string;
  rooms: CompanyAgentRoomManifestEntry[];
}

const MANIFEST_ENTRY_KEYS = [
  "roomKey",
  "roomId",
  "kind",
  "phase",
  "joinOnly",
  "channelId",
  "memberPrincipal",
  "membershipIncarnation",
  "admissionEpoch",
  "scopeEpoch",
  "contextEpoch",
  "storageId",
  "storeGeneration",
  "roomRevision",
] as const;

/** Strictly parse `atum.company_agent_room_manifest(p_credential)` (0672 S1). */
export function parseCompanyAgentRoomManifest(raw: unknown): CompanyAgentRoomManifest | null {
  if (
    !isObject(raw)
    || !exactKeys(raw, [
      "schemaVersion", "companyId", "agentPrincipal", "agentUserId",
      "generation", "contextEpoch", "manifestRevision", "defaultChannelRoom", "rooms",
    ])
    || raw.schemaVersion !== 1
    || typeof raw.companyId !== "string" || !UUID.test(raw.companyId)
    || typeof raw.agentPrincipal !== "string" || !UUID.test(raw.agentPrincipal)
    || typeof raw.agentUserId !== "string" || !MXID.test(raw.agentUserId)
    || typeof raw.defaultChannelRoom !== "string" || !ROOM_ID.test(raw.defaultChannelRoom)
    || !Array.isArray(raw.rooms) || raw.rooms.length > 4096
  ) {
    return null;
  }
  const generation = positiveSafeInt(raw.generation);
  const contextEpoch = nonnegativeSafeInt(raw.contextEpoch);
  const manifestRevision = positiveSafeInt(raw.manifestRevision);
  if (generation === null || contextEpoch === null || manifestRevision === null) return null;

  const seenRoomIds = new Set<string>();
  const seenKeys = new Set<string>();
  const seenStorage = new Set<string>();
  const seenMemberEpochs = new Set<string>();
  const rooms: CompanyAgentRoomManifestEntry[] = [];
  for (const item of raw.rooms) {
    if (!isObject(item) || !exactKeys(item, MANIFEST_ENTRY_KEYS)) return null;
    if (
      typeof item.roomKey !== "string" || !UUID.test(item.roomKey)
      || typeof item.roomId !== "string" || !ROOM_ID.test(item.roomId)
      || seenRoomIds.has(item.roomId) || seenKeys.has(item.roomKey)
      || (item.kind !== "channel" && item.kind !== "dm")
      || (item.phase !== "open" && item.phase !== "pending")
      || typeof item.joinOnly !== "boolean"
      || item.joinOnly !== (item.phase === "pending")
      || typeof item.storageId !== "string" || !UUID.test(item.storageId) || seenStorage.has(item.storageId)
    ) {
      return null;
    }
    const scopeEpoch = positiveSafeInt(item.scopeEpoch);
    const entryContextEpoch = positiveSafeInt(item.contextEpoch);
    const storeGeneration = positiveSafeInt(item.storeGeneration);
    const roomRevision = positiveSafeInt(item.roomRevision);
    if (scopeEpoch === null || entryContextEpoch === null || storeGeneration === null || roomRevision === null) {
      return null;
    }
    let channelId: string | null = null;
    let memberPrincipal: string | null = null;
    let membershipIncarnation: string | null = null;
    let admissionEpoch: number | null = null;
    if (item.kind === "channel") {
      if (
        item.phase !== "open" || item.roomId !== raw.defaultChannelRoom
        || typeof item.channelId !== "string" || !UUID.test(item.channelId)
        || item.memberPrincipal !== null || item.membershipIncarnation !== null || item.admissionEpoch !== null
      ) {
        return null;
      }
      channelId = item.channelId;
    } else {
      const parsedEpoch = positiveSafeInt(item.admissionEpoch);
      if (
        item.channelId !== null
        || typeof item.memberPrincipal !== "string" || !UUID.test(item.memberPrincipal)
        || typeof item.membershipIncarnation !== "string" || !UUID.test(item.membershipIncarnation)
        || parsedEpoch === null
      ) {
        return null;
      }
      const memberEpochKey = `${item.memberPrincipal}:${parsedEpoch}`;
      if (seenMemberEpochs.has(memberEpochKey)) return null;
      seenMemberEpochs.add(memberEpochKey);
      memberPrincipal = item.memberPrincipal;
      membershipIncarnation = item.membershipIncarnation;
      admissionEpoch = parsedEpoch;
    }
    seenRoomIds.add(item.roomId);
    seenKeys.add(item.roomKey);
    seenStorage.add(item.storageId);
    rooms.push({
      roomKey: item.roomKey,
      roomId: item.roomId,
      kind: item.kind,
      phase: item.phase,
      joinOnly: item.joinOnly,
      channelId,
      memberPrincipal,
      membershipIncarnation,
      admissionEpoch,
      scopeEpoch,
      contextEpoch: entryContextEpoch,
      storageId: item.storageId,
      storeGeneration,
      roomRevision,
    });
  }

  if (!rooms.some(entry => entry.kind === "channel")) return null;
  return {
    schemaVersion: 1,
    companyId: raw.companyId,
    agentPrincipal: raw.agentPrincipal,
    agentUserId: raw.agentUserId,
    generation,
    contextEpoch,
    manifestRevision,
    defaultChannelRoom: raw.defaultChannelRoom,
    rooms,
  };
}

/** Verify a manifest update preserves immutable bot/home anchor identity and monotonic revision. */
export function isMonotonicRoomManifestUpdate(
  previous: CompanyAgentRoomManifest,
  next: CompanyAgentRoomManifest,
): boolean {
  return (
    previous.companyId === next.companyId
    && previous.agentPrincipal === next.agentPrincipal
    && previous.agentUserId === next.agentUserId
    && previous.generation === next.generation
    && previous.defaultChannelRoom === next.defaultChannelRoom
    && manifestAdvances(previous, next)
  );
}

function manifestAdvances(previous: CompanyAgentRoomManifest, next: CompanyAgentRoomManifest): boolean {
  if (next.manifestRevision === previous.manifestRevision) return isDeepStrictEqual(previous, next);
  const old = new Map(previous.rooms.map(row => [row.roomId, row]));
  return next.manifestRevision > previous.manifestRevision && next.contextEpoch >= previous.contextEpoch
    && next.defaultChannelRoom === previous.defaultChannelRoom && next.agentUserId === previous.agentUserId
    && next.rooms.every(row => {
      const prior = old.get(row.roomId);
      return !prior || (row.kind === prior.kind && (row.admissionEpoch ?? 0) >= (prior.admissionEpoch ?? 0)
        && row.roomRevision >= prior.roomRevision && row.contextEpoch >= prior.contextEpoch
        && row.scopeEpoch >= prior.scopeEpoch && row.storeGeneration >= prior.storeGeneration);
    });
}

export interface CompanyS2HealthReceipt {
  schemaVersion: 1;
  recorded: true;
  restartPending: boolean;
  outsidePartition: boolean;
}

/** Strictly validate the return of `atum.company_s2_health_report` (0655 §3.5). */
export function validateCompanyS2HealthResponse(raw: unknown): CompanyS2HealthReceipt | null {
  if (
    !isObject(raw)
    || !exactKeys(raw, ["schemaVersion", "recorded", "restartPending", "outsidePartition"])
    || raw.schemaVersion !== 1
    || raw.recorded !== true
    || typeof raw.restartPending !== "boolean"
    || typeof raw.outsidePartition !== "boolean"
  ) {
    return null;
  }
  return {
    schemaVersion: 1,
    recorded: true,
    restartPending: raw.restartPending,
    outsidePartition: raw.outsidePartition,
  };
}
