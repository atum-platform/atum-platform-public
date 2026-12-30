import { CloudAuthorityError } from "./cloud-execution-authority.ts";

const UUID = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/;
const ROOM = /^![!-~]+$/;
const exact = (value: Record<string, unknown>, keys: string[]) =>
  Object.keys(value).sort().join(",") === keys.sort().join(",");
const object = (value: unknown): value is Record<string, unknown> =>
  !!value && typeof value === "object" && !Array.isArray(value);
const room = (value: unknown): value is string =>
  typeof value === "string" &&
  Buffer.byteLength(value, "utf8") >= 2 &&
  Buffer.byteLength(value, "utf8") <= 1024 &&
  ROOM.test(value);
const cursor = (value: unknown): value is number =>
  Number.isSafeInteger(value) && Number(value) >= 0;

export type CloudRoomCursor = { roomId: string; cursor: number };

export function roomCursorsInput(value: unknown): {
  operation: "read" | "write";
  executorId: string;
  cursors?: CloudRoomCursor[];
} {
  if (
    !object(value) ||
    !UUID.test(String(value.executorId)) ||
    !["read", "write"].includes(String(value.operation))
  )
    throw new CloudAuthorityError(400, "invalid");
  if (value.operation === "read") {
    if (!exact(value, ["operation", "executorId"]))
      throw new CloudAuthorityError(400, "invalid");
    return value as { operation: "read"; executorId: string };
  }
  if (
    !exact(value, ["operation", "executorId", "cursors"]) ||
    !Array.isArray(value.cursors) ||
    value.cursors.length > 100
  )
    throw new CloudAuthorityError(400, "invalid");
  const rooms = new Set<string>();
  for (const item of value.cursors) {
    if (
      !object(item) ||
      !exact(item, ["roomId", "cursor"]) ||
      !room(item.roomId) ||
      !cursor(item.cursor) ||
      rooms.has(item.roomId)
    )
      throw new CloudAuthorityError(400, "invalid");
    rooms.add(item.roomId);
  }
  return value as {
    operation: "write";
    executorId: string;
    cursors: CloudRoomCursor[];
  };
}

export function roomCursorsResult(
  operation: "read" | "write",
  value: unknown,
): unknown {
  if (!object(value) || value.profile !== "atum.cloud-room-cursors/1")
    throw new CloudAuthorityError(503, "unavailable");
  if (operation === "write") {
    if (!exact(value, ["profile", "saved"]) || value.saved !== true)
      throw new CloudAuthorityError(503, "unavailable");
    return value;
  }
  if (
    !exact(value, ["profile", "cursors"]) ||
    !Array.isArray(value.cursors) ||
    value.cursors.length > 1000
  )
    throw new CloudAuthorityError(503, "unavailable");
  const rooms = new Set<string>();
  for (const item of value.cursors) {
    if (
      !object(item) ||
      !exact(item, ["roomId", "cursor"]) ||
      !room(item.roomId) ||
      !cursor(item.cursor) ||
      rooms.has(item.roomId)
    )
      throw new CloudAuthorityError(503, "unavailable");
    rooms.add(item.roomId);
  }
  return value;
}
