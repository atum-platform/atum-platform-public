import { createHash } from "node:crypto";
import {
  AGENT_CHATS_LIMITS as LIMITS,
  AgentChatsListResponseSchema,
  AgentChatsReadResponseSchema,
  AgentChatsRequestSchema,
  AgentChatsSearchResponseSchema,
} from "@atum/protocol";
import type {
  AgentChatsCompanySpace, AgentChatsHit, AgentChatsListResponse, AgentChatsMessage, AgentChatsReadResponse, AgentChatsRequest,
  AgentChatsRoom, AgentChatsSearchResponse,
} from "@atum/protocol";
import type { ChatViewMemoryPolicy, ChatViewRoomMemoryPolicy } from "./chat-memory-shared.ts";

// atum.agent-chats/1.1 (spec/agent-chats/v1.1): the read-only live chat view an owner's agent reads.
//
// A pure shaper. It is handed one injected function that makes a Matrix client-API call AS THE OWNER
// (an owner-actor MAS personal session on the cloud path, the owner's own token on a Mac) and turns
// Synapse's JSON into the bounded, quoted, content-minimal answer. It holds no credential, stores
// nothing and has no send path: every call it makes passes `isReadOnlyMatrixRequest`, a fixed allow-list
// (GET /sync with set_presence=offline, GET rooms/{id}/messages|state|joined_members, POST /search), so
// it never sends a receipt, read marker, typing, account-data write or key traffic. A failure is a closed
// ChatViewError, never an empty success.
//
// There is no exclusion list in v1: every room the owner has joined is read the same way (person, group,
// agent, bot). The one opt-out is end-to-end encryption: an encrypted room returns metadata only,
// `text: null`. The owner may read nothing the owner's own agents may not.
//
// Every operation re-checks that the owner is CURRENTLY joined (the room must be in the owner's /sync
// `rooms.join`; the token's own 403 on a page maps to the same `not_found`), so a guessed room id or a
// pagination cursor from another room reaches nothing. A cursor is bound to its room or list.
export type ChatViewErrorCode = "invalid" | "not_found" | "rate_limited" | "unavailable";
const STATUS: Record<ChatViewErrorCode, number> = { invalid: 400, not_found: 404, rate_limited: 429, unavailable: 503 };

export class ChatViewError extends Error {
  readonly code: ChatViewErrorCode;
  readonly status: number;
  /** A closed, content-free reason for the structure-only log line. */
  readonly reason: string;
  constructor(code: ChatViewErrorCode, reason: string) {
    super(`${code}:${reason}`);
    this.code = code;
    this.status = STATUS[code];
    this.reason = reason;
  }
}

export interface MatrixHttpRequest {
  query?: Record<string, string>;
  body?: unknown;
  signal?: AbortSignal;
  /** The server-side collector's discovery cursor. The UI shaper never sets this. */
  sinceSync?: boolean;
}
export interface MatrixHttpResponse { status: number; json: unknown }
/** One call to the owner's homeserver. Rejects (any error) when the transport fails. */
export type MatrixHttp = (method: "GET" | "POST", path: string, options?: MatrixHttpRequest) => Promise<MatrixHttpResponse>;

export interface ChatViewContext {
  http: MatrixHttp;
  /** The owner's Matrix user id (`@name:server`), used only to mark `mine` and to hide the owner from `members`. */
  ownerUserId: string;
  now?: () => number;
  /** Structure-only counters for the caller's log line. Never content. */
  note?: (field: string, value: number) => void;
  /** Server-owned room labels. The resolver must return only current company memberships. */
  companySpaces?: (roomIds: readonly string[]) => Promise<Record<string, AgentChatsCompanySpace>>;
  /** REQ-AGENT-INCOGNITO-01 §6.4: Owner's per-room memory exclusion policy & generation snapshot. */
  memoryPolicy?: ChatViewMemoryPolicy;
}

const CONTROLS_ROOM_TYPE = "io.atum.awareness.controls.v1";
const ASSISTANT_ROOM_TYPE = "io.atum.assistant";
const APP_GROUP_ROOM_TYPE = "io.atum.app_group.v1";
const MESSAGE_TYPES = ["m.room.message", "m.room.encrypted", "m.sticker"];
export const CHAT_VIEW_MESSAGE_TYPES: readonly string[] = Object.freeze([...MESSAGE_TYPES]);
const STATE_TYPES = ["m.room.create", "m.room.name", "m.room.encryption", "m.room.tombstone", "m.room.member",
  "m.room.history_visibility"];
export const CHAT_VIEW_STATE_TYPES: readonly string[] = Object.freeze([...STATE_TYPES]);
const HISTORY_VISIBILITY = new Set(["invited", "joined", "shared", "world_readable"]);
const MAX_SEARCH_ROOMS = 200;

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);
const asString = (value: unknown): string | undefined => (typeof value === "string" ? value : undefined);
const asArray = (value: unknown): unknown[] => (Array.isArray(value) ? value : []);
const asCount = (value: unknown): number =>
  typeof value === "number" && Number.isSafeInteger(value) && value > 0 ? Math.min(value, 1_000_000) : 0;
/** A Synapse count, or null when Synapse did not say: never a 0 that would read as "none". */
const asKnownCount = (value: unknown): number | null =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? Math.min(value, 1_000_000) : null;
const asTimestamp = (value: unknown): number | null =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : null;

// ── text hygiene ───────────────────────────────────────────────────────────────────────────────

