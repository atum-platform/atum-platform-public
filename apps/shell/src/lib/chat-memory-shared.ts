import {
  CANONICAL_MATRIX_ROOM_ID_RE,
  CHAT_MEMORY_MAX_SAFE_INT,
  ChatMemoryRoomSchema,
  ChatMemoryRoomStateSchema,
  type ChatMemoryIneligibleReason,
  type ChatMemoryRoom,
  type ChatMemoryRoomState,
} from "@atum/protocol";
import {
  CHAT_VIEW_MESSAGE_TYPES,
  CHAT_VIEW_STATE_TYPES,
  chatViewRoomPolicy,
  matrixContextPosition,
  parseMatrixStreamPosition,
  type ChatViewRoomPolicy,
  type MatrixHttp,
} from "./chat-view.ts";

export { parseMatrixStreamPosition };

export interface ChatMemoryCollectorRoom {
  roomId: string;
  state: ChatMemoryRoomState;
  generation: number;
  resumeToken: string | null;
  resumePosition: number | null;
  resumedAtMs: number | null;
  purgeDue: number | null;
  purged: number | null;
  sinkEpoch: number | null;
  purgeOwed: boolean;
}

export interface ChatMemoryListPayload {
  v: 1;
  revision: number;
  rooms: ChatMemoryRoom[];
  collectorRooms: ChatMemoryCollectorRoom[];
}

export interface ChatViewRoomMemoryPolicy {
  state: ChatMemoryRoomState;
  generation: number;
  resumePosition: number | null;
}

export interface ChatViewMemoryPolicy {
  revision: number;
  rooms: ReadonlyMap<string, ChatViewRoomMemoryPolicy>;
}

export type MatrixRoomVerification =
  | { ok: true; policy: ChatViewRoomPolicy }
  | { ok: false; reason: Extract<ChatMemoryIneligibleReason, "not_joined" | "room_tombstoned" | "controls_room"> };

export type EventStreamPositionResult =
  | { status: "ok"; position: number }
  | { status: "not_found" }
  | { status: "unavailable"; httpStatus?: number };

export type RoomStreamBoundaryProbeResult =
  | { ok: true; token: string; position: number }
  | { ok: false; reason: "not_joined" | "unavailable"; httpStatus?: number };

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === "object" && value !== null && !Array.isArray(value);

const isSafeNonNegInt = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 0 && value <= CHAT_MEMORY_MAX_SAFE_INT;

const isSafePosInt = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 1 && value <= CHAT_MEMORY_MAX_SAFE_INT;

/**
 * Parses and strictly validates the JSONB returned by `atum.chat_memory_list(p_owner)`.
 * Returns `null` on any malformed or partial payload (fail closed).
 */
