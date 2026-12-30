import { MatrixAuthorityError } from "./matrix-authority.ts";

/**
 * Contract 5 (`atum.canonical-room/1`, spec/canonical-room/v1). The two owner
 * reads must emit a canonical room ID or explicit null: `room_id` in
 * atum.app_bot-status/1 and `roomId` on every active top-level agent row. A
 * missing field is an incompatible response, never null; a failure here is a
 * server fault (503), exactly like an invalid published bot.
 *
 * This is deliberately stricter than the legacy app-bot outcome input, which
 * only checks `min 3` and a leading `!`.
 */
const ROOM_ID = /^![!-9;-~]+:[!-~]+$/u;
const MIN_BYTES = 4;
const MAX_BYTES = 1024;
const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u;
const MATRIX_USER = /^@[!-9;-~]+:[!-~]+$/u;
const START_REASONS = new Set(["app_unavailable", "bot_unavailable", "not_published"]);
const validRoomId = (value: unknown): value is string => typeof value === "string"
  && Buffer.byteLength(value, "utf8") >= MIN_BYTES && Buffer.byteLength(value, "utf8") <= MAX_BYTES
  && ROOM_ID.test(value);

export interface CanonicalRoomStartRequest {
  requestId: string;
  appVersion?: string;
  roomId?: string;
}
export type CanonicalRoomStartResponse =
  | { state: "ready"; roomId: string; botUserId: string }
  | { state: "create"; botUserId: string }
  | { state: "unavailable"; reason: "app_unavailable" | "bot_unavailable" | "not_published" };

const recordKeys = (value: Record<string, unknown>, expected: readonly string[]) =>
  Object.keys(value).sort().join(",") === [...expected].sort().join(",");

/** Strict platform mirror of canonical-room/1.1's native request. */
export function canonicalRoomStartRequest(value: unknown): CanonicalRoomStartRequest {
  if (value === null || typeof value !== "object" || Array.isArray(value)) throw new MatrixAuthorityError(400);
  const input = value as Record<string, unknown>;
  if (!recordKeys(input, ["requestId", ...(input.appVersion === undefined ? [] : ["appVersion"]),
    ...(input.roomId === undefined ? [] : ["roomId"])]) || typeof input.requestId !== "string" || !UUID.test(input.requestId)
    || input.appVersion !== undefined && (typeof input.appVersion !== "string" || !/^[!-~]{1,100}$/u.test(input.appVersion))
    || input.roomId !== undefined && !validRoomId(input.roomId)) {
    throw new MatrixAuthorityError(400);
  }
  return input as unknown as CanonicalRoomStartRequest;
}

/** Strict platform validation of the private SQL RPC result. */
export function canonicalRoomStartResponse(value: unknown): CanonicalRoomStartResponse {
  if (value === null || typeof value !== "object" || Array.isArray(value)) throw new MatrixAuthorityError(503);
  const response = value as Record<string, unknown>;
  if (response.state === "ready" && recordKeys(response, ["state", "roomId", "botUserId"])
    && validRoomId(response.roomId)
    && typeof response.botUserId === "string" && response.botUserId.length <= MAX_BYTES && MATRIX_USER.test(response.botUserId)) {
    return response as CanonicalRoomStartResponse;
  }
  if (response.state === "create" && recordKeys(response, ["state", "botUserId"])
    && typeof response.botUserId === "string" && response.botUserId.length <= MAX_BYTES && MATRIX_USER.test(response.botUserId)) {
    return response as CanonicalRoomStartResponse;
  }
  if (response.state === "unavailable" && recordKeys(response, ["state", "reason"])
    && typeof response.reason === "string" && START_REASONS.has(response.reason)) {
    return response as CanonicalRoomStartResponse;
  }
  throw new MatrixAuthorityError(503);
}

/** The canonical room value: a full server-qualified room ID, or null. */
export function canonicalRoomId(value: unknown): string | null {
  if (value === null) return null;
  if (!validRoomId(value)) throw new MatrixAuthorityError(503);
  return value;
}

function record(value: unknown): Record<string, unknown> {
  if (value === null || typeof value !== "object" || Array.isArray(value)) throw new MatrixAuthorityError(503);
  return value as Record<string, unknown>;
}

/**
 * The `agents.list.response` projection as the contract accepts it: every active
 * top-level row carries a canonical `roomId` (or explicit null), and nested
 * `retired_agents` tombstones never acquire a mapping. Rows and their existing
 * fields pass through unchanged.
 */
export function canonicalAgentRows(value: unknown): unknown[] {
  if (!Array.isArray(value)) throw new MatrixAuthorityError(503);
  for (const row of value) {
    const entry = record(row);
    canonicalRoomId(entry.roomId);
    const retired = entry.retired_agents;
    if (retired !== undefined) {
      if (!Array.isArray(retired)) throw new MatrixAuthorityError(503);
      for (const tombstone of retired) {
        if (Object.hasOwn(record(tombstone), "roomId")) throw new MatrixAuthorityError(503);
      }
    }
  }
  return value;
}
