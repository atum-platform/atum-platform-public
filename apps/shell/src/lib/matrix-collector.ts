import { createHash } from "node:crypto";
// @ts-expect-error Internal server ESM package; no public client import surface.
import { collectMatrixEvents, matrixWithdrawal, MATRIX_INGEST_LIMITS } from "../../../../packages/drive-brain/src/matrix-ingest.mjs";
// @ts-expect-error Local-brain keys are an internal server ESM package.
import { sourceKey } from "../../../../packages/local-brain/src/keys.mjs";
// @ts-expect-error Local-brain contract is an internal server ESM package.
import { violations } from "../../../../packages/local-brain/src/contract.mjs";
import {
  CHAT_VIEW_MESSAGE_TYPES,
  CHAT_VIEW_STATE_TYPES,
  ChatViewError,
  chatViewRoomPolicy,
  isEligibleChatViewRoom,
  withoutReplyFallback,
  type ChatViewRoomPolicy,
  type MatrixHttpRequest,
  type MatrixHttpResponse,
} from "./chat-view.ts";
import { chatViewSessions, type ChatViewOwner } from "./chat-view-session.ts";
import {
  fetchEventStreamPosition,
  parseChatMemoryListPayload,
  type ChatMemoryCollectorRoom,
  type ChatMemoryListPayload,
} from "./chat-memory-shared.ts";
import type { MasAuthority, MatrixDiagnostics, Rpc } from "./matrix-authority.ts";

// The real Matrix feed collector: the stable owner chat-view session (0255), the
// authoritative room classification the UI shaper also uses, an uncapped Matrix
// event cursor (room /messages, never the UI read cap or sinceMs), and the
// existing atum.awareness/1 adapter + brain service. It holds no credential of its
// own, sends nothing, and never creates a second memory provider or journal.
//
// Durable state is one account-bound row in the account journal's private schema
// (`atum_knowledge_private.collection_checkpoints`) advanced by compare-and-set.
// The cursor is also bound to the owner's Matrix identity/origin, so a different
// account or connection can never reuse it. ManagedBrainPool fences the work by
// the external On/Off/Forget revision; that signal is checked before every page,
// record and checkpoint commit.

const COLLECTOR_VERSION = 1;
export const MATRIX_COLLECTOR_LIMITS = Object.freeze({
  checkpointSource: "matrix-events.v1",
  pageSize: 100,
  maxPages: 20,
  maxRooms: 2_000,
  maxWithdrawals: 1_000,
  maxToken: 4_096,
  maxCursor: 512_000,
  maxTextChars: 65_536,
});

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const ROOM_ID = /^![!-~]+$/u;
const MATRIX_USER = /^@[^:\s]+:\S+$/u;
const ROOM_MAX = 1_024;
const EVENT_MAX = 512;
const SENDER_MAX = 1_024;
const REVISION_TS_MAX = Math.floor(Number.MAX_SAFE_INTEGER / 4);
const roomIdValid = (value: unknown): value is string => text(value) && value.length <= ROOM_MAX && ROOM_ID.test(value);

export type MatrixCollectorErrorCode =
  | "not_configured" | "invalid_bound" | "invalid_clock" | "invalid_checkpoint" | "stale_checkpoint"
  | "checkpoint_conflict" | "checkpoint_too_large" | "invalid_matrix_page" | "homeserver_unavailable"
  | "homeserver_rejected" | "homeserver_rate_limited" | "agent_projection_unavailable" | "memory_off"
  | "memory_unavailable" | "memory_denied" | "ingest_refused" | "invalid_source_event" | "invalid_receipt"
  | "invalid_request" | "aborted";

export class MatrixCollectorError extends Error {
  readonly code: MatrixCollectorErrorCode;
  readonly status: number | undefined;
  constructor(code: MatrixCollectorErrorCode, status?: number) {
    super(code);
    this.code = code;
    this.status = status;
  }
}

type RoomKind = ChatViewRoomPolicy["kind"];
type RoomState = "included" | "left" | "encrypted" | "tombstoned" | "opted_out";
type WithdrawalCause = "left" | "encrypted" | "revoked" | "tombstoned" | "opted_out";
type Visibility = "invited" | "joined" | "shared" | "world_readable" | "not_applicable";

export type MatrixRoomOptOut =
  | ReadonlySet<string>
  | readonly string[]
  | ((roomId: string, owner: ChatViewOwner) => boolean | Promise<boolean>);

interface AgentRoomBinding { agentPrincipal: string; matrixUser: string | null }
interface AgentProjection { rooms: Map<string, AgentRoomBinding>; users: Set<string> }
interface CollectorPoison {
  surface: "backfill" | "forward";
  /** The exact token the failing request used; null means the first page/top init. */
  cursor: string | null;
  status: number;
  reason: "invalid_cursor" | "invalid_request";
  at: number;
  attempts: number;
}

export interface MatrixCollectorPoison {
  roomId: string;
  surface: "backfill" | "forward";
  status: number;
  reason: "invalid_cursor" | "invalid_request";
  at: number;
  attempts: number;
}

export interface MatrixCollectorUnresolvedAttribution {
  roomId: string;
  count: number;
  /** Short hashes only; never raw Matrix user ids. */
  senders: string[];
}
interface CollectorRoom {
  id: string;
  kind: RoomKind;
  epoch: number;
  state: RoomState;
  ingested: boolean;
  unbound: boolean;
  poison: CollectorPoison | null;
  /** Newest event timestamp this collector has seen for the room (stable withdrawal time). */
  lastEventAt: number;
  agentPrincipal: string | null;
  agentMatrixUser: string | null;
  visibility: Visibility;
  /** `pending` starts at the newest page; a string continues backwards; null is complete. */
  backfill: "pending" | string | null;
  /** The room's current top token. Forward `dir=f` pages collect everything after it. */
  forward: string | null;
  /** REQ-AGENT-INCOGNITO-01 §4.4: SQL chat-memory policy generation last reconciled into this cursor room. */
  policyGeneration?: number;
}
interface CollectorWithdrawal {
  roomId: string;
  kind: RoomKind;
  cause: WithdrawalCause;
  policyEpoch: number;
  occurredAt: number;
  agentPrincipal: string | null;
}
interface CollectorCursorState {
  v: typeof COLLECTOR_VERSION;
  owner: string;
  origin: string;
  connection: string;
  /** Matrix /sync position for room discovery only; never an event cursor. */
  discovery: string | null;
  fence: boolean;
  /** The earliest account Google-fence `since` observed; sent through fence.notice. */
  fenceSince: number | null;
  rooms: Record<string, CollectorRoom>;
  queue: string[];
  withdrawals: CollectorWithdrawal[];
  probe: number;
  idle: number;
}

interface ReaderSource { kind: string; id: string; agentPrincipal?: string }
interface ReaderContext { principal: string; kind: "reader"; sources: ReaderSource[] }
interface OwnerContext { principal: string; kind: "owner"; audience: { class: "private_owner" } }
interface RoomContext {
  id: string;
  kind: RoomKind;
  epoch: number;
  visibility: Visibility;
  agentPrincipal: string | null;
  agentMatrixUser: string | null;
  accountFence: boolean;
}
interface EventRecord { event: Record<string, unknown>; room: RoomContext }
interface SuppressionRecord { decision: Record<string, unknown> }
type CollectorRecord = EventRecord | SuppressionRecord;

interface PageInput { cursor: string | null; limit: number; signal?: AbortSignal }
interface CollectorPage { records: CollectorRecord[]; nextCursor: string | null; done: boolean }

interface CollectorTransport {
  readPage(input: PageInput): Promise<CollectorPage>;
  poisoned(): MatrixCollectorPoison[];
  fence(): { active: boolean; since: number | null };
}

export interface MatrixCollectorRuntime {
  control: {
    read(owner: string): Promise<{ state: string; revision: number } | null | undefined>;
  };
  pool: {
    use<T>(owner: string, work: (brain: any, signal: AbortSignal) => Promise<T>,
      options?: { signal?: AbortSignal }): Promise<T>;
  };
}

export interface MatrixAccountBrainBatch {
  accountId: string;
  principalId: string;
  owner: string;
  expectedRevision: number;
  items: Array<
    | { envelope: Record<string, unknown> }
    | { withdrawal: Record<string, unknown> }
  >;
}

export interface MatrixSinkRoomPurgeResult {
  roomId: string;
  purgeVerified: boolean;
  sinkEpoch: number;
  tombstoned?: boolean;
}

export interface MatrixSinkBatchResult {
  ok: true;
  owner: string;
  sourceId: "matrix";
  revision: number;
  purgeVerified?: boolean;
  sinkEpoch?: number | null;
  roomPurges?: Record<string, MatrixSinkRoomPurgeResult>;
}

export interface MatrixCollectorSink {
  writeBatch(
    batch: MatrixAccountBrainBatch,
    options?: { signal?: AbortSignal },
  ): Promise<MatrixSinkBatchResult | void>;
}

export interface AccountBrainMatrixSinkOptions {
  /** Base URL of the running account drive-brain loopback/private service (e.g. http://127.0.0.1:<port>). */
  baseUrl: string;
  ingestToken: string;
  fetch?: typeof fetch;
}

/**
 * Live account-bound HTTP seam from Matrix collector -> running account drive-brain service
 * (`POST /_internal/matrix/ingest`), delivering owner-bound batches without root-lock contention.
 */
