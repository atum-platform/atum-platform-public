import { test } from "node:test";
import assert from "node:assert/strict";

import { roomCursorsInput, roomCursorsResult } from "./cloud-room-cursors.ts";

const executorId = "21600000-0000-4000-8000-000000000003";

test("cursor reads and complete-scan writes have closed, bounded shapes", () => {
  assert.deepEqual(roomCursorsInput({ operation: "read", executorId }), {
    operation: "read",
    executorId,
  });
  const write = {
    operation: "write",
    executorId,
    cursors: [{ roomId: "!room:test", cursor: 123 }],
  };
  assert.deepEqual(roomCursorsInput(write), write);
  assert.throws(() =>
    roomCursorsInput({
      ...write,
      cursors: [...write.cursors, ...write.cursors],
    }),
  );
  assert.throws(() =>
    roomCursorsInput({
      ...write,
      cursors: [{ roomId: "bad room", cursor: 1 }],
    }),
  );
  assert.throws(() =>
    roomCursorsInput({
      ...write,
      cursors: [{ roomId: "!room:test", cursor: -1 }],
    }),
  );
  assert.throws(() => roomCursorsInput({ ...write, extra: true }));
});

test("cursor responses are exact and safe to put on disk", () => {
  const read = {
    profile: "atum.cloud-room-cursors/1",
    cursors: [{ roomId: "!room:test", cursor: 123 }],
  };
  assert.deepEqual(roomCursorsResult("read", read), read);
  assert.deepEqual(
    roomCursorsResult("write", {
      profile: "atum.cloud-room-cursors/1",
      saved: true,
    }),
    { profile: "atum.cloud-room-cursors/1", saved: true },
  );
  assert.throws(() =>
    roomCursorsResult("read", {
      ...read,
      cursors: [...read.cursors, ...read.cursors],
    }),
  );
  assert.throws(() =>
    roomCursorsResult("write", {
      profile: "atum.cloud-room-cursors/1",
      saved: false,
    }),
  );
});
