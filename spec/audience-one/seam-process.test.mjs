import assert from "node:assert/strict";
import test from "node:test";

import { spawnSeamSync } from "./seam-process.mjs";

test("returns a completed seam child", () => {
  const result = spawnSeamSync(process.execPath, ["-e", "process.stdout.write('ok')"], { timeout: 1_000 });
  assert.equal(result.status, 0);
  assert.equal(result.stdout.toString("utf8"), "ok");
});

test("fails clearly instead of accepting or hanging on a stalled seam child", () => {
  assert.throws(
    () => spawnSeamSync(process.execPath, ["-e", "setInterval(() => {}, 1_000)"], { timeout: 100 }),
    /seam child timed out after 100ms: .*setInterval/,
  );
});