export function createAccountBrainMatrixSink(options: AccountBrainMatrixSinkOptions): MatrixCollectorSink {
  const base = String(options.baseUrl ?? "").replace(/\/$/u, "");
  if (!base || !text(options.ingestToken)) fail("not_configured");
  const endpoint = base.endsWith("/_internal/matrix/ingest") ? base : `${base}/_internal/matrix/ingest`;
  const fetchFn = options.fetch ?? fetch;
  return {
    async writeBatch(batch, reqOptions = {}) {
      if (!UUID.test(batch.owner) || batch.accountId !== batch.owner || batch.principalId !== batch.owner) {
        fail("memory_denied");
      }
      // REQ-AGENT-INCOGNITO-01 §4.2 + T1.7: `expectedRevision` is mandatory on every sink batch.
      if (!positive(batch.expectedRevision)) {
        fail("invalid_request");
      }
      let response: Response;
      try {
        response = await fetchFn(endpoint, {
          method: "POST",
          redirect: "error",
          headers: {
            "content-type": "application/json",
            authorization: `Bearer ${options.ingestToken}`,
          },
          body: JSON.stringify(batch),
          ...(reqOptions.signal ? { signal: reqOptions.signal } : {}),
        });
      } catch {
        if (reqOptions.signal?.aborted) fail("aborted");
        fail("memory_unavailable");
      }
      let body: unknown = null;
      try { body = await response.json(); } catch { body = null; }
      if (response.status === 200) {
        const isNonNegInt = (v: unknown): v is number =>
          typeof v === "number" && Number.isSafeInteger(v) && v >= 0;
        const countsValid = (c: unknown): boolean =>
          isRecord(c)
          && isNonNegInt(c.ingested)
          && isNonNegInt(c.edited)
          && isNonNegInt(c.redacted)
          && isNonNegInt(c.suppressed)
          && isNonNegInt(c.skippedGoogle)
          && isNonNegInt(c.skippedOther)
          && isNonNegInt(c.staleEpoch);
        if (
          isRecord(body)
          && body.ok === true
          && body.owner === batch.owner
          && body.sourceId === "matrix"
          && typeof body.revision === "number"
          && Number.isSafeInteger(body.revision)
          && body.revision >= 1
          && body.revision === batch.expectedRevision
          && isNonNegInt(body.activePages)
          && countsValid(body.counts)
        ) {
          const roomPurges: Record<string, MatrixSinkRoomPurgeResult> = {};
          if (isRecord(body.roomPurges)) {
            for (const [roomId, rawPurge] of Object.entries(body.roomPurges)) {
              if (!isRecord(rawPurge) || rawPurge.roomId !== roomId || typeof rawPurge.purgeVerified !== "boolean") {
                fail("memory_unavailable");
              }
              const rawEpoch = isNonNegInt(rawPurge.sinkEpoch)
                ? rawPurge.sinkEpoch
                : (isNonNegInt(rawPurge.sink_epoch) ? rawPurge.sink_epoch : null);
              if (rawEpoch === null) fail("memory_unavailable");
              roomPurges[roomId] = {
                roomId,
                purgeVerified: rawPurge.purgeVerified,
                sinkEpoch: rawEpoch,
                ...(typeof rawPurge.tombstoned === "boolean" ? { tombstoned: rawPurge.tombstoned } : {}),
              };
            }
          }
          const topSinkEpoch = isNonNegInt(body.sinkEpoch)
            ? body.sinkEpoch
            : (isNonNegInt(body.sink_epoch) ? body.sink_epoch : null);
          return {
            ok: true,
            owner: batch.owner,
            sourceId: "matrix",
            revision: body.revision,
            ...(typeof body.purgeVerified === "boolean" ? { purgeVerified: body.purgeVerified } : {}),
            ...(topSinkEpoch !== null ? { sinkEpoch: topSinkEpoch } : {}),
            ...(body.roomPurges !== undefined ? { roomPurges } : {}),
          };
        }
        if (isRecord(body) && typeof body.owner === "string" && body.owner !== batch.owner) {
          fail("memory_denied");
        }
        if (
          isRecord(body)
          && typeof body.revision === "number"
          && batch.expectedRevision !== undefined
          && body.revision !== batch.expectedRevision
        ) {
          fail("memory_off");
        }
        fail("memory_unavailable");
      }
      const code = isRecord(body) && typeof body.error === "string" ? body.error : "";
      if (
        code === "memory_off"
        || code === "memory_forgotten"
        || code === "revision_mismatch"
        || code === "stale_control_revision"
        || response.status === 409
      ) {
        fail("memory_off");
      }
      if (code === "account_mismatch" || code === "unauthorized" || response.status === 401 || response.status === 403) {
        fail("memory_denied");
      }
      fail("memory_unavailable");
    },
  };
}

export interface MatrixCollectorDeps {
  rpc: Rpc;
  mas: Pick<MasAuthority, "session" | "userMatrixId">;
  homeserverUrl: string;
  fetch?: typeof fetch;
  now?: () => number;
  pageSize?: number;
  maxPages?: number;
  report?: MatrixDiagnostics;
  /** Owner Decision #2: all owner-visible rooms (agent, app, person, group) are indexed by default;
   * rooms matching this set/array/predicate are explicitly opted out and excluded/withdrawn. */
  optedOutRooms?: MatrixRoomOptOut;
  /** Optional account-bound live sink (e.g. createAccountBrainMatrixSink) delivering validated
   * envelopes & withdrawals to the running account PG17 Brain `matrix` writer before checkpoint commit. */
  sink?: MatrixCollectorSink;
}

export interface MatrixCollectOptions {
  signal?: AbortSignal;
  /** Per-call room opt-out override/addition (unioned fail-closed with deps.optedOutRooms). */
  optedOutRooms?: MatrixRoomOptOut;
  /** Per-call account-bound live sink override. */
  sink?: MatrixCollectorSink;
}

export interface MatrixCollectResult {
  complete: boolean;
  cursor: string | null;
  pages: number;
  records: number;
  accepted: number;
  duplicate: number;
  superseded: number;
  withdrawn: number;
  skipped: number;
  poisoned: MatrixCollectorPoison[];
  unresolvedAttribution: MatrixCollectorUnresolvedAttribution[];
  fence: { active: boolean; since: number | null };
}

export interface MatrixCollectorCheckpointInfo {
  present: boolean;
  valid: boolean;
  revision: number | null;
  ownerMatches: boolean;
  connection: string | null;
  stale: boolean;
  rooms: number;
  poisoned: number;
  pendingWithdrawals: number;
  fence: { active: boolean; since: number | null };
}

export interface MatrixConnectionRotationOptions { expectedRevision: number; signal?: AbortSignal }
export interface MatrixConnectionRotation {
  rotated: boolean;
  reason: "rotated" | "unchanged" | "absent";
  previousConnection: string | null;
  connection: string;
  revision: number | null;
  withdrawn: number;
}
export interface MatrixRoomRearm { rearmed: boolean; roomId: string; reason: "rearmed" | "absent" | "not_poisoned" | "not_included"; prior: MatrixCollectorPoison | null }

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const asString = (value: unknown): string | undefined => (typeof value === "string" ? value : undefined);
const asArray = (value: unknown): unknown[] => (Array.isArray(value) ? value : []);
const text = (value: unknown): value is string => typeof value === "string" && value.length > 0;
const token = (value: unknown): value is string => text(value) && value.length <= MATRIX_COLLECTOR_LIMITS.maxToken;
const integer = (value: unknown): value is number => Number.isSafeInteger(value) && Number(value) >= 0;
const positive = (value: unknown): value is number => Number.isSafeInteger(value) && Number(value) > 0;

function fail(code: MatrixCollectorErrorCode, status?: number): never {
  throw new MatrixCollectorError(code, status);
}

function originOf(value: string): string {
  let url: URL;
  try { url = new URL(value); } catch { fail("not_configured"); }
  if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash || url.pathname !== "/") {
    fail("not_configured");
  }
  return url.origin;
}

function connectionKey(owner: ChatViewOwner, origin: string): string {
  return createHash("sha256").update([owner.principal, owner.issuer, owner.masUser, origin].join("\u0000")).digest("hex");
}

function roomSource(room: CollectorRoom): ReaderSource {
  const kind = room.kind === "agent" ? "assistant_chat" : room.kind === "app" ? "app_exchange"
    : room.kind === "group" ? "human_group" : "human_dm";
  return kind === "assistant_chat"
    ? { kind, id: room.id, agentPrincipal: room.agentPrincipal as string }
    : { kind, id: room.id };
}

function sourceKeyOf(room: Pick<CollectorRoom, "id" | "kind" | "agentPrincipal">): string {
  const kind = room.kind === "agent" ? "assistant_chat" : room.kind === "app" ? "app_exchange"
    : room.kind === "group" ? "human_group" : "human_dm";
  return sourceKey({ kind, id: room.id,
    ...(kind === "assistant_chat" && room.agentPrincipal ? { agentPrincipal: room.agentPrincipal } : {}) });
}

function addSource(context: ReaderContext, room: CollectorRoom): void {
  const source = roomSource(room);
  const key = sourceKey(source);
  if (!context.sources.some((existing) => sourceKey(existing) === key)) context.sources.push(source);
}

function visibilityOf(policy: ChatViewRoomPolicy): Visibility {
  if (policy.historyVisibility) return policy.historyVisibility;
  return policy.kind === "group" ? "shared" : "joined";
}

function roomContext(room: CollectorRoom, fence: boolean): RoomContext {
  return { id: room.id, kind: room.kind, epoch: room.epoch, visibility: room.visibility,
    agentPrincipal: room.agentPrincipal, agentMatrixUser: room.agentMatrixUser, accountFence: fence };
}

function noteEventTimes(room: CollectorRoom, events: Array<Record<string, unknown>>): void {
  for (const event of events) {
    if (integer(event.origin_server_ts)) room.lastEventAt = Math.max(room.lastEventAt, event.origin_server_ts);
  }
}

function newRoom(policy: ChatViewRoomPolicy, binding: AgentRoomBinding | null, ingested: boolean): CollectorRoom {
  return {
    id: policy.id,
    kind: policy.kind,
    epoch: 1,
    state: "included",
    ingested,
    unbound: policy.kind === "agent" && !binding,
    poison: null,
    lastEventAt: 0,
    agentPrincipal: binding?.agentPrincipal ?? null,
    agentMatrixUser: binding?.matrixUser ?? null,
    visibility: visibilityOf(policy),
    backfill: ingested ? "pending" : null,
    forward: null,
  };
}