export function parseChatMemoryListPayload(raw: unknown): ChatMemoryListPayload | null {
  if (!isRecord(raw) || raw.v !== 1 || !isSafeNonNegInt(raw.revision)) return null;
  if (!Array.isArray(raw.rooms) || !Array.isArray(raw.collectorRooms)) return null;

  const rooms: ChatMemoryRoom[] = [];
  const byRoomId = new Map<string, ChatMemoryRoom>();
  for (const item of raw.rooms) {
    const parsed = ChatMemoryRoomSchema.safeParse(item);
    if (!parsed.success) return null;
    if (byRoomId.has(parsed.data.roomId)) return null;
    byRoomId.set(parsed.data.roomId, parsed.data);
    rooms.push(parsed.data);
  }

  // 0642 produces both projections from the same rows. A missing policy must
  // never be interpreted as a generation-zero room by a reader or collector.
  if (rooms.length !== raw.collectorRooms.length || (!rooms.length && raw.revision !== 0)) return null;
  const collectorRooms: ChatMemoryCollectorRoom[] = [];
  const seenCollectorIds = new Set<string>();
  for (const item of raw.collectorRooms) {
    if (!isRecord(item)) return null;
    const roomId = typeof item.roomId === "string" ? item.roomId : "";
    if (!CANONICAL_MATRIX_ROOM_ID_RE.test(roomId) || seenCollectorIds.has(roomId)) return null;
    const stateParsed = ChatMemoryRoomStateSchema.safeParse(item.state);
    if (!stateParsed.success) return null;
    const state = stateParsed.data;
    if (!isSafePosInt(item.generation)) return null;
    const room = byRoomId.get(roomId);
    if (!room || room.state !== state || room.generation !== item.generation || item.generation > raw.revision) return null;

    const resumeToken = item.resumeToken === null || item.resumeToken === undefined
      ? null
      : typeof item.resumeToken === "string" && item.resumeToken.length >= 1 && item.resumeToken.length <= 2048
        ? item.resumeToken
        : undefined;
    if (resumeToken === undefined) return null;

    const resumePosition = item.resumePosition === null || item.resumePosition === undefined
      ? null
      : isSafeNonNegInt(item.resumePosition)
        ? item.resumePosition
        : undefined;
    if (resumePosition === undefined) return null;

    if (state === "included" && (resumeToken === null || resumePosition === null)) return null;
    if (state !== "included" && (resumeToken !== null || resumePosition !== null)) return null;

    const resumedAtMs = item.resumedAtMs === null || item.resumedAtMs === undefined
      ? null
      : isSafeNonNegInt(item.resumedAtMs)
        ? item.resumedAtMs
        : undefined;
    if (resumedAtMs === undefined) return null;

    const purgeDue = item.purgeDue === null || item.purgeDue === undefined
      ? null
      : isSafePosInt(item.purgeDue)
        ? item.purgeDue
        : undefined;
    if (purgeDue === undefined) return null;

    const purged = item.purged === null || item.purged === undefined
      ? null
      : isSafePosInt(item.purged)
        ? item.purged
        : undefined;
    if (purged === undefined) return null;

    const sinkEpoch = item.sinkEpoch === null || item.sinkEpoch === undefined
      ? null
      : isSafeNonNegInt(item.sinkEpoch)
        ? item.sinkEpoch
        : undefined;
    if (sinkEpoch === undefined) return null;

    if (typeof item.purgeOwed !== "boolean") return null;
    const computedPurgeOwed = purgeDue !== null && purgeDue > (purged ?? 0);
    if (item.purgeOwed !== computedPurgeOwed) return null;
    if (room.knowledgeBase !== (purgeDue === null ? "none" : computedPurgeOwed ? "reconciling" : "purged")
      || (purged !== null && (sinkEpoch === null || purgeDue === null || purged > purgeDue))) return null;

    seenCollectorIds.add(roomId);
    collectorRooms.push({
      roomId,
      state,
      generation: item.generation,
      resumeToken,
      resumePosition,
      resumedAtMs,
      purgeDue,
      purged,
      sinkEpoch,
      purgeOwed: computedPurgeOwed,
    });
  }

  return {
    v: 1,
    revision: raw.revision,
    rooms,
    collectorRooms,
  };
}

export function toChatViewMemoryPolicy(payload: ChatMemoryListPayload): ChatViewMemoryPolicy {
  const map = new Map<string, ChatViewRoomMemoryPolicy>();
  for (const room of payload.collectorRooms) {
    map.set(room.roomId, {
      state: room.state,
      generation: room.generation,
      resumePosition: room.resumePosition,
    });
  }
  return {
    revision: payload.revision,
    rooms: map,
  };
}

/**
 * §1 Rule 1 / §5.2 / §6.4: Reads an event's Matrix stream position from
 * `GET /_matrix/client/v3/rooms/{room}/context/{event}?limit=0`.
 */
export async function fetchEventStreamPosition(
  http: MatrixHttp,
  roomId: string,
  eventId: string,
  signal?: AbortSignal,
): Promise<EventStreamPositionResult> {
  if (!CANONICAL_MATRIX_ROOM_ID_RE.test(roomId) || typeof eventId !== "string" || !eventId.startsWith("$")) {
    return { status: "not_found" };
  }
  let response;
  try {
    response = await http(
      "GET",
      `/_matrix/client/v3/rooms/${encodeURIComponent(roomId)}/context/${encodeURIComponent(eventId)}`,
      { query: { limit: "0" }, ...(signal ? { signal } : {}) },
    );
  } catch {
    return { status: "unavailable" };
  }
  if (response.status === 404 || response.status === 403) {
    return { status: "not_found" };
  }
  if (response.status !== 200) {
    return { status: "unavailable", httpStatus: response.status };
  }
  const position = matrixContextPosition(response.json, roomId, eventId);
  if (position === undefined) {
    return { status: "unavailable", httpStatus: 200 };
  }
  return { status: "ok", position };
}

/**
 * §5.1 Phase 2 OFF probe: samples the room's live end with the collector's exact
 * `dir=b&limit=1` probe (`matrix-collector.ts:1033-1049`) and parses its stream position.
 */