// C0/C1 controls (except tab and newline), line/paragraph separators, bidi embedding and isolate
// controls, and the byte-order mark: nothing the agent should read as layout, direction or markup.
// eslint-disable-next-line no-control-regex
const UNSAFE = /[\u0000-\u0008\u000B-\u001F\u007F-\u009F\u2028\u2029\u202A-\u202E\u2066-\u2069\uFEFF]/gu;

export function clean(text: string): string {
  return text.normalize("NFC").replace(UNSAFE, "").trim();
}

/** At most `max` code points; a cut ends in an ellipsis that counts inside the cap. */
export function clip(text: string, max: number): string {
  const points = Array.from(text);
  return points.length <= max ? text : `${points.slice(0, Math.max(0, max - 1)).join("").trimEnd()}…`;
}

const localpart = (userId: string) => userId.replace(/^@/u, "").split(":")[0] ?? userId;
const utf8Bytes = (value: unknown) => new TextEncoder().encode(JSON.stringify(value)).byteLength;

function displayName(raw: unknown, userId: string): string {
  const name = clip(clean(asString(raw) ?? ""), LIMITS.nameMaxChars);
  return name || clip(clean(localpart(userId)), LIMITS.nameMaxChars) || "?";
}

// ── Matrix call plumbing ───────────────────────────────────────────────────────────────────────

const ROOM_SEGMENT = "![A-Za-z0-9%._~!*'()-]+";
const READ_ENDPOINTS: Array<{ method: "GET" | "POST"; path: RegExp; query: string[]; require?: Record<string, string>;
  allowSince?: boolean }> = [
  { method: "GET", path: /^\/_matrix\/client\/v3\/sync$/u, query: ["filter", "timeout", "set_presence"],
    require: { set_presence: "offline" }, allowSince: true },
  { method: "GET", path: new RegExp(`^/_matrix/client/v3/rooms/${ROOM_SEGMENT}/messages$`, "u"), query: ["dir", "limit", "filter", "from"] },
  { method: "GET", path: new RegExp(`^/_matrix/client/v3/rooms/${ROOM_SEGMENT}/state$`, "u"), query: [] },
  { method: "GET", path: new RegExp(`^/_matrix/client/v3/rooms/${ROOM_SEGMENT}/joined_members$`, "u"), query: [] },
  { method: "GET", path: new RegExp(`^/_matrix/client/v3/rooms/${ROOM_SEGMENT}/event/(?:\\$|%24)[A-Za-z0-9%._~!*'()-]+$`, "u"), query: [] },
  { method: "GET", path: new RegExp(`^/_matrix/client/v3/rooms/${ROOM_SEGMENT}/context/(?:\\$|%24)[A-Za-z0-9%._~!*'()-]+$`, "u"),
    query: ["limit"], require: { limit: "0" } },
  { method: "POST", path: /^\/_matrix\/client\/v3\/search$/u, query: [] },
];

/**
 * The whole set of requests this view may ever make to Synapse. Anything else (a send, join, receipt,
 * read marker, typing, account-data write, key upload/query/claim, a presence update, the admin API,
 * media) is refused before a token is spent. Enforced by the shaper's own `call` and again by the session.
 */
export function isReadOnlyMatrixRequest(method: string, path: string, query: Record<string, string> = {},
  options: { sinceSync?: boolean } = {}): boolean {
  if (path.includes("..")) return false;
  const endpoint = READ_ENDPOINTS.find((candidate) => candidate.method === method && candidate.path.test(path));
  if (!endpoint) return false;
  if (Object.keys(query).some((key) => !endpoint.query.includes(key)
    && !(options.sinceSync === true && key === "since" && endpoint.allowSince === true))) return false;
  return Object.entries(endpoint.require ?? {}).every(([key, value]) => query[key] === value);
}

async function call(ctx: ChatViewContext, method: "GET" | "POST", path: string, options?: MatrixHttpRequest): Promise<MatrixHttpResponse> {
  if (!isReadOnlyMatrixRequest(method, path, options?.query)) throw new ChatViewError("unavailable", "path_refused");
  let response: MatrixHttpResponse;
  try { response = await ctx.http(method, path, options); }
  catch (error) {
    // The injected caller's own closed refusals (a session it could not mint) keep their reason.
    if (error instanceof ChatViewError) throw error;
    throw new ChatViewError("unavailable", "homeserver_unreachable");
  }
  ctx.note?.("homeserverCalls", 1);
  return response;
}

function failFor(status: number, what: string): never {
  if (status === 429) throw new ChatViewError("rate_limited", `${what}_limited`);
  throw new ChatViewError("unavailable", `${what}_${status >= 500 ? "5xx" : status}`);
}

// ── sync: rooms, labels, unread, last message ──────────────────────────────────────────────────

interface RoomInfo {
  id: string;
  label: string;
  kind: "agent" | "person" | "group" | "app";
  members: string[];
  memberCount: number;
  notifications: number | null;
  highlights: number | null;
  lastAt: number | null;
  lastEvent: Record<string, unknown> | null;
  encrypted: boolean;
  tombstoned: boolean;
  control: boolean;
}

interface SyncView {
  rooms: Map<string, RoomInfo>;
  names: Map<string, string>;
  nextBatch: string | null;
}

const SYNC_FILTER = (rooms?: string[]) => JSON.stringify({
  presence: { types: [] },
  account_data: { types: [] },
  room: {
    ...(rooms ? { rooms } : {}),
    ephemeral: { types: [] },
    account_data: { types: [] },
    state: { types: STATE_TYPES, lazy_load_members: true },
    timeline: { limit: 1, types: MESSAGE_TYPES, lazy_load_members: true },
  },
});