function suppressionDecision(withdrawal: CollectorWithdrawal): Record<string, unknown> {
  return {
    action: "suppress",
    roomId: withdrawal.roomId,
    roomKind: withdrawal.kind,
    cause: withdrawal.cause,
    policyEpoch: withdrawal.policyEpoch,
    occurredAt: withdrawal.occurredAt,
    ...(withdrawal.kind === "agent" && withdrawal.agentPrincipal
      ? { agentPrincipal: withdrawal.agentPrincipal } : {}),
  };
}

function enqueueWithdrawal(state: CollectorCursorState, room: CollectorRoom, cause: WithdrawalCause, at: number): void {
  if (room.kind === "agent" && !room.agentPrincipal) return; // an unbound room was never a source
  if (state.withdrawals.length >= MATRIX_COLLECTOR_LIMITS.maxWithdrawals) fail("invalid_checkpoint");
  state.withdrawals.push({ roomId: room.id, kind: room.kind, cause, policyEpoch: room.epoch,
    occurredAt: at, agentPrincipal: room.agentPrincipal });
}

function dropFromQueue(state: CollectorCursorState, roomId: string): void {
  state.queue = state.queue.filter((id) => id !== roomId);
}

function authorKind(room: Pick<CollectorRoom, "kind" | "agentMatrixUser">, sender: string,
  ownerUserId: string, agentUsers: ReadonlySet<string>): "owner" | "human" | "agent" | "app" | "unresolved" {
  if (sender === ownerUserId) return "owner";
  if (agentUsers.has(sender)) return "agent";
  if (room.kind === "agent") {
    // The projection's matrixUser is the only proof that a non-owner sender is
    // this assistant. Without it, a guest is not guessed to be an agent.
    if (room.agentMatrixUser) return sender === room.agentMatrixUser ? "agent" : "human";
    return "unresolved";
  }
  if (room.kind === "app") return "app";
  return "human";
}

function markedGoogle(event: Record<string, unknown>): boolean {
  const content = isRecord(event.content) ? event.content : {};
  const marks = [content["io.atum.provenance"], isRecord(content["m.new_content"]) ? content["m.new_content"]["io.atum.provenance"] : undefined];
  return marks.some((mark) => isRecord(mark) && mark.google === true);
}

function eventBase(event: Record<string, unknown>): boolean {
  return text(event.event_id) && event.event_id.length <= EVENT_MAX && event.event_id.startsWith("$")
    && text(event.sender) && event.sender.length <= SENDER_MAX && MATRIX_USER.test(event.sender)
    && integer(event.origin_server_ts) && event.origin_server_ts <= REVISION_TS_MAX;
}

function tooLong(value: string): boolean {
  return value.length > MATRIX_COLLECTOR_LIMITS.maxTextChars * 2
    || Array.from(value).length > MATRIX_COLLECTOR_LIMITS.maxTextChars;
}

async function matchesOptOut(optOut: MatrixRoomOptOut | undefined, roomId: string, owner: ChatViewOwner): Promise<boolean> {
  if (!optOut) return false;
  if (typeof optOut === "function") return Boolean(await optOut(roomId, owner));
  if (optOut instanceof Set) return optOut.has(roomId);
  if (Array.isArray(optOut)) return optOut.includes(roomId);
  return false;
}

/**
 * Authoritative eligibility over the room policy the transport attached. It never
 * invents a source, a room kind or an epoch; a malformed/surplus event is skipped
 * rather than aborting the whole page. Google-marked events are skipped before any
 * envelope exists, matching the managed source policy.
 */
function eligibility(record: CollectorRecord, now: () => number, ownerUserId: string,
  agentUsers: ReadonlySet<string>, unresolved: (roomId: string, sender: string) => void,
  optedOutIds?: ReadonlySet<string>): Record<string, unknown> {
  if (!isRecord(record)) fail("invalid_matrix_page");
  if ("decision" in record) return record.decision as Record<string, unknown>;
  const shaped = record as EventRecord;
  const event = shaped.event;
  if (!isRecord(event) || !eventBase(event)) return { action: "skip", reason: "unsupported_event" };
  if (markedGoogle(event)) return { action: "skip", reason: "google_derived" };
  const room = shaped.room;
  if (optedOutIds?.has(room.id)) return { action: "skip", reason: "opted_out" };
  const content = isRecord(event.content) ? event.content : null;
  const relates = content && isRecord(content["m.relates_to"]) ? content["m.relates_to"] : {};
  const eventKind = event.type === "m.room.redaction" ? "redaction"
    : relates.rel_type === "m.replace" ? "edit" : "message";
  // A per-message revision that preserves kind order inside one millisecond: an
  // edit outranks its original and a redaction outranks both, even when Synapse
  // gave them the same origin_server_ts (backfill may deliver newest first).
  const revision = Math.max(1, Number(event.origin_server_ts) * 4
    + (eventKind === "redaction" ? 2 : eventKind === "edit" ? 1 : 0));
  const author = authorKind(room, String(event.sender), ownerUserId, agentUsers);
  if (author === "unresolved") {
    unresolved(room.id, String(event.sender));
    return { action: "skip", reason: "unresolved_author" };
  }
  const base = {
    action: "ingest",
    roomId: room.id,
    roomKind: room.kind,
    revision,
    observedTime: now(),
    authorKind: author,
    policyEpoch: room.epoch,
    visibility: room.visibility,
    accountFence: room.accountFence,
    googleDerived: false,
    ...(room.kind === "agent" && room.agentPrincipal ? { agentPrincipal: room.agentPrincipal } : {}),
  };
  if (event.type === "m.room.redaction") {
    const redacts = event.redacts ?? (content ? content.redacts : undefined);
    if (!text(redacts) || redacts.length > EVENT_MAX || !redacts.startsWith("$")) {
      return { action: "skip", reason: "unsupported_event" };
    }
    return base;
  }
  if (event.type !== "m.room.message" || !content) return { action: "skip", reason: "unsupported_event" };
  if (relates.rel_type === "m.replace") {
    const replacement = isRecord(content["m.new_content"]) ? content["m.new_content"].body : undefined;
    if (!text(relates.event_id) || relates.event_id.length > EVENT_MAX || !relates.event_id.startsWith("$")
      || typeof replacement !== "string" || tooLong(replacement)) {
      return { action: "skip", reason: "unsupported_event" };
    }
    const stripped = withoutReplyFallback(replacement);
    return stripped === replacement ? base : { ...base, text: stripped };
  }
  const msgtype = asString(content.msgtype) ?? "m.text";
  if (!["m.text", "m.notice", "m.emote"].includes(msgtype) || typeof content.body !== "string"
    || tooLong(content.body)) {
    return { action: "skip", reason: "unsupported_event" };
  }
  // REQ-AGENT-INCOGNITO-01 §5.2 + T2.8: strip automatic Matrix reply quotes using chat-view's function.
  const stripped = withoutReplyFallback(content.body);
  return stripped === content.body ? base : { ...base, text: stripped };
}

function parseAgentProjection(value: unknown): AgentProjection {
  if (!Array.isArray(value)) fail("agent_projection_unavailable");
  const rooms = new Map<string, AgentRoomBinding>();
  const users = new Set<string>();
  for (const row of value) {
    if (!isRecord(row)) continue;
    const matrixUser = asString(row.matrixUser);
    if (matrixUser && MATRIX_USER.test(matrixUser)) users.add(matrixUser);
    const roomId = asString(row.roomId), agentPrincipal = asString(row.agentPrincipal);
    if (!roomIdValid(roomId) || !agentPrincipal || !UUID.test(agentPrincipal)) continue;
    rooms.set(roomId, { agentPrincipal, matrixUser: matrixUser && MATRIX_USER.test(matrixUser) ? matrixUser : null });
  }
  return { rooms, users };
}

function initialCursor(owner: ChatViewOwner, origin: string, connection: string): CollectorCursorState {
  return { v: COLLECTOR_VERSION, owner: owner.principal, origin, connection, discovery: null,
    fence: false, fenceSince: null, rooms: {}, queue: [], withdrawals: [], probe: 0, idle: 0 };
}

function decodeRoom(id: string, value: unknown): CollectorRoom {
  if (!isRecord(value) || value.id !== id || !roomIdValid(id) || !["agent", "app", "group", "person"].includes(String(value.kind))
    || !positive(value.epoch) || !["included", "left", "encrypted", "tombstoned", "opted_out"].includes(String(value.state))
    || typeof value.ingested !== "boolean" || typeof value.unbound !== "boolean" || !integer(value.lastEventAt)
    || !(value.poison === null || (isRecord(value.poison)
      && ["backfill", "forward"].includes(String(value.poison.surface))
      && (value.poison.cursor === null || token(value.poison.cursor))
      && integer(value.poison.status) && value.poison.status >= 100 && value.poison.status <= 599
      && ["invalid_cursor", "invalid_request"].includes(String(value.poison.reason))
      && integer(value.poison.at) && positive(value.poison.attempts)))
    || !(value.agentPrincipal === null || (typeof value.agentPrincipal === "string" && UUID.test(value.agentPrincipal)))
    || !(value.agentMatrixUser === null || (typeof value.agentMatrixUser === "string" && MATRIX_USER.test(value.agentMatrixUser)))
    || !["invited", "joined", "shared", "world_readable", "not_applicable"].includes(String(value.visibility))
    || !(value.backfill === null || value.backfill === "pending" || token(value.backfill))
    || !(value.forward === null || token(value.forward))
    || !(value.policyGeneration === undefined || integer(value.policyGeneration))) fail("invalid_checkpoint");
  return value as unknown as CollectorRoom;
}

