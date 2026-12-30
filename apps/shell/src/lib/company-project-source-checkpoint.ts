import { createHash } from "node:crypto";
import type { MatrixHttp } from "./chat-view.ts";
import { isPlainObject as isRecord } from "./http-guards.ts";

const EVENT_ID = /^\$[!-~]{1,1023}$/u;
const USER = /^@[!-9;-~]{1,255}:[!-~]{1,255}$/u;

export interface ProjectSourceCheckpointRead {
  observedStreamPosition: number;
  factsStreamPosition: number;
  observedAt: string;
  checkpointValidUntil: string;
  syncTokenDigest: string;
}

function positionOf(token: string): number | null {
  const match = /^(?:s)?([0-9]+)/u.exec(token);
  const value = match ? Number(match[1]) : Number.NaN;
  return Number.isSafeInteger(value) && value >= 0 ? value : null;
}

function filter(roomId: string): string {
  return JSON.stringify({
    presence: { types: [] },
    account_data: { types: [] },
    room: {
      rooms: [roomId],
      ephemeral: { types: [] },
      account_data: { types: [] },
      state: { types: ["m.room.member"], lazy_load_members: true },
      timeline: { limit: 0, types: [], lazy_load_members: true },
    },
  });
}

function membershipJoin(state: unknown, userId: string): boolean {
  if (!Array.isArray(state)) return false;
  return state.some(event => isRecord(event) && event.type === "m.room.member"
    && event.state_key === userId && isRecord(event.content) && event.content.membership === "join");
}

/**
 * The smallest trustworthy source for the numeric Matrix stream position: a
 * read-only client sync as the assigned reader, followed by the exact room
 * state read. The numeric prefix of `next_batch` is the observed position; the
 * state read proves the reader is currently joined and the facts are current at
 * that position. The token itself never leaves this function.
 */
export async function readProjectSourceCheckpoint(input: {
  http: MatrixHttp;
  roomId: string;
  readerUserId: string;
  now?: () => number;
}): Promise<ProjectSourceCheckpointRead> {
  const now = input.now ?? Date.now;
  if (!/^![!-9;-~]{1,255}:[!-~]{1,255}$/u.test(input.roomId) || !USER.test(input.readerUserId)) {
    throw Error("source_checkpoint_identity_invalid");
  }
  const sync = await input.http("GET", "/_matrix/client/v3/sync", {
    query: { filter: filter(input.roomId), timeout: "0", set_presence: "offline" },
  });
  if (sync.status !== 200 || !isRecord(sync.json) || typeof sync.json.next_batch !== "string") {
    throw Error("source_checkpoint_sync_unavailable");
  }
  const observed = positionOf(sync.json.next_batch);
  if (observed === null) throw Error("source_checkpoint_position_invalid");
  const joined = isRecord(sync.json.rooms) && isRecord(sync.json.rooms.join)
    ? (sync.json.rooms.join as Record<string, unknown>)[input.roomId] : undefined;
  if (!isRecord(joined)) throw Error("source_checkpoint_room_not_joined");
  if (isRecord(joined.timeline) && joined.timeline.limited === true) {
    throw Error("source_checkpoint_sync_gap");
  }

  const state = await input.http("GET", `/_matrix/client/v3/rooms/${encodeURIComponent(input.roomId)}/state`);
  if (state.status !== 200 || !Array.isArray(state.json) || !membershipJoin(state.json, input.readerUserId)) {
    throw Error("source_checkpoint_room_not_joined");
  }
  if (state.json.some(event => isRecord(event) && typeof event.event_id === "string" && EVENT_ID.test(event.event_id) === false)) {
    throw Error("source_checkpoint_state_invalid");
  }
  const observedAtMs = now();
  return {
    observedStreamPosition: observed,
    factsStreamPosition: observed,
    observedAt: new Date(observedAtMs).toISOString(),
    checkpointValidUntil: new Date(observedAtMs + 5 * 60_000 - 1_000).toISOString(),
    syncTokenDigest: createHash("sha256").update(`${sync.json.next_batch}\u0000${input.roomId}`, "utf8").digest("hex"),
  };
}

export interface ProjectSourceCheckpointReaderInput {
  http: MatrixHttp;
  roomId: string;
  readerUserId: string;
}
export type ProjectSourceCheckpointReader =
  (input: ProjectSourceCheckpointReaderInput) => Promise<ProjectSourceCheckpointRead>;