async function sync(ctx: ChatViewContext, rooms?: string[]): Promise<SyncView> {
  // `set_presence=offline`: reading must not mark the owner online (or change presence at all).
  const response = await call(ctx, "GET", "/_matrix/client/v3/sync", {
    query: { filter: SYNC_FILTER(rooms), timeout: "0", set_presence: "offline" },
  });
  if (response.status !== 200) failFor(response.status, "sync");
  const body = response.json;
  if (!isRecord(body)) throw new ChatViewError("unavailable", "sync_shape");

  const view: SyncView = { rooms: new Map(), names: new Map(), nextBatch: asString(body.next_batch) ?? null };
  const joined = isRecord(body.rooms) && isRecord(body.rooms.join) ? body.rooms.join : {};
  for (const [id, raw] of Object.entries(joined)) {
    if (!isRecord(raw)) continue;
    view.rooms.set(id, roomInfo(ctx, id, raw, view.names));
  }
  return view;
}

export interface ChatViewRoomPolicy {
  id: string;
  kind: RoomInfo["kind"];
  encrypted: boolean;
  tombstoned: boolean;
  control: boolean;
  historyVisibility: "invited" | "joined" | "shared" | "world_readable" | null;
}

/**
 * The one room classification both the UI shaper and the server-side collector read:
 * assistant/app outro types, the upgraded-away tombstone, the owner's controls room,
 * room encryption, and the room's history visibility. It is a pure function of the
 * owner's sync state; neither caller may invent a parallel exclusion list.
 */
export function chatViewRoomPolicy(id: string, raw: Record<string, unknown>): ChatViewRoomPolicy {
  const state = asArray(isRecord(raw.state) ? raw.state.events : []).filter(isRecord);
  const summary = isRecord(raw.summary) ? raw.summary : {};
  const stateOf = (type: string) => state.find((event) => event.type === type && (event.state_key ?? "") === "");
  const create = stateOf("m.room.create");
  const roomType = isRecord(create?.content) ? asString(create.content.type) : undefined;
  const joinedMembers = state.filter((event) => event.type === "m.room.member" && isRecord(event.content)
    && event.content.membership === "join");
  const memberCount = asCount(summary["m.joined_member_count"]) || joinedMembers.length;
  const history = stateOf("m.room.history_visibility");
  const visibility = isRecord(history?.content) ? asString(history.content.history_visibility) : undefined;
  return {
    id,
    kind: roomType === ASSISTANT_ROOM_TYPE ? "agent" : roomType === APP_GROUP_ROOM_TYPE ? "app" : memberCount > 2 ? "group" : "person",
    encrypted: stateOf("m.room.encryption") !== undefined,
    tombstoned: stateOf("m.room.tombstone") !== undefined,
    control: roomType === CONTROLS_ROOM_TYPE,
    historyVisibility: visibility && HISTORY_VISIBILITY.has(visibility)
      ? visibility as ChatViewRoomPolicy["historyVisibility"] : null,
  };
}

/** Every joined room is readable except an upgraded-away predecessor and the owner's own command room. */
export const isEligibleChatViewRoom = (room: Pick<ChatViewRoomPolicy, "control" | "tombstoned">): boolean =>
  !room.control && !room.tombstoned;

function roomInfo(ctx: ChatViewContext, id: string, raw: Record<string, unknown>, names: Map<string, string>): RoomInfo {
  const state = asArray(isRecord(raw.state) ? raw.state.events : []).filter(isRecord);
  const timeline = asArray(isRecord(raw.timeline) ? raw.timeline.events : []).filter(isRecord);
  const summary = isRecord(raw.summary) ? raw.summary : {};
  const stateOf = (type: string) => state.find((event) => event.type === type && (event.state_key ?? "") === "");
  const policy = chatViewRoomPolicy(id, raw);

  const nameState = stateOf("m.room.name");
  const explicitName = isRecord(nameState?.content) ? clean(asString(nameState.content.name) ?? "") : "";

  const joinedMembers: Array<{ userId: string; name: string }> = [];
  for (const event of state) {
    if (event.type !== "m.room.member" || typeof event.state_key !== "string" || !isRecord(event.content)) continue;
    const name = displayName(event.content.displayname, event.state_key);
    names.set(event.state_key, name);
    if (event.content.membership === "join") joinedMembers.push({ userId: event.state_key, name });
  }
  const heroes = asArray(summary["m.heroes"]).filter((hero): hero is string => typeof hero === "string");
  const others = (heroes.length > 0 ? heroes.map((userId) => ({ userId, name: names.get(userId) ?? displayName(undefined, userId) }))
    : joinedMembers).filter((member) => member.userId !== ctx.ownerUserId);
  const memberCount = asCount(summary["m.joined_member_count"]) || joinedMembers.length;

  const unread = isRecord(raw.unread_notifications) ? raw.unread_notifications : {};
  const lastEvent = timeline.length > 0 ? timeline[timeline.length - 1] ?? null : null;

  return {
    id,
    label: clip(explicitName || others.slice(0, LIMITS.membersMax).map((member) => member.name).join(", "), LIMITS.labelMaxChars),
    kind: policy.kind,
    members: others.slice(0, LIMITS.membersMax).map((member) => member.name),
    memberCount,
    notifications: asKnownCount(unread.notification_count),
    highlights: asKnownCount(unread.highlight_count),
    lastAt: lastEvent ? asTimestamp(lastEvent.origin_server_ts) : null,
    lastEvent,
    encrypted: policy.encrypted,
    tombstoned: policy.tombstoned,
    control: policy.control,
  };
}

const eligible = (room: RoomInfo) => isEligibleChatViewRoom(room);