function decodeWithdrawal(value: unknown): CollectorWithdrawal {
  if (!isRecord(value) || !roomIdValid(value.roomId)
    || !["agent", "app", "group", "person"].includes(String(value.kind))
    || !["left", "encrypted", "revoked", "tombstoned", "opted_out"].includes(String(value.cause))
    || !positive(value.policyEpoch) || !integer(value.occurredAt)) {
    fail("invalid_checkpoint");
  }
  const principalValid = value.kind === "agent"
    ? typeof value.agentPrincipal === "string" && UUID.test(value.agentPrincipal)
    : value.agentPrincipal === null;
  if (!principalValid) fail("invalid_checkpoint");
  return value as unknown as CollectorWithdrawal;
}

function decodeCursor(value: string, owner: ChatViewOwner, origin: string, connection: string): CollectorCursorState {
  let parsed: unknown;
  try { parsed = JSON.parse(value); } catch { fail("invalid_checkpoint"); }
  if (!isRecord(parsed) || parsed.v !== COLLECTOR_VERSION) fail("invalid_checkpoint");
  if (parsed.owner !== owner.principal || parsed.origin !== origin || parsed.connection !== connection) fail("stale_checkpoint");
  if (!(parsed.discovery === null || token(parsed.discovery)) || typeof parsed.fence !== "boolean"
    || !(parsed.fenceSince === null || integer(parsed.fenceSince)) || parsed.fence !== (parsed.fenceSince !== null)
    || !isRecord(parsed.rooms) || !Array.isArray(parsed.queue) || !Array.isArray(parsed.withdrawals)
    || !integer(parsed.probe) || !integer(parsed.idle)) fail("invalid_checkpoint");
  const rooms: Record<string, CollectorRoom> = {};
  for (const [id, room] of Object.entries(parsed.rooms)) {
    if (Object.keys(rooms).length >= MATRIX_COLLECTOR_LIMITS.maxRooms) fail("invalid_checkpoint");
    rooms[id] = decodeRoom(id, room);
  }
  const queue = parsed.queue.map((id) => {
    if (typeof id !== "string" || !rooms[id]) fail("invalid_checkpoint");
    return id;
  });
  if (parsed.withdrawals.length > MATRIX_COLLECTOR_LIMITS.maxWithdrawals) fail("invalid_checkpoint");
  const withdrawals = parsed.withdrawals.map(decodeWithdrawal);
  return { v: COLLECTOR_VERSION, owner: owner.principal, origin, connection,
    discovery: parsed.discovery as string | null, fence: parsed.fence, fenceSince: parsed.fenceSince as number | null,
    rooms, queue, withdrawals, probe: Number(parsed.probe), idle: Number(parsed.idle) };
}

function encodeCursor(state: CollectorCursorState): string {
  const encoded = JSON.stringify(state);
  if (encoded.length > MATRIX_COLLECTOR_LIMITS.maxCursor) fail("checkpoint_too_large");
  return encoded;
}

function unknownPosition(body: unknown): boolean {
  return isRecord(body) && (body.errcode === "M_UNKNOWN_POS" || body.errcode === "M_UNKNOWN");
}

function syncFilter(): string {
  return JSON.stringify({
    presence: { types: [] },
    account_data: { types: ["io.atum.google_fence"] },
    room: {
      ephemeral: { types: [] },
      account_data: { types: [] },
      state: { types: CHAT_VIEW_STATE_TYPES, lazy_load_members: true },
      timeline: { limit: 0, types: CHAT_VIEW_MESSAGE_TYPES, lazy_load_members: true },
    },
  });
}

function messagesFilter(): string {
  return JSON.stringify({ types: CHAT_VIEW_MESSAGE_TYPES, lazy_load_members: true });
}

function checkpointFor(brain: any, fence: () => Promise<void>,
  signal?: AbortSignal): { load(): Promise<string | null>; commit(change: { expectedCursor: string | null; nextCursor: string }): Promise<void> } {
  let cursor: string | null = null;
  let revision: number | null = null;
  let loaded = false;
  return {
    async load() {
      if (!loaded) {
        const row = await brain.readCollectionCheckpoint(MATRIX_COLLECTOR_LIMITS.checkpointSource);
        if (row !== null && row !== undefined) {
          if (!isRecord(row) || typeof row.cursor !== "string" || !positive(row.revision)) fail("invalid_checkpoint");
          cursor = row.cursor;
          revision = Number(row.revision);
        }
        loaded = true;
      }
      return cursor;
    },
    async commit({ expectedCursor, nextCursor }) {
      if (!loaded || expectedCursor !== cursor) fail("checkpoint_conflict");
      if (typeof nextCursor !== "string" || nextCursor.length > MATRIX_COLLECTOR_LIMITS.maxCursor) fail("checkpoint_too_large");
      // Re-read the external account state immediately before the durable
      // advance. Even if a control notification never reaches this instance, an
      // Off/Forget or a newer control revision cannot get a stale page committed.
      await fence();
      if (signal?.aborted) fail("aborted");
      try {
        const row = await brain.compareAndSetCollectionCheckpoint({
          source: MATRIX_COLLECTOR_LIMITS.checkpointSource,
          expectedCursor: cursor,
          expectedRevision: revision,
          nextCursor,
        });
        if (!isRecord(row) || !positive(row.revision)) fail("invalid_checkpoint");
        cursor = nextCursor;
        revision = Number(row.revision);
      } catch (error) {
        if ((error as { code?: string } | null)?.code === "checkpoint_conflict") fail("checkpoint_conflict");
        throw error;
      }
    },
  };
}