export async function probeRoomStreamBoundary(
  http: MatrixHttp,
  roomId: string,
  signal?: AbortSignal,
): Promise<RoomStreamBoundaryProbeResult> {
  let response;
  try {
    response = await http(
      "GET",
      `/_matrix/client/v3/rooms/${encodeURIComponent(roomId)}/messages`,
      {
        query: {
          dir: "b",
          limit: "1",
          filter: JSON.stringify({ types: CHAT_VIEW_MESSAGE_TYPES, lazy_load_members: true }),
        },
        ...(signal ? { signal } : {}),
      },
    );
  } catch {
    return { ok: false, reason: "unavailable" };
  }
  if (response.status === 403 || response.status === 404) {
    return { ok: false, reason: "not_joined", httpStatus: response.status };
  }
  if (response.status !== 200) {
    return { ok: false, reason: "unavailable", httpStatus: response.status };
  }
  const body = response.json;
  if (
    !isRecord(body)
    || !Array.isArray(body.chunk)
    || typeof body.start !== "string"
    || body.start.length < 1
    || body.start.length > 2048
  ) {
    return { ok: false, reason: "unavailable", httpStatus: 200 };
  }
  const position = parseMatrixStreamPosition(body.start);
  if (position === undefined) {
    return { ok: false, reason: "unavailable", httpStatus: 200 };
  }
  return { ok: true, token: body.start, position };
}

/**
 * §9.3 item 4: Confirms via the owner's read-only Matrix `/sync` that the owner
 * is joined to each room and that the room is neither tombstoned nor the controls room.
 */
export async function verifyOwnerMatrixRooms(
  http: MatrixHttp,
  roomIds: readonly string[],
  signal?: AbortSignal,
): Promise<Map<string, MatrixRoomVerification> | null> {
  const unique = [...new Set(roomIds)];
  const result = new Map<string, MatrixRoomVerification>();
  if (unique.length === 0) return result;

  const filter = JSON.stringify({
    presence: { types: [] },
    account_data: { types: [] },
    room: {
      rooms: unique,
      ephemeral: { types: [] },
      account_data: { types: [] },
      state: { types: CHAT_VIEW_STATE_TYPES, lazy_load_members: true },
      timeline: { limit: 0, types: CHAT_VIEW_MESSAGE_TYPES, lazy_load_members: true },
    },
  });

  let response;
  try {
    response = await http("GET", "/_matrix/client/v3/sync", {
      query: { filter, timeout: "0", set_presence: "offline" },
      ...(signal ? { signal } : {}),
    });
  } catch {
    return null;
  }
  if (response.status !== 200 || !isRecord(response.json)
    || typeof response.json.next_batch !== "string" || !response.json.next_batch) return null;
  if (response.json.rooms !== undefined && !isRecord(response.json.rooms)) return null;
  const roomsSection = isRecord(response.json.rooms) ? response.json.rooms : {};
  if (roomsSection.join !== undefined && !isRecord(roomsSection.join)) return null;
  const joined = isRecord(roomsSection.join) ? roomsSection.join : {};

  for (const roomId of unique) {
    const raw = joined[roomId];
    if (raw === undefined) {
      result.set(roomId, { ok: false, reason: "not_joined" });
      continue;
    }
    // This is a fresh sync with create state requested and no timeline. Without
    // that state the room type is unknown, including whether it is controls.
    if (!isRecord(raw) || !isRecord(raw.state) || !Array.isArray(raw.state.events)
      || !raw.state.events.some((event) => isRecord(event) && event.type === "m.room.create"
        && event.state_key === "" && isRecord(event.content))) return null;
    const policy = chatViewRoomPolicy(roomId, raw);
    if (policy.tombstoned) {
      result.set(roomId, { ok: false, reason: "room_tombstoned" });
    } else if (policy.control) {
      result.set(roomId, { ok: false, reason: "controls_room" });
    } else {
      result.set(roomId, { ok: true, policy });
    }
  }
  return result;
}

/**
 * Applies Matrix-session eligibility checks (tombstoned, controls_room, not_joined)
 * onto a SQL `ChatMemoryRoom` projection while preserving `state`, `generation`,
 * `enforcement`, `resumedAtMs`, and `knowledgeBase` (matching `ineligibleTombstoned` fixture).
 */
export function applyMatrixEligibilityOverlay(
  room: ChatMemoryRoom,
  verification: MatrixRoomVerification | undefined,
): ChatMemoryRoom {
  if (!verification || verification.ok) return room;
  if (!room.eligible) {
    // Prefer Matrix's tombstoned/controls_room reason over generic no_verified_binding when known.
    if (room.ineligibleReason === "no_verified_binding" && verification.reason !== "not_joined") {
      return {
        ...room,
        eligible: false,
        ineligibleReason: verification.reason,
        capability: { enforced: false },
      };
    }
    return room;
  }
  return {
    ...room,
    eligible: false,
    ineligibleReason: verification.reason,
    capability: { enforced: false },
  };
}