// ── cursors ────────────────────────────────────────────────────────────────────────────────────
// Opaque to the agent, and bound: a `read` cursor only continues the room it came from; a `list` cursor
// is a keyset position (last activity, room id) in the owner's most-recent-first order.
// When a room carries a chat-memory policy generation (>= 1), the cursor prefix binds that exact
// generation (`r2.<hash>.`) so any cursor minted before a toggle or at an older generation is rejected.

const readCursorPrefix = (roomId: string, policyGeneration = 0) =>
  policyGeneration > 0
    ? `r2.${createHash("sha256").update(`${roomId}\u0000${policyGeneration}`).digest("hex").slice(0, 16)}.`
    : `r1.${createHash("sha256").update(roomId).digest("hex").slice(0, 16)}.`;
const encodeReadCursor = (roomId: string, token: string, policyGeneration = 0) =>
  `${readCursorPrefix(roomId, policyGeneration)}${token}`;
function decodeReadCursor(roomId: string, cursor: string, policyGeneration = 0): string {
  const prefix = readCursorPrefix(roomId, policyGeneration);
  if (!cursor.startsWith(prefix) || cursor.length === prefix.length) throw new ChatViewError("invalid", "cursor_rejected");
  return cursor.slice(prefix.length);
}

/**
 * Exact Synapse stream-position parser matching `matrix-reader.mjs:40-44`
 * (`s<stream>[_...]` and `t<topo>-<stream>[_...]`).
 */
export function parseMatrixStreamPosition(token: unknown): number | undefined {
  if (typeof token !== "string") return undefined;
  const match = /^(?:s|t\d+-)(\d+)(?:_\d+)*$/u.exec(token);
  const value = match ? Number(match[1]) : NaN;
  return Number.isSafeInteger(value) && value >= 0 && value <= 9007199254740991 ? value : undefined;
}

export function matrixContextPosition(body: unknown, roomId: string, eventId: string): number | undefined {
  if (!isRecord(body) || !isRecord(body.event)
    || body.event.event_id !== eventId || body.event.room_id !== roomId) return undefined;
  return parseMatrixStreamPosition(body.start);
}

function roomMemoryPolicy(ctx: ChatViewContext, roomId: string): ChatViewRoomMemoryPolicy | null {
  return ctx.memoryPolicy?.rooms.get(roomId) ?? null;
}

function isRoomMemoryExcluded(policy: ChatViewRoomMemoryPolicy | null): boolean {
  return policy !== null && (policy.state === "excluded" || policy.state === "resuming");
}

function roomResumeBoundary(policy: ChatViewRoomMemoryPolicy | null): number | null {
  return policy !== null && policy.state === "included" && policy.resumePosition !== null
    ? policy.resumePosition
    : null;
}

type PosCache = Map<string, Promise<number | null>>;
const CONTEXT_CONCURRENCY = 8;

async function mapBoundedSettled<T, R>(
  items: readonly T[],
  limit: number,
  work: (item: T, index: number) => Promise<R>,
): Promise<PromiseSettledResult<R>[]> {
  const results = new Array<PromiseSettledResult<R>>(items.length);
  let next = 0;
  const width = Math.min(Math.max(1, limit), items.length);
  await Promise.all(Array.from({ length: width }, async () => {
    while (next < items.length) {
      const index = next++;
      try {
        results[index] = { status: "fulfilled", value: await work(items[index]!, index) };
      } catch (reason) {
        results[index] = { status: "rejected", reason };
      }
    }
  }));
  return results;
}

function resolveEventStreamPosition(
  ctx: ChatViewContext,
  cache: PosCache,
  roomId: string,
  eventId: string,
): Promise<number | null> {
  const key = `${roomId}\u0000${eventId}`;
  const existing = cache.get(key);
  if (existing) return existing;
  if (!eventId.startsWith("$")) {
    const resolved = Promise.resolve(null);
    cache.set(key, resolved);
    return resolved;
  }
  const pending = (async () => {
    const response = await call(
      ctx,
      "GET",
      `/_matrix/client/v3/rooms/${encodeURIComponent(roomId)}/context/${encodeURIComponent(eventId)}`,
      { query: { limit: "0" } },
    );
    if (response.status === 404 || response.status === 403) return null;
    if (response.status !== 200) failFor(response.status, "context");
    const pos = matrixContextPosition(response.json, roomId, eventId);
    if (pos === undefined) throw new ChatViewError("unavailable", "context_shape");
    return pos;
  })();
  cache.set(key, pending);
  // Share in-flight work without retaining a transient failure for later lookups.
  pending.catch(() => { if (cache.get(key) === pending) cache.delete(key); });
  return pending;
}

async function isEventPastBoundary(
  ctx: ChatViewContext,
  cache: PosCache,
  roomId: string,
  event: Record<string, unknown>,
  boundary: number,
): Promise<boolean> {
  const eventId = asString(event.event_id);
  if (!eventId) return false;
  const pos = await resolveEventStreamPosition(ctx, cache, roomId, eventId);
  if (pos === null || pos <= boundary) return false;
  // §6.4 edit resolution: an edit whose target is at or before the boundary is dropped.
  const edit = editedContent(event);
  if (edit !== null) {
    if (!edit.target) return false;
    const targetPos = await resolveEventStreamPosition(ctx, cache, roomId, edit.target);
    if (targetPos === null || targetPos <= boundary) return false;
  }
  return true;
}