export function matrixCollector(deps: MatrixCollectorDeps) {
  const origin = originOf(deps.homeserverUrl);
  const sourceClock = deps.now ?? Date.now;
  const now = (): number => {
    const value = sourceClock();
    if (!Number.isSafeInteger(value) || value < 0) fail("invalid_clock");
    return value;
  };
  const pageSize = deps.pageSize ?? MATRIX_COLLECTOR_LIMITS.pageSize;
  const maxPages = deps.maxPages ?? MATRIX_COLLECTOR_LIMITS.maxPages;
  if (!positive(pageSize) || pageSize > MATRIX_INGEST_LIMITS.maxPageSize
    || !positive(maxPages) || maxPages > MATRIX_INGEST_LIMITS.maxPages) fail("invalid_bound");
  now();
  const sessions = chatViewSessions({
    mas: deps.mas, rpc: deps.rpc, homeserverUrl: origin, now,
    ...(deps.fetch ? { fetch: deps.fetch } : {}), ...(deps.report ? { report: deps.report } : {}),
  });

  function transportFor(owner: ChatViewOwner, connection: string, ownerUserId: string,
    agents: Map<string, AgentRoomBinding>, readerContext: ReaderContext,
    notifyFence: (since: number) => Promise<void>,
    isOptedOut: (roomId: string) => Promise<boolean>,
    optedOutIds: Set<string>,
    sqlRooms: ReadonlyMap<string, ChatMemoryCollectorRoom>): CollectorTransport {
    const http = sessions.http(owner);
    let discovered = false;
    let reconciledSql = false;
    let sqlRebuiltCursor = false;
    let state: CollectorCursorState | null = null;

    const call = async (method: "GET", path: string, options: MatrixHttpRequest,
      signal?: AbortSignal): Promise<MatrixHttpResponse> => {
      if (signal?.aborted) fail("aborted");
      try {
        return await http(method, path, { ...options, ...(signal ? { signal } : {}) });
      } catch (error) {
        if (signal?.aborted) fail("aborted");
        if (error instanceof ChatViewError) throw error;
        fail("homeserver_unavailable");
      }
    };
    function reject(what: string, response: MatrixHttpResponse): never {
      if (response.status === 429) fail("homeserver_rate_limited", 429);
      if (response.status >= 500) fail("homeserver_unavailable", response.status);
      fail("homeserver_rejected", response.status);
    }

    function enqueue(room: CollectorRoom, cause: WithdrawalCause, at = room.lastEventAt): void {
      enqueueWithdrawal(state as CollectorCursorState, room, cause, at);
    }

    function poison(room: CollectorRoom, surface: "backfill" | "forward", cursor: string | null,
      response: MatrixHttpResponse): void {
      const errcode = isRecord(response.json) ? asString(response.json.errcode) : undefined;
      const reason = errcode === "M_UNKNOWN_POS" || errcode === "M_UNKNOWN" ? "invalid_cursor" : "invalid_request";
      room.poison = { surface, cursor, status: response.status, reason, at: now(),
        attempts: (room.poison?.attempts ?? 0) + 1 };
      // Keep room.backfill/room.forward exactly where they were: the diagnosis
      // carries the original cursor and an explicit rearm retries it. No reset.
    }

    function stateEventAt(raw: Record<string, unknown>, type: string): number {
      const state = asArray(isRecord(raw.state) ? raw.state.events : []).filter(isRecord);
      const timeline = asArray(isRecord(raw.timeline) ? raw.timeline.events : []).filter(isRecord);
      const event = [...state, ...timeline].find((candidate) => candidate.type === type
        && (type === "m.room.member" ? candidate.state_key === ownerUserId : (candidate.state_key ?? "") === ""));
      return event && integer(event.origin_server_ts) ? event.origin_server_ts : 0;
    }

    function applyRoom(id: string, raw: Record<string, unknown>, optedOut = false): void {
      const current = state as CollectorCursorState;
      // Delta sync need not repeat the tombstone when another policy changes.
      if (current.rooms[id]?.state === "tombstoned") return;
      const policy = chatViewRoomPolicy(id, raw);
      if (policy.control) {
        const known = current.rooms[id];
        if (known && known.state === "included") {
          enqueue(known, "left");
          known.state = "left"; known.backfill = null; known.forward = null;
        }
        if (known) known.poison = null;
        dropFromQueue(current, id);
        return;
      }
      if (policy.tombstoned || policy.encrypted || optedOut) {
        const cause: WithdrawalCause = policy.tombstoned ? "tombstoned" : policy.encrypted ? "encrypted" : "opted_out";
        const at = cause === "opted_out"
          ? now()
          : stateEventAt(raw, policy.tombstoned ? "m.room.tombstone" : "m.room.encryption");
        let room = current.rooms[id];
        if (!room) {
          room = newRoom(policy, policy.kind === "agent" ? agents.get(id) ?? null : null, false);
          room.state = cause;
          current.rooms[id] = room;
        } else {
          // A terminal delete supersedes even a completed opt-out withdrawal.
          if (room.state === "included" || cause === "tombstoned") enqueue(room, cause, Math.max(room.lastEventAt, at));
          room.kind = policy.kind;
          room.visibility = visibilityOf(policy);
          room.state = cause;
          room.backfill = null; room.forward = null; room.unbound = false; room.poison = null;
        }
        dropFromQueue(current, id);
        return;
      }
      const binding = policy.kind === "agent" ? agents.get(id) ?? null : null;
      let room = current.rooms[id];
      if (policy.kind === "agent" && !binding) {
        if (!room) {
          room = newRoom(policy, null, false);
          current.rooms[id] = room;
        } else if (room.state === "included" && room.agentPrincipal) {
          enqueue(room, "revoked");
          room.ingested = true;
        }
        room.kind = "agent"; room.visibility = visibilityOf(policy); room.state = "included";
        room.unbound = true; room.agentPrincipal = null; room.agentMatrixUser = null;
        room.backfill = null; room.forward = null; room.poison = null;
        dropFromQueue(current, id);
        return;
      }
      const sqlPolicyRoom = sqlRooms.get(id);
      const previousState = room?.state;
      const previousUnbound = room?.unbound ?? false;
      const previousAgent = room?.agentPrincipal ?? null;
      const everIngested = room?.ingested ?? false;
      if (!room) {
        room = newRoom(policy, binding, !sqlPolicyRoom);
        if (sqlPolicyRoom) {
          room.ingested = true;
          room.backfill = null;
          room.forward = sqlPolicyRoom.state === "included" ? sqlPolicyRoom.resumeToken : null;
          room.policyGeneration = sqlPolicyRoom.generation;
          room.epoch = Math.max(1, (sqlPolicyRoom.sinkEpoch ?? 0) + 1);
          current.rooms[id] = room;
          return;
        }
        current.rooms[id] = room;
        current.queue.push(id);
        return;
      }
      room.kind = policy.kind;
      room.visibility = visibilityOf(policy);
      room.unbound = false;
      if (binding) {
        room.agentPrincipal = binding.agentPrincipal;
        room.agentMatrixUser = binding.matrixUser;
      } else {
        room.agentPrincipal = null;
        room.agentMatrixUser = null;
      }
      room.state = "included";
      if (previousAgent && binding && binding.agentPrincipal !== previousAgent) {
        // The source identity changed: withdraw the old assistant source, then let
        // the new one start at a newer epoch without replaying old history.
        enqueueWithdrawal(current, { ...room, agentPrincipal: previousAgent }, "revoked", room.lastEventAt);
        room.epoch += 1;
        room.ingested = true;
        room.backfill = null; room.forward = sqlPolicyRoom ? room.forward : null; room.poison = null;
        dropFromQueue(current, id);
      } else if (previousState !== "included") {
        // Rejoining/re-inclusion never resurrects history a withdrawal removed.
        room.epoch += 1;
        room.ingested = everIngested;
        room.backfill = null; room.forward = sqlPolicyRoom ? (sqlPolicyRoom.resumeToken ?? null) : null; room.poison = null;
        dropFromQueue(current, id);
      } else if (previousUnbound) {
        room.epoch += 1;
        room.poison = null;
        if (everIngested || sqlPolicyRoom) {
          room.backfill = null; room.forward = sqlPolicyRoom ? room.forward : null; dropFromQueue(current, id);
        } else {
          room.ingested = true; room.backfill = "pending"; room.forward = null;
          if (!current.queue.includes(id)) current.queue.push(id);
        }
      }
      if (sqlPolicyRoom) {
        room.backfill = null;
        dropFromQueue(current, id);
      }
      if (!room.ingested) room.ingested = true;
      if (room.backfill === "pending" && !current.queue.includes(id)) current.queue.push(id);
    }

    async function discover(limit: number, signal?: AbortSignal): Promise<"ok" | "retry"> {
      const current = state as CollectorCursorState;
      const initial = current.discovery === null;
      const query: Record<string, string> = { filter: syncFilter(), timeout: "0", set_presence: "offline" };
      if (!initial) query.since = current.discovery as string;
      const response = await call("GET", "/_matrix/client/v3/sync", { query, sinceSync: true }, signal);
      if (response.status === 400 && unknownPosition(response.json)) {
        // The sync token is a discovery cursor only. Drop it and let the next page
        // do a fresh initial sync; per-room forward tokens remain authoritative.
        current.discovery = null;
        return "retry";
      }
      if (response.status !== 200) reject("sync", response);
      const body = response.json;
      if (!isRecord(body) || !text(body.next_batch)) fail("invalid_matrix_page");
      const overview = isRecord(body.rooms) ? body.rooms : {};
      const joined = isRecord(overview.join) ? overview.join : {};
      const left = isRecord(overview.leave) ? overview.leave : {};
      const account = isRecord(body.account_data) ? body.account_data : {};
      const events = asArray(account.events).filter(isRecord);
      const fenceEvent = events.find((event) => event.type === "io.atum.google_fence");
      if (fenceEvent) {
        if (!isRecord(fenceEvent.content) || fenceEvent.content.v !== 1 || !integer(fenceEvent.content.since)) {
          fail("invalid_source_event");
        }
        const since = Number(fenceEvent.content.since);
        current.fence = true;
        current.fenceSince = current.fenceSince === null ? since : Math.min(current.fenceSince, since);
      }

      if (initial) {
        for (const [id, room] of Object.entries(current.rooms)) {
          if (room.state === "included" && !Object.prototype.hasOwnProperty.call(joined, id)
            && !Object.prototype.hasOwnProperty.call(left, id)) {
            enqueue(room, "left");
            room.state = "left"; room.backfill = null; room.forward = null; room.poison = null;
            dropFromQueue(current, id);
          }
        }
      }
      for (const [id, raw] of Object.entries(left)) {
        const room = current.rooms[id];
        if (room?.state === "included") {
          const at = isRecord(raw) ? stateEventAt(raw, "m.room.member") : 0;
          enqueue(room, "left", Math.max(room.lastEventAt, at));
          room.state = "left"; room.backfill = null; room.forward = null; room.poison = null;
          dropFromQueue(current, id);
        }
      }
      for (const [id, raw] of Object.entries(joined)) {
        if (isRecord(raw) && roomIdValid(id)) {
          const optedOut = await isOptedOut(id);
          if (optedOut) optedOutIds.add(id);
          applyRoom(id, raw, optedOut);
        }
      }
      // Enforce per-room opt-out even for quiet rooms that did not appear in a delta /sync join.
      for (const room of Object.values(current.rooms)) {
        if (room.state === "included" && await isOptedOut(room.id)) {
          optedOutIds.add(room.id);
          enqueue(room, "opted_out", Math.max(room.lastEventAt, now()));
          room.state = "opted_out"; room.backfill = null; room.forward = null; room.poison = null;
          dropFromQueue(current, room.id);
        }
      }
      current.discovery = body.next_batch;
      current.queue = current.queue.filter((id) => {
        const room = current.rooms[id];
        return room?.state === "included" && !room.unbound && room.backfill !== null;
      });
      if (current.queue.length > MATRIX_COLLECTOR_LIMITS.maxRooms) fail("invalid_checkpoint");
      return "ok";
    }

    function drainWithdrawals(limit: number): CollectorRecord[] {
      const current = state as CollectorCursorState;
      const records: CollectorRecord[] = [];
      while (records.length < limit && current.withdrawals.length > 0) {
        records.push({ decision: suppressionDecision(current.withdrawals.shift() as CollectorWithdrawal) });
      }
      return records;
    }

    function nextBackfill(): string | null {
      const current = state as CollectorCursorState;
      for (const id of current.queue) {
        const room = current.rooms[id];
        if (room?.state === "included" && !room.unbound && room.backfill !== null && room.poison === null) return id;
      }
      return null;
    }

    async function backfillPage(id: string, limit: number, signal?: AbortSignal): Promise<CollectorRecord[]> {
      const current = state as CollectorCursorState;
      const room = current.rooms[id];
      if (!room) fail("invalid_checkpoint");
      const from = room.backfill === "pending" ? null : room.backfill;
      const query: Record<string, string> = { dir: "b", limit: String(limit), filter: messagesFilter() };
      if (from) query.from = from;
      const response = await call("GET", `/_matrix/client/v3/rooms/${encodeURIComponent(room.id)}/messages`, { query }, signal);
      if (response.status === 403 || response.status === 404) {
        enqueue(room, "left");
        room.state = "left"; room.backfill = null; room.forward = null; room.poison = null;
        dropFromQueue(current, id);
        return [];
      }
      if (response.status === 400) {
        poison(room, "backfill", from, response);
        return [];
      }
      if (response.status !== 200) reject("messages", response);
      const body = response.json;
      if (!isRecord(body) || !Array.isArray(body.chunk)) fail("invalid_matrix_page");
      const chunk = body.chunk.filter(isRecord);
      const start = asString(body.start);
      const end = asString(body.end);
      if (room.forward === null && start) room.forward = start;
      if (end === undefined || end === null) {
        room.backfill = null; dropFromQueue(current, id);
      } else if (end === from) {
        if (chunk.length > 0) fail("invalid_matrix_page");
        room.backfill = null; dropFromQueue(current, id);
      } else {
        room.backfill = end;
      }
      noteEventTimes(room, chunk);
      addSource(readerContext, room);
      const context = roomContext(room, current.fence);
      return chunk.slice().reverse().map((event) => ({ event, room: context }));
    }

    async function forwardPage(limit: number, signal?: AbortSignal): Promise<{ records: CollectorRecord[]; done: boolean }> {
      const current = state as CollectorCursorState;
      const candidates = Object.values(current.rooms)
        .filter((room) => room.state === "included" && !room.unbound && room.poison === null
          && (room.kind !== "agent" || room.agentPrincipal !== null))
        .sort((left, right) => left.id < right.id ? -1 : left.id > right.id ? 1 : 0);
      if (candidates.length === 0) {
        current.idle = 0; current.probe = 0;
        return { records: [], done: true };
      }
      const room = candidates[current.probe % candidates.length] as CollectorRoom;
      current.probe = (current.probe + 1) % candidates.length;
      if (room.forward === null) {
        const response = await call("GET", `/_matrix/client/v3/rooms/${encodeURIComponent(room.id)}/messages`,
          { query: { dir: "b", limit: "1", filter: messagesFilter() } }, signal);
        if (response.status === 403 || response.status === 404) {
          enqueue(room, "left");
          room.state = "left"; room.backfill = null; room.forward = null; room.poison = null;
          dropFromQueue(current, room.id);
          return { records: [], done: false };
        }
        if (response.status === 400) {
          poison(room, "forward", null, response);
          return { records: [], done: false };
        }
        if (response.status !== 200) reject("messages", response);
        const body = response.json;
        if (!isRecord(body) || !Array.isArray(body.chunk) || !text(body.start)) fail("invalid_matrix_page");
        noteEventTimes(room, body.chunk.filter(isRecord));
        room.forward = body.start;
        current.idle = 0;
        return { records: [], done: false };
      }
      const response = await call("GET", `/_matrix/client/v3/rooms/${encodeURIComponent(room.id)}/messages`,
        { query: { dir: "f", from: room.forward, limit: String(limit), filter: messagesFilter() } }, signal);
      if (response.status === 403 || response.status === 404) {
        enqueue(room, "left");
        room.state = "left"; room.backfill = null; room.forward = null; room.poison = null;
        dropFromQueue(current, room.id);
        return { records: [], done: false };
      }
      if (response.status === 400) {
        poison(room, "forward", room.forward, response);
        return { records: [], done: false };
      }
      if (response.status !== 200) reject("messages", response);
      const body = response.json;
      if (!isRecord(body) || !Array.isArray(body.chunk)) fail("invalid_matrix_page");
      const chunk = body.chunk.filter(isRecord);
      const end = asString(body.end);
      if (chunk.length > 0 && !end) fail("invalid_matrix_page");

      // REQ-AGENT-INCOGNITO-01 §5.2: In a room with a SQL OFF boundary, check every content
      // event's own stream position (and an edit's target position) via `/context/{event}?limit=0`
      // BEFORE advancing `room.forward`. Redactions pass unchanged.
      const sqlPolicyRoom = sqlRooms.get(room.id);
      const boundary = sqlPolicyRoom && sqlPolicyRoom.state === "included" && sqlPolicyRoom.resumePosition !== null
        ? sqlPolicyRoom.resumePosition
        : null;
      let admittedChunk = chunk;
      if (boundary !== null && chunk.length > 0) {
        admittedChunk = [];
        for (const event of chunk) {
          if (event.type === "m.room.redaction") {
            admittedChunk.push(event);
            continue;
          }
          if (event.type !== "m.room.message") {
            admittedChunk.push(event);
            continue;
          }
          const eventId = asString(event.event_id);
          if (!eventId) continue;
          const posRes = await fetchEventStreamPosition(http, room.id, eventId, signal);
          if (posRes.status === "unavailable") {
            if (signal?.aborted) fail("aborted");
            if (posRes.httpStatus === 429) fail("homeserver_rate_limited", 429);
            fail("homeserver_unavailable", posRes.httpStatus);
          }
          if (posRes.status !== "ok" || posRes.position <= boundary) {
            continue;
          }
          const content = isRecord(event.content) ? event.content : null;
          const relates = content && isRecord(content["m.relates_to"]) ? content["m.relates_to"] : null;
          if (relates?.rel_type === "m.replace") {
            const targetId = asString(relates.event_id);
            if (!targetId) continue;
            const targetRes = await fetchEventStreamPosition(http, room.id, targetId, signal);
            if (targetRes.status === "unavailable") {
              if (signal?.aborted) fail("aborted");
              if (targetRes.httpStatus === 429) fail("homeserver_rate_limited", 429);
              fail("homeserver_unavailable", targetRes.httpStatus);
            }
            if (targetRes.status !== "ok" || targetRes.position <= boundary) {
              continue;
            }
          }
          admittedChunk.push(event);
        }
      }

      const forwardAdvanced = Boolean(end && end !== room.forward);
      if (end && end !== room.forward) room.forward = end;
      if (chunk.length === 0) {
        current.idle += 1;
        const done = current.idle >= candidates.length;
        if (done) current.idle = 0;
        return { records: [], done };
      }
      current.idle = 0;
      noteEventTimes(room, chunk);
      if (admittedChunk.length === 0) {
        return { records: [], done: !forwardAdvanced };
      }
      addSource(readerContext, room);
      const context = roomContext(room, current.fence);
      return { records: admittedChunk.map((event) => ({ event, room: context })), done: false };
    }

    // REQ-AGENT-INCOGNITO-01 §4.4 Step 4: Rebuild cursor rooms from SQL on every pass
    // whenever a room with a policy row is missing or has a different `policyGeneration`.
    function reconcileCursorWithSql(current: CollectorCursorState): void {
      if (reconciledSql) return;
      reconciledSql = true;
      for (const sqlRoom of sqlRooms.values()) {
        const existing = current.rooms[sqlRoom.roomId];
        if (!existing || existing.policyGeneration !== sqlRoom.generation) {
          sqlRebuiltCursor = true;
          const nextEpoch = Math.max(existing?.epoch ?? 1, (sqlRoom.sinkEpoch ?? 0) + 1);
          const nextState: RoomState = existing?.state === "tombstoned"
            ? "tombstoned"
            : sqlRoom.state === "included"
              ? "included"
              : "opted_out";
          const nextForward = nextState === "included" ? sqlRoom.resumeToken : null;
          if (!existing) {
            const binding = agents.get(sqlRoom.roomId) ?? null;
            current.rooms[sqlRoom.roomId] = {
              id: sqlRoom.roomId,
              kind: binding ? "agent" : "person",
              epoch: nextEpoch,
              state: nextState,
              ingested: true,
              unbound: false,
              poison: null,
              lastEventAt: 0,
              agentPrincipal: binding?.agentPrincipal ?? null,
              agentMatrixUser: binding?.matrixUser ?? null,
              visibility: "joined",
              backfill: null,
              forward: nextForward,
              policyGeneration: sqlRoom.generation,
            };
          } else {
            existing.state = nextState;
            existing.epoch = nextEpoch;
            existing.ingested = true;
            existing.backfill = null;
            existing.poison = null;
            existing.forward = nextForward;
            existing.policyGeneration = sqlRoom.generation;
          }
          dropFromQueue(current, sqlRoom.roomId);
        }
      }
    }

    return {
      async readPage(input: PageInput): Promise<CollectorPage> {
        if (input.signal?.aborted) fail("aborted");
        if (!positive(input.limit) || input.limit > MATRIX_INGEST_LIMITS.maxPageSize) fail("invalid_bound");
        const current = input.cursor === null
          ? initialCursor(owner, origin, connection)
          : decodeCursor(input.cursor, owner, origin, connection);
        state = current;
        reconcileCursorWithSql(current);
        // `idle` measures one invocation's forward sweep. The final done page is
        // intentionally not committed, so a carried idle count must not let the
        // next invocation declare completion before every room is probed again.
        if (!discovered) current.idle = 0;
        if (current.fenceSince !== null) await notifyFence(current.fenceSince);
        if (!discovered) {
          const outcome = await discover(input.limit, input.signal);
          if (outcome === "retry") {
            discovered = false;
            return { records: [], nextCursor: encodeCursor(current), done: false };
          }
          discovered = true;
          if (current.fenceSince !== null) await notifyFence(current.fenceSince);
        }
        const withdrawals = drainWithdrawals(input.limit);
        if (withdrawals.length > 0) {
          return { records: withdrawals, nextCursor: encodeCursor(current), done: false };
        }
        const backfill = nextBackfill();
        if (backfill !== null) {
          const records = await backfillPage(backfill, input.limit, input.signal);
          return { records, nextCursor: encodeCursor(current), done: false };
        }
        const forward = await forwardPage(input.limit, input.signal);
        // A page with no records and done=true is the adapter's "no progress"
        // shape; it must keep the caller's cursor. Any durable room progress was
        // already carried by a page with records or by the forward-init page.
        if (forward.records.length === 0 && forward.done) {
          if (sqlRebuiltCursor) {
            const nextCursor = encodeCursor(current);
            sqlRebuiltCursor = false;
            if (nextCursor !== input.cursor) {
              return { records: [], nextCursor, done: false };
            }
          }
          return { records: [], nextCursor: input.cursor, done: true };
        }
        const nextCursor = encodeCursor(current);
        if (forward.records.length > 0 && input.cursor !== null && nextCursor === input.cursor) {
          fail("invalid_matrix_page");
        }
        return { records: forward.records, nextCursor, done: false };
      },
      poisoned(): MatrixCollectorPoison[] {
        if (!state) return [];
        return Object.values(state.rooms).filter((room) => room.poison !== null)
          .map((room) => ({ roomId: room.id, surface: room.poison!.surface, status: room.poison!.status,
            reason: room.poison!.reason, at: room.poison!.at, attempts: room.poison!.attempts }))
          .sort((left, right) => left.roomId < right.roomId ? -1 : left.roomId > right.roomId ? 1 : 0);
      },
      fence(): { active: boolean; since: number | null } {
        return { active: state?.fence === true, since: state?.fenceSince ?? null };
      },
    };
  }

  const validateOwner = (owner: ChatViewOwner): void => {
    if (!text(owner?.principal) || !UUID.test(owner.principal) || !text(owner.issuer) || !text(owner.masUser)) {
      fail("not_configured");
    }
  };

  async function collect(runtime: MatrixCollectorRuntime, owner: ChatViewOwner,
    options: MatrixCollectOptions = {}): Promise<MatrixCollectResult> {
    validateOwner(owner);
    // REQ-AGENT-INCOGNITO-01 §4.4 Step 1: Admit on the 0259 revision.
    const control = await runtime.control.read(owner.principal);
    if (!control || control.state !== "on" || !positive(control.revision)) fail("memory_off");
    const admittedRevision = control.revision;

    // REQ-AGENT-INCOGNITO-01 §4.4 Step 2 (T1.10): Complete `chat_memory_list`; failure aborts the pass.
    let sqlPolicy: ChatMemoryListPayload;
    try {
      const parsed = parseChatMemoryListPayload(
        await deps.rpc("chat_memory_list", { p_owner: owner.principal }),
      );
      if (!parsed) fail("memory_unavailable");
      sqlPolicy = parsed;
    } catch (error) {
      if (error instanceof MatrixCollectorError) throw error;
      fail("memory_unavailable");
    }
    const sqlRooms = new Map<string, ChatMemoryCollectorRoom>(
      sqlPolicy.collectorRooms.map((room) => [room.roomId, { ...room }]),
    );

    let ownerUserId: string;
    let projection: AgentProjection;
    try {
      ownerUserId = await sessions.matrixUserId(owner);
      projection = parseAgentProjection(await deps.rpc("matrix_agents_projection", { p_owner: owner.principal }));
    } catch (error) {
      if (error instanceof MatrixCollectorError) throw error;
      if (error instanceof ChatViewError) throw error;
      fail("agent_projection_unavailable");
    }
    const connection = connectionKey(owner, origin);
    const agentUsers = projection.users;
    const unresolved = new Map<string, { roomId: string; count: number; senders: Set<string> }>();
    const noteUnresolved = (roomId: string, sender: string) => {
      const entry = unresolved.get(roomId) ?? { roomId, count: 0, senders: new Set<string>() };
      entry.count += 1;
      entry.senders.add(createHash("sha256").update(sender).digest("hex").slice(0, 16));
      unresolved.set(roomId, entry);
    };
    try {
      return await runtime.pool.use(owner.principal, async (brain, signal) => {
        const readerContext: ReaderContext = { principal: owner.principal, kind: "reader", sources: [] };
        const ownerContext: OwnerContext = { principal: owner.principal, kind: "owner", audience: { class: "private_owner" } };
        const fence = async () => {
          const current = await runtime.control.read(owner.principal);
          if (!current || current.state !== "on" || current.revision !== admittedRevision) fail("memory_off");
        };
        const baseCheckpoint = checkpointFor(brain, fence, signal);
        const sink = options.sink ?? deps.sink ?? null;
        let deliveredToSink = false;

        // REQ-AGENT-INCOGNITO-01 §4.4 Step 3 (T1.3, T1.4, T1.5, T1.6):
        // Discharge every owed purge in its own sink batch BEFORE any page is read, whether or
        // not the cursor knows the room and whether or not the room is currently included.
        const owedPurges = [...sqlRooms.values()]
          .filter((room) => room.purgeOwed && room.purgeDue !== null)
          .sort((a, b) => (a.roomId < b.roomId ? -1 : a.roomId > b.roomId ? 1 : 0));
        if (owedPurges.length > 0) {
          if (!sink) fail("memory_unavailable");
          const existingCursorStr = await baseCheckpoint.load();
          const existingCursor = existingCursorStr === null
            ? null
            : decodeCursor(existingCursorStr, owner, origin, connection);
          for (const sqlRoom of owedPurges) {
            await fence();
            if (signal?.aborted) fail("aborted");
            const existingRoom = existingCursor?.rooms[sqlRoom.roomId] ?? null;
            const projectedAgent = projection.rooms.get(sqlRoom.roomId)?.agentPrincipal ?? null;
            let roomKind: RoomKind = existingRoom?.kind ?? (projectedAgent ? "agent" : "person");
            let agentPrincipal: string | null = roomKind === "agent"
              ? (existingRoom?.agentPrincipal ?? projectedAgent)
              : null;
            if (roomKind === "agent" && !agentPrincipal) {
              roomKind = "person";
              agentPrincipal = null;
            }
            const policyEpoch = Math.max(existingRoom?.epoch ?? 1, sqlRoom.sinkEpoch ?? 1, 1);
            const decision = suppressionDecision({
              roomId: sqlRoom.roomId,
              kind: roomKind,
              cause: "opted_out",
              policyEpoch,
              occurredAt: Math.max(existingRoom?.lastEventAt ?? 0, now()),
              agentPrincipal,
            });
            const withdrawal = matrixWithdrawal(owner.principal, decision);
            const receipt = await brain.handle(ownerContext, "withdraw", withdrawal);
            if (!isRecord(receipt) || receipt.withdrawalId !== withdrawal.withdrawalId
              || violations("withdrawal.receipt", receipt).length > 0) {
              fail("invalid_receipt");
            }

            const sinkResult = await sink.writeBatch({
              accountId: owner.principal,
              principalId: owner.principal,
              owner: owner.principal,
              expectedRevision: admittedRevision,
              items: [{ withdrawal }],
            }, { signal });
            // A local receipt cannot prove a G1 purge. Never mix proof and epoch
            // from different rooms when the sink also reconciles other withdrawals.
            const proof = sinkResult?.roomPurges === undefined
              ? sinkResult
              : sinkResult.roomPurges[sqlRoom.roomId];
            if (!proof || proof.purgeVerified !== true || !integer(proof.sinkEpoch)
              || ("roomId" in proof && proof.roomId !== sqlRoom.roomId)) fail("memory_unavailable");
            const ackEpoch = proof.sinkEpoch;
            deliveredToSink = true;

            try {
              const ack = await deps.rpc("chat_memory_purge_ack", {
                p_owner: owner.principal,
                p_room_id: sqlRoom.roomId,
                p_generation: sqlRoom.purgeDue,
                p_sink_epoch: ackEpoch,
              });
              if (!isRecord(ack) || ack.outcome !== "ok") fail("memory_unavailable");
            } catch (error) {
              if (error instanceof MatrixCollectorError) throw error;
              fail("memory_unavailable");
            }
            sqlRoom.purged = sqlRoom.purgeDue;
            sqlRoom.purgeOwed = false;
            sqlRoom.sinkEpoch = Math.max(sqlRoom.sinkEpoch ?? 0, ackEpoch);
          }
        }

        const pendingSinkItems: MatrixAccountBrainBatch["items"] = [];
        const flushSink = async (forceReconcile = false) => {
          if (!sink) return;
          if (pendingSinkItems.length === 0 && !forceReconcile) return;
          const items = pendingSinkItems.splice(0, pendingSinkItems.length);
          await sink.writeBatch({
            accountId: owner.principal,
            principalId: owner.principal,
            owner: owner.principal,
            expectedRevision: admittedRevision,
            items,
          }, { signal });
          deliveredToSink = true;
        };
        const checkpoint = sink
          ? {
            load: () => baseCheckpoint.load(),
            commit: async (change: { expectedCursor: string | null; nextCursor: string }) => {
              await flushSink(!deliveredToSink);
              await baseCheckpoint.commit(change);
            },
          }
          : baseCheckpoint;
        const handleRecord = sink
          ? async (ctx: any, method: string, payload: Record<string, unknown>) => {
            if (ctx?.principal !== owner.principal) fail("memory_denied");
            const receipt = await brain.handle(ctx, method, payload);
            if (method === "ingest") {
              pendingSinkItems.push({ envelope: payload });
            } else if (method === "withdraw") {
              pendingSinkItems.push({ withdrawal: payload });
            }
            return receipt;
          }
          : brain.handle.bind(brain);
        const notifyFence = async (since: number) => {
          const ack = await brain.fenceNotice({ v: 1, since });
          if (!isRecord(ack) || ack.active !== true || !integer(ack.since) || Number(ack.since) > since) fail("invalid_receipt");
        };
        const optedOutIds = new Set<string>();
        const isOptedOut = async (roomId: string): Promise<boolean> => {
          const sqlRoom = sqlRooms.get(roomId);
          if (sqlRoom && (sqlRoom.state === "excluded" || sqlRoom.state === "resuming")) return true;
          if (await matchesOptOut(deps.optedOutRooms, roomId, owner)) return true;
          if (await matchesOptOut(options.optedOutRooms, roomId, owner)) return true;
          return false;
        };
        const transport = transportFor(owner, connection, ownerUserId, projection.rooms, readerContext, notifyFence, isOptedOut, optedOutIds, sqlRooms);
        const result = await collectMatrixEvents({
          transport,
          eligibility: (record: CollectorRecord) => eligibility(record, now, ownerUserId, agentUsers, noteUnresolved, optedOutIds),
          checkpoint,
          handle: handleRecord,
          readerContext,
          ownerContext,
          pageSize,
          maxPages,
          signal,
        });
        await flushSink(!deliveredToSink);
        return {
          ...result,
          poisoned: transport.poisoned(),
          unresolvedAttribution: [...unresolved.values()].map((entry) => ({
            roomId: entry.roomId, count: entry.count, senders: [...entry.senders].sort(),
          })).sort((left, right) => left.roomId < right.roomId ? -1 : left.roomId > right.roomId ? 1 : 0),
          fence: transport.fence(),
        };
      }, { ...(options.signal ? { signal: options.signal } : {}) });
    } catch (error) {
      if (error instanceof MatrixCollectorError || error instanceof ChatViewError) throw error;
      const code = (error as { code?: unknown } | null)?.code;
      if (typeof code === "string") {
        if (code === "checkpoint_conflict") fail("checkpoint_conflict");
        if (code === "aborted") fail("aborted");
        if (code.startsWith("ingest_refused:")) fail("ingest_refused");
        if (code === "invalid_ingestion_receipt" || code === "invalid_withdrawal_receipt") fail("invalid_receipt");
        if (["invalid_matrix_page", "invalid_matrix_cursor", "invalid_matrix_event", "invalid_eligibility",
          "invalid_envelope", "invalid_withdrawal", "since_ms_is_not_event_cursor", "invalid_checkpoint"].includes(code)) {
          fail("invalid_source_event");
        }
        if (["forbidden", "unauthorized", "invalid_request"].includes(code)) fail("memory_denied");
      }
      fail("memory_unavailable");
    }
  }

  async function inspect(runtime: MatrixCollectorRuntime, owner: ChatViewOwner,
    options: MatrixCollectOptions = {}): Promise<MatrixCollectorCheckpointInfo> {
    validateOwner(owner);
    const control = await runtime.control.read(owner.principal);
    if (!control || control.state !== "on" || !positive(control.revision)) fail("memory_off");
    const expectedConnection = connectionKey(owner, origin);
    return runtime.pool.use(owner.principal, async (brain) => {
      const row = await brain.readCollectionCheckpoint(MATRIX_COLLECTOR_LIMITS.checkpointSource);
      if (row === null || row === undefined) {
        return { present: false, valid: true, revision: null, ownerMatches: false, connection: null, stale: false,
          rooms: 0, poisoned: 0, pendingWithdrawals: 0, fence: { active: false, since: null } };
      }
      if (!isRecord(row) || typeof row.cursor !== "string" || !positive(row.revision)) fail("invalid_checkpoint");
      let parsed: unknown;
      try { parsed = JSON.parse(row.cursor); } catch { parsed = null; }
      if (!isRecord(parsed) || parsed.v !== COLLECTOR_VERSION || typeof parsed.owner !== "string"
        || typeof parsed.origin !== "string" || typeof parsed.connection !== "string") {
        return { present: true, valid: false, revision: Number(row.revision), ownerMatches: false, connection: null,
          stale: false, rooms: 0, poisoned: 0, pendingWithdrawals: 0, fence: { active: false, since: null } };
      }
      const rooms = isRecord(parsed.rooms) ? parsed.rooms : {};
      let poisoned = 0;
      for (const room of Object.values(rooms)) if (isRecord(room) && isRecord(room.poison)) poisoned += 1;
      return {
        present: true,
        valid: true,
        revision: Number(row.revision),
        ownerMatches: parsed.owner === owner.principal,
        connection: parsed.connection,
        stale: parsed.connection !== expectedConnection || parsed.origin !== origin,
        rooms: Object.keys(rooms).length,
        poisoned,
        pendingWithdrawals: Array.isArray(parsed.withdrawals) ? parsed.withdrawals.length : 0,
        fence: parsed.fence === true && integer(parsed.fenceSince)
          ? { active: true, since: Number(parsed.fenceSince) } : { active: false, since: null },
      };
    }, { ...(options.signal ? { signal: options.signal } : {}) });
  }

  async function rotateConnection(runtime: MatrixCollectorRuntime, owner: ChatViewOwner,
    options: MatrixConnectionRotationOptions): Promise<MatrixConnectionRotation> {
    validateOwner(owner);
    if (!positive(options?.expectedRevision)) fail("invalid_request");
    const control = await runtime.control.read(owner.principal);
    if (!control || control.state !== "on" || !positive(control.revision)) fail("memory_off");
    const admittedRevision = control.revision;
    const connection = connectionKey(owner, origin);
    const fence = async () => {
      const current = await runtime.control.read(owner.principal);
      if (!current || current.state !== "on" || current.revision !== admittedRevision) fail("memory_off");
    };
    return runtime.pool.use(owner.principal, async (brain, signal) => {
      const row = await brain.readCollectionCheckpoint(MATRIX_COLLECTOR_LIMITS.checkpointSource);
      if (row === null || row === undefined) {
        return { rotated: false, reason: "absent", previousConnection: null, connection,
          revision: null, withdrawn: 0 };
      }
      if (!isRecord(row) || typeof row.cursor !== "string" || !positive(row.revision)) fail("invalid_checkpoint");
      if (row.revision !== options.expectedRevision) fail("checkpoint_conflict");
      let parsed: unknown;
      try { parsed = JSON.parse(row.cursor); } catch { fail("invalid_checkpoint"); }
      if (!isRecord(parsed) || typeof parsed.owner !== "string" || typeof parsed.origin !== "string"
        || typeof parsed.connection !== "string") fail("invalid_checkpoint");
      const old = decodeCursor(row.cursor, { ...owner, principal: parsed.owner }, parsed.origin, parsed.connection);
      if (old.owner !== owner.principal) fail("stale_checkpoint");
      if (old.origin === origin && old.connection === connection) {
        return { rotated: false, reason: "unchanged", previousConnection: old.connection, connection,
          revision: row.revision, withdrawn: 0 };
      }
      const ownerContext: OwnerContext = { principal: owner.principal, kind: "owner", audience: { class: "private_owner" } };
      let withdrawn = 0;
      const apply = async (decision: Record<string, unknown>) => {
        const withdrawal = matrixWithdrawal(owner.principal, decision);
        const receipt = await brain.handle(ownerContext, "withdraw", withdrawal);
        if (!isRecord(receipt) || receipt.withdrawalId !== withdrawal.withdrawalId
          || violations("withdrawal.receipt", receipt).length > 0) fail("invalid_receipt");
        withdrawn += 1;
      };
      const pendingSources = new Set(old.withdrawals.map((pending) => sourceKeyOf(
        { id: pending.roomId, kind: pending.kind, agentPrincipal: pending.agentPrincipal })));
      for (const pending of old.withdrawals) {
        await apply(suppressionDecision(pending) as Record<string, unknown>);
      }
      for (const room of Object.values(old.rooms)) {
        if (room.state !== "included" || !room.ingested) continue;
        if (room.kind === "agent" && !room.agentPrincipal) continue;
        if (pendingSources.has(sourceKeyOf(room))) continue;
        await apply({
          action: "suppress", roomId: room.id, roomKind: room.kind, cause: "revoked",
          policyEpoch: room.epoch, occurredAt: room.lastEventAt,
          ...(room.kind === "agent" ? { agentPrincipal: room.agentPrincipal } : {}),
        });
      }
      const rooms: Record<string, CollectorRoom> = {};
      const queue: string[] = [];
      for (const [id, room] of Object.entries(old.rooms)) {
        const next: CollectorRoom = { ...room, poison: null, forward: null };
        if (room.ingested && room.state === "included") {
          next.state = "left"; next.backfill = null;
        } else if (room.ingested) {
          next.backfill = null;
        } else if (room.state === "included" && !room.unbound) {
          next.backfill = "pending"; queue.push(id);
        } else {
          next.backfill = null;
        }
        rooms[id] = next;
      }
      if (queue.length > MATRIX_COLLECTOR_LIMITS.maxRooms) fail("checkpoint_too_large");
      const nextCursor = encodeCursor({ ...old, owner: owner.principal, origin, connection,
        discovery: null, rooms, queue, withdrawals: [], probe: 0, idle: 0 });
      await fence();
      if (signal.aborted) fail("aborted");
      const result = await brain.compareAndSetCollectionCheckpoint({
        source: MATRIX_COLLECTOR_LIMITS.checkpointSource,
        expectedCursor: row.cursor,
        expectedRevision: row.revision,
        nextCursor,
      });
      if (!result) fail("checkpoint_conflict");
      return { rotated: true, reason: "rotated", previousConnection: old.connection, connection,
        revision: Number(result.revision), withdrawn };
    }, { ...(options.signal ? { signal: options.signal } : {}) });
  }

  async function rearmPoisonedRoom(runtime: MatrixCollectorRuntime, owner: ChatViewOwner, roomId: string,
    options: MatrixCollectOptions = {}): Promise<MatrixRoomRearm> {
    validateOwner(owner);
    if (!roomIdValid(roomId)) fail("invalid_request");
    const control = await runtime.control.read(owner.principal);
    if (!control || control.state !== "on" || !positive(control.revision)) fail("memory_off");
    const admittedRevision = control.revision;
    const connection = connectionKey(owner, origin);
    return runtime.pool.use(owner.principal, async (brain, signal) => {
      const row = await brain.readCollectionCheckpoint(MATRIX_COLLECTOR_LIMITS.checkpointSource);
      if (row === null || row === undefined) {
        return { rearmed: false, roomId, reason: "absent", prior: null };
      }
      if (!isRecord(row) || typeof row.cursor !== "string" || !positive(row.revision)) fail("invalid_checkpoint");
      const state = decodeCursor(row.cursor, owner, origin, connection);
      const room = state.rooms[roomId];
      if (!room) return { rearmed: false, roomId, reason: "not_included", prior: null };
      if (room.poison === null) return { rearmed: false, roomId, reason: "not_poisoned", prior: null };
      if (room.state !== "included") return { rearmed: false, roomId, reason: "not_included", prior: null };
      const prior = room.poison;
      room.poison = null;
      const current = await runtime.control.read(owner.principal);
      if (!current || current.state !== "on" || current.revision !== admittedRevision) fail("memory_off");
      if (signal.aborted) fail("aborted");
      const result = await brain.compareAndSetCollectionCheckpoint({
        source: MATRIX_COLLECTOR_LIMITS.checkpointSource,
        expectedCursor: row.cursor,
        expectedRevision: row.revision,
        nextCursor: encodeCursor(state),
      });
      if (!result) fail("checkpoint_conflict");
      return { rearmed: true, roomId, reason: "rearmed",
        prior: { roomId, surface: prior.surface, status: prior.status, reason: prior.reason,
          at: prior.at, attempts: prior.attempts } };
    }, { ...(options.signal ? { signal: options.signal } : {}) });
  }

  return { collect, inspect, rotateConnection, rearmPoisonedRoom };
}