const encodeListCursor = (room: RoomInfo) => `l1.${Buffer.from(JSON.stringify([room.lastAt ?? 0, room.id])).toString("base64url")}`;
function decodeListCursor(cursor: string): { lastAt: number; id: string } {
  try {
    const parsed: unknown = JSON.parse(Buffer.from(cursor.replace(/^l1\./u, ""), "base64url").toString("utf8"));
    if (cursor.startsWith("l1.") && Array.isArray(parsed) && parsed.length === 2 && typeof parsed[0] === "number" && typeof parsed[1] === "string")
      return { lastAt: parsed[0], id: parsed[1] };
  } catch { /* falls through to the closed refusal */ }
  throw new ChatViewError("invalid", "cursor_rejected");
}

// ── event shaping ──────────────────────────────────────────────────────────────────────────────

const MEDIA: Record<string, "image" | "video" | "audio" | "file" | "location"> = {
  "m.image": "image", "m.video": "video", "m.audio": "audio", "m.file": "file", "m.location": "location",
};

interface Shaped {
  eventId: string; at: number; sender: string; kind: AgentChatsMessage["kind"]; text: string | null;
  edited?: true; redacted?: true;
}

/** An edit's replacement content and the event it edits, wherever Synapse put it. Null when the event is not an edit. */
function editedContent(event: Record<string, unknown>): { content: Record<string, unknown>; target: string | undefined } | null {
  const content = isRecord(event.content) ? event.content : {};
  const relates = isRecord(content["m.relates_to"]) ? content["m.relates_to"] : {};
  if (relates.rel_type !== "m.replace") return null;
  return { content: isRecord(content["m.new_content"]) ? content["m.new_content"] : {}, target: asString(relates.event_id) };
}

function bundledEdit(event: Record<string, unknown>): Record<string, unknown> | null {
  const unsigned = isRecord(event.unsigned) ? event.unsigned : {};
  const relations = isRecord(unsigned["m.relations"]) ? unsigned["m.relations"] : {};
  const replace = isRecord(relations["m.replace"]) ? relations["m.replace"] : null;
  const content = replace && isRecord(replace.content) ? replace.content : null;
  return content && isRecord(content["m.new_content"]) ? content["m.new_content"] : null;
}

export function withoutReplyFallback(body: string): string {
  if (!body.startsWith("> ")) return body;
  const lines = body.split("\n");
  let index = 0;
  while (index < lines.length && lines[index]?.startsWith(">")) index++;
  return index < lines.length && lines[index] === "" ? lines.slice(index + 1).join("\n") : body;
}

function shape(event: Record<string, unknown>, options: { encryptedRoom: boolean; edits: "resolve" | "bundle" | "skip"; max: number }): Shaped | null {
  const sender = asString(event.sender), at = asTimestamp(event.origin_server_ts), ownId = asString(event.event_id);
  if (!sender || at === null || !ownId) return null;
  // A whole encrypted room is metadata only, including events from before encryption was switched on.
  if (options.encryptedRoom || event.type === "m.room.encrypted") return { eventId: ownId, at, sender, kind: "encrypted", text: null };
  if ((isRecord(event.unsigned) && event.unsigned.redacted_because !== undefined)
    || !isRecord(event.content) || Object.keys(event.content).length === 0) return { eventId: ownId, at, sender, kind: "other", text: null, redacted: true };

  let content = event.content;
  let eventId = ownId;
  let edited = false;
  const edit = editedContent(event);
  // "resolve": an edit event stands for the message it edited (the last message of a room).
  // "bundle": a window shows the original once, with its bundled replacement; the edit event itself is skipped.
  // "skip": a search hit is the stored original only.
  if (edit !== null) {
    if (options.edits !== "resolve") return null;
    content = edit.content;
    eventId = edit.target ?? ownId;
    edited = true;
  } else if (options.edits === "bundle") {
    const replacement = bundledEdit(event);
    if (replacement) { content = replacement; edited = true; }
  }
  const flag = edited ? { edited: true as const } : {};

  if (event.type === "m.sticker") return { eventId, at, sender, kind: "image", text: "[sticker]", ...flag };
  if (event.type !== "m.room.message") return null;

  const msgtype = asString(content.msgtype) ?? "m.text";
  const body = asString(content.body);
  const media = MEDIA[msgtype];
  if (media !== undefined) {
    // MSC2530: a `filename` that differs from `body` means `body` is the caption.
    const filename = asString(content.filename);
    const caption = body && filename && body !== filename ? clean(body) : "";
    return { eventId, at, sender, kind: media, text: clip(caption ? `[${media}] ${caption}` : `[${media}]`, options.max), ...flag };
  }
  if (body === undefined) return { eventId, at, sender, kind: "other", text: "", ...flag };
  const kind = msgtype === "m.notice" ? "notice" : msgtype === "m.emote" ? "emote" : msgtype === "m.text" ? "text" : "other";
  return { eventId, at, sender, kind, text: clip(clean(withoutReplyFallback(body)), options.max), ...flag };
}

const nameFor = (view: Pick<SyncView, "names">, userId: string) => view.names.get(userId) ?? displayName(undefined, userId);

// ── operations ─────────────────────────────────────────────────────────────────────────────────

function toRoom(ctx: ChatViewContext, view: SyncView, room: RoomInfo,
  space?: AgentChatsCompanySpace): AgentChatsRoom {
  const last = room.lastEvent ? shape(room.lastEvent, { encryptedRoom: room.encrypted, edits: "resolve", max: LIMITS.previewMaxChars }) : null;
  const base = {
    id: room.id, label: room.label, kind: room.kind, members: room.members, memberCount: room.memberCount,
    notifications: room.notifications, highlights: room.highlights, lastAt: last?.at ?? room.lastAt,
    ...(space ? { space } : {}),
  };
  const head = last ? { eventId: last.eventId, from: nameFor(view, last.sender), mine: last.sender === ctx.ownerUserId } : null;
  if (room.encrypted) return { ...base, last: head ? { ...head, text: null } : null, encrypted: true };
  return {
    ...base, encrypted: false,
    last: head && last ? (last.redacted ? { ...head, text: null, redacted: true } : { ...head, text: last.text ?? "" }) : null,
  };
}

// Most recent first; ties by room id in code-unit order so a keyset cursor and the sort agree.
const byRecency = (a: RoomInfo, b: RoomInfo) => (b.lastAt ?? 0) - (a.lastAt ?? 0) || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0);

async function list(ctx: ChatViewContext, request: Extract<AgentChatsRequest, { op: "list" }>): Promise<AgentChatsListResponse> {
  const now = (ctx.now ?? Date.now)();
  const after = request.before === undefined ? null : decodeListCursor(request.before);
  const view = await sync(ctx);
  const limit = request.limit ?? LIMITS.listDefault;
  const cutoff = request.sinceMs === undefined ? null : Math.max(request.sinceMs, now - LIMITS.sinceMaxMs);

  const posCache: PosCache = new Map();
  const visibleRooms: RoomInfo[] = [];
  const boundaryChecks: Array<{ room: RoomInfo; boundary: number }> = [];
  for (const room of view.rooms.values()) {
    if (!eligible(room)) continue;
    const policy = roomMemoryPolicy(ctx, room.id);
    if (isRoomMemoryExcluded(policy)) continue;
    const boundary = roomResumeBoundary(policy);
    if (boundary !== null && room.lastEvent !== null) {
      boundaryChecks.push({ room, boundary });
    }
    visibleRooms.push(room);
  }
  if (boundaryChecks.length > 0) {
    const outcomes = await mapBoundedSettled(
      boundaryChecks,
      CONTEXT_CONCURRENCY,
      ({ room, boundary }) => isEventPastBoundary(ctx, posCache, room.id, room.lastEvent!, boundary),
    );
    for (let index = 0; index < boundaryChecks.length; index += 1) {
      const outcome = outcomes[index]!;
      if (outcome.status === "rejected") throw outcome.reason;
      if (!outcome.value) {
        const room = boundaryChecks[index]!.room;
        room.lastEvent = null;
        room.lastAt = null;
      }
    }
  }

  const rooms = visibleRooms
    .filter((room) => !request.unreadOnly || (room.notifications ?? 0) > 0)
    .filter((room) => cutoff === null || (room.lastAt !== null && room.lastAt >= cutoff))
    .sort(byRecency)
    .filter((room) => after === null || (room.lastAt ?? 0) < after.lastAt || ((room.lastAt ?? 0) === after.lastAt && room.id > after.id));

  const candidates = rooms.slice(0, limit);
  let spaces: Record<string, AgentChatsCompanySpace> = {};
  if (ctx.companySpaces && candidates.length > 0) {
    try {
      spaces = await ctx.companySpaces(candidates.map(room => room.id));
    } catch (error) {
      if (error instanceof ChatViewError) throw error;
      throw new ChatViewError("unavailable", "company_space_unavailable");
    }
  }
  const kept: AgentChatsRoom[] = [];
  let last: RoomInfo | undefined;
  for (const room of candidates) {
    kept.push(toRoom(ctx, view, room, spaces[room.id]));
    if (utf8Bytes({ rooms: kept, truncated: true, next: encodeListCursor(room) }) > LIMITS.responseMaxBytes) {
      kept.pop();
      break;
    }
    last = room;
  }
  const truncated = kept.length < rooms.length;
  ctx.note?.("rooms", kept.length);
  return finish(AgentChatsListResponseSchema, { rooms: kept, truncated, ...(truncated && last ? { next: encodeListCursor(last) } : {}) });
}

async function read(ctx: ChatViewContext, request: Extract<AgentChatsRequest, { op: "read" }>): Promise<AgentChatsReadResponse> {
  const memoryPolicy = roomMemoryPolicy(ctx, request.id);
  if (isRoomMemoryExcluded(memoryPolicy)) throw new ChatViewError("not_found", "room_not_visible");
  const policyGeneration = memoryPolicy?.generation ?? 0;
  const boundary = roomResumeBoundary(memoryPolicy);
  const cursor = request.before === undefined ? undefined : decodeReadCursor(request.id, request.before, policyGeneration);
  const view = await sync(ctx, [request.id]);
  const room = view.rooms.get(request.id);
  // Unknown, not joined (any more), tombstoned and the controls room are all the same answer.
  if (!room || !eligible(room)) throw new ChatViewError("not_found", "room_not_visible");

  const limit = request.limit ?? LIMITS.readDefault;
  const from = cursor ?? view.nextBatch ?? undefined;
  const posCache: PosCache = new Map();
  const page = async (count: number) => {
    const response = await call(ctx, "GET", `/_matrix/client/v3/rooms/${encodeURIComponent(room.id)}/messages`, {
      query: {
        dir: "b", limit: String(count),
        filter: JSON.stringify({ types: MESSAGE_TYPES, lazy_load_members: true }),
        ...(from ? { from } : {}),
      },
    });
    // The token's own verdict: a room the owner left between the sync and this page is the same not_found.
    if (response.status === 404 || response.status === 403) throw new ChatViewError("not_found", "room_not_visible");
    if (response.status === 400 && cursor) throw new ChatViewError("invalid", "cursor_rejected");
    if (response.status !== 200) failFor(response.status, "messages");
    const body = response.json;
    if (!isRecord(body)) throw new ChatViewError("unavailable", "messages_shape");
    for (const event of asArray(body.state).filter(isRecord)) {
      if (event.type === "m.room.member" && typeof event.state_key === "string" && isRecord(event.content))
        view.names.set(event.state_key, displayName(event.content.displayname, event.state_key));
    }
    return { chunk: asArray(body.chunk).filter(isRecord), end: asString(body.end) };
  };

  const filterForBoundary = async (events: Array<Record<string, unknown>>, rawEnd: string | undefined) => {
    if (boundary === null) {
      return {
        entries: events.map((event, index) => ({ event, rawIndex: index })),
        end: events.length > 0 ? rawEnd : undefined,
      };
    }
    const outcomes = await mapBoundedSettled(events, CONTEXT_CONCURRENCY, async (event) => {
      // Read shapes skip standalone edits. Only the event's own position can
      // end pagination, never the older target of a post-cut edit.
      const id = asString(event.event_id);
      return id ? resolveEventStreamPosition(ctx, posCache, room.id, id) : null;
    });
    const entries: Array<{ event: Record<string, unknown>; rawIndex: number }> = [];
    let hitBoundary = false;
    for (let index = 0; index < events.length; index += 1) {
      const outcome = outcomes[index]!;
      if (outcome.status === "rejected") throw outcome.reason;
      const position = outcome.value;
      if (position === null) continue;
      if (position <= boundary) { hitBoundary = true; continue; }
      entries.push({ event: events[index]!, rawIndex: index });
    }
    let nextEnd: string | undefined = hitBoundary || events.length === 0 ? undefined : rawEnd;
    if (nextEnd) {
      const endPos = parseMatrixStreamPosition(nextEnd);
      if (endPos !== undefined && endPos <= boundary) nextEnd = undefined;
    }
    return { entries, end: nextEnd };
  };

  let { chunk, end } = await page(limit);
  let filtered = await filterForBoundary(chunk, end);
  const build = (entries: Array<{ event: Record<string, unknown>; rawIndex: number }>, next: string | undefined) => {
    const messages: AgentChatsMessage[] = [];
    const positions: number[] = [];
    for (const { event, rawIndex } of entries) {
      const shaped = shape(event, { encryptedRoom: room.encrypted, edits: "bundle", max: LIMITS.textMaxChars });
      if (!shaped) continue;
      const head = { eventId: shaped.eventId, at: shaped.at, from: nameFor(view, shaped.sender), mine: shaped.sender === ctx.ownerUserId };
      if (shaped.kind === "encrypted") messages.push({ ...head, kind: "encrypted", text: null });
      else if (shaped.redacted) messages.push({ ...head, kind: "other", text: null, redacted: true });
      else messages.push({ ...head, kind: shaped.kind, text: shaped.text ?? "", ...(shaped.edited ? { edited: true as const } : {}) });
      positions.push(rawIndex);
    }
    messages.reverse(); // chronological, oldest first
    positions.reverse();
    return { value: { id: room.id, label: room.label, messages, ...(next ? { next: encodeReadCursor(room.id, next, policyGeneration) } : {}) }, positions };
  };

  let built = build(filtered.entries, filtered.end);
  if (utf8Bytes(built.value) > LIMITS.responseMaxBytes) {
    // Too big for one answer: keep the newest messages that fit, then ask Synapse for exactly that
    // many events so its `end` token continues precisely where this answer stops. (The second and last page.)
    const newestFirst = [...built.value.messages].reverse();
    const newestPositions = [...built.positions].reverse();
    let fit = newestFirst.length;
    while (fit > 1 && utf8Bytes({ id: room.id, label: room.label, messages: newestFirst.slice(0, fit), next: "t".repeat(96) }) > LIMITS.responseMaxBytes) fit--;
    const lastIndex = newestPositions[fit - 1] ?? 0;
    ({ chunk, end } = await page(lastIndex + 1));
    filtered = await filterForBoundary(chunk, end);
    built = build(filtered.entries, filtered.end);
    if (utf8Bytes(built.value) > LIMITS.responseMaxBytes) throw new ChatViewError("unavailable", "response_over_budget");
  }
  ctx.note?.("messages", built.value.messages.length);
  return finish(AgentChatsReadResponseSchema, built.value);
}

async function search(ctx: ChatViewContext, request: Extract<AgentChatsRequest, { op: "search" }>): Promise<AgentChatsSearchResponse> {
  const query = clean(request.query);
  if (!query) throw new ChatViewError("invalid", "empty_query");
  if (request.id && isRoomMemoryExcluded(roomMemoryPolicy(ctx, request.id))) {
    throw new ChatViewError("not_found", "room_not_visible");
  }
  const view = await sync(ctx, request.id ? [request.id] : undefined);
  const allowed = [...view.rooms.values()]
    .filter(eligible)
    .filter((room) => !isRoomMemoryExcluded(roomMemoryPolicy(ctx, room.id)));
  if (request.id && !allowed.some((room) => room.id === request.id)) throw new ChatViewError("not_found", "room_not_visible");
  // Only plain rooms are searched: an encrypted (or since-encrypted) room has no server-side text to find and
  // is never asked for, so no hit can come from one. One page per query form, never a follow-up page.
  const searchable = allowed.filter((room) => !room.encrypted).sort(byRecency).slice(0, MAX_SEARCH_ROOMS);
  if (searchable.length === 0) return finish(AgentChatsSearchResponseSchema, { hits: [] });

  const limit = request.limit ?? LIMITS.searchDefault;
  const byRoom = new Map(searchable.map((room) => [room.id, room]));
  const found = new Map<string, { event: Record<string, unknown>; room: RoomInfo }>();
  const terms: string[] = [];
  const variants = searchVariants(query);
  const searchableIds = searchable.map((room) => room.id);
  const searchLimit = Math.min(limit * 2, 2 * LIMITS.searchMax);
  const variantOutcomes = await Promise.allSettled(
    variants.map((variant) => call(ctx, "POST", "/_matrix/client/v3/search", {
      body: {
        search_categories: {
          room_events: {
            search_term: variant, keys: ["content.body"], order_by: "recent",
            filter: { rooms: searchableIds, limit: searchLimit },
            event_context: { before_limit: 0, after_limit: 0 },
          },
        },
      },
    })),
  );
  for (const outcome of variantOutcomes) {
    if (outcome.status === "rejected") throw outcome.reason;
    const response = outcome.value;
    if (response.status === 400) throw new ChatViewError("invalid", "query_rejected");
    if (response.status !== 200) failFor(response.status, "search");
    const category = isRecord(response.json) && isRecord(response.json.search_categories) ? response.json.search_categories.room_events : undefined;
    if (!isRecord(category)) throw new ChatViewError("unavailable", "search_shape");
    terms.push(...asArray(category.highlights).filter((term): term is string => typeof term === "string" && term.length > 0));
    for (const result of asArray(category.results)) {
      const event = isRecord(result) && isRecord(result.result) ? result.result : null;
      const room = event ? byRoom.get(asString(event.room_id) ?? "") : undefined;
      const eventId = event ? asString(event.event_id) : undefined;
      if (!event || !room || !eventId) continue; // never a hit from a room this view would not show
      found.set(eventId, { event, room });
    }
  }

  const posCache: PosCache = new Map();
  const hits: AgentChatsHit[] = [];
  const ordered = [...found.values()].sort((a, b) => (asTimestamp(b.event.origin_server_ts) ?? 0) - (asTimestamp(a.event.origin_server_ts) ?? 0));
  for (let cursor = 0; cursor < ordered.length && hits.length < limit; ) {
    const batchSize = Math.min(CONTEXT_CONCURRENCY, Math.max(1, limit - hits.length));
    const batch = ordered.slice(cursor, cursor + batchSize);
    cursor += batch.length;
    const outcomes = await mapBoundedSettled(batch, CONTEXT_CONCURRENCY, async ({ event, room }) => {
      const boundary = roomResumeBoundary(roomMemoryPolicy(ctx, room.id));
      if (boundary === null) return true;
      return isEventPastBoundary(ctx, posCache, room.id, event, boundary);
    });
    for (let index = 0; index < batch.length && hits.length < limit; index += 1) {
      const outcome = outcomes[index]!;
      if (outcome.status === "rejected") throw outcome.reason;
      if (!outcome.value) continue;
      const { event, room } = batch[index]!;
      const shaped = shape(event, { encryptedRoom: false, edits: "skip", max: 4 * LIMITS.textMaxChars });
      if (!shaped || shaped.text === null || shaped.text === "") continue;
      hits.push({
        id: room.id, eventId: shaped.eventId, label: room.label, at: shaped.at, from: nameFor(view, shaped.sender),
        mine: shaped.sender === ctx.ownerUserId, snippet: snippet(shaped.text, terms),
      });
    }
  }
  while (hits.length > 0 && utf8Bytes({ hits }) > LIMITS.responseMaxBytes) hits.pop();
  ctx.note?.("hits", hits.length);
  return finish(AgentChatsSearchResponseSchema, { hits });
}

/**
 * Synapse's PostgreSQL full-text search lowercases ASCII only (its database is C-collated), so a stored
 * `Đồng` is not found by `đồng`, nor `ôn` by `Ôn`. A query with a non-ASCII letter is therefore asked twice:
 * every term's first letter lower-case, then upper-case. Accents are never guessed (`hop` finds no `họp`).
 */
export function searchVariants(query: string): string[] {
  if (!/[^\u0000-\u007F]/u.test(query)) return [query];
  const initial = (convert: (letter: string) => string) => query.split(/(\s+)/u).map((part) => {
    const [first = "", ...rest] = Array.from(part);
    return convert(first) + rest.join("");
  }).join("");
  return [...new Set([initial((letter) => letter.toLocaleLowerCase("vi")), initial((letter) => letter.toLocaleUpperCase("vi"))])];
}

/** A window of the message around the first matching term, at most the snippet cap. */
export function snippet(text: string, terms: string[]): string {
  const max = LIMITS.snippetMaxChars;
  const points = Array.from(text);
  if (points.length <= max) return text;
  const lower = text.toLocaleLowerCase();
  let at = -1;
  for (const term of terms) {
    const index = lower.indexOf(term.toLocaleLowerCase());
    if (index >= 0 && (at < 0 || index < at)) at = index;
  }
  if (at < 0) return clip(text, max);
  const start = Math.max(0, Array.from(text.slice(0, at)).length - Math.floor(max / 3));
  const window = points.slice(start, start + max - (start > 0 ? 1 : 0)).join("");
  return clip(start > 0 ? `…${window}` : window, max);
}

function finish<T>(schema: { safeParse(value: unknown): { success: boolean; data?: T } }, value: unknown): T {
  const parsed = schema.safeParse(value);
  if (!parsed.success) throw new ChatViewError("unavailable", "output_shape");
  return parsed.data as T;
}

export async function chatView(ctx: ChatViewContext, input: unknown): Promise<AgentChatsListResponse | AgentChatsReadResponse | AgentChatsSearchResponse> {
  const parsed = AgentChatsRequestSchema.safeParse(input);
  if (!parsed.success) throw new ChatViewError("invalid", "request_shape");
  const request = parsed.data;
  switch (request.op) {
    case "list": return list(ctx, request);
    case "read": return read(ctx, request);
    case "search": return search(ctx, request);
  }
}
