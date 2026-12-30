import assert from "node:assert/strict";
import test from "node:test";
import { cloudAccessTickInput, cloudAccessTickResult } from "./cloud-access-status.ts";

const executorId = "15800000-0000-4000-8000-000000000002";
const episodeId = "15800000-0000-4000-8000-000000000006";

test("access tick input is closed and executor-bound", () => {
  assert.deepEqual(cloudAccessTickInput({ profile: "atum.agent-access/1", operation: "tick", executorId }),
    { profile: "atum.agent-access/1", operation: "tick", executorId });
  for (const input of [
    { profile: "atum.agent-access/1", operation: "tick", executorId, owner: executorId },
    { profile: "atum.agent-access/1", operation: "read", executorId },
    { profile: "atum.agent-access/1", operation: "tick", executorId: "MAIN" },
  ]) assert.throws(() => cloudAccessTickInput(input));
});

test("access tick output preserves the five-minute and thirty-day clocks", () => {
  const startedAt = 1_791_100_800_000;
  assert.deepEqual(cloudAccessTickResult({
    profile: "atum.agent-access/1", state: "refused", effective: "none",
    reason: "trial_expired", episodeId, startedAt,
    stuckAt: startedAt + 5 * 60_000, finalAt: startedAt + 30 * 24 * 60 * 60_000,
    statusCode: "stuck", rotationAllowed: true, asOf: startedAt + 6 * 60_000,
  }).statusCode, "stuck");
  assert.deepEqual(cloudAccessTickResult({
    profile: "atum.agent-access/1", state: "available", effective: "paid",
    rotationAllowed: true, asOf: startedAt,
  }).state, "available");
});

test("access_final is the only state that stops rotation", () => {
  const startedAt = 1_791_100_800_000;
  const base = { profile: "atum.agent-access/1", state: "refused", effective: "none",
    reason: "no_offer", episodeId, startedAt, stuckAt: startedAt + 5 * 60_000,
    finalAt: startedAt + 30 * 24 * 60 * 60_000, asOf: startedAt };
  assert.equal(cloudAccessTickResult({ ...base, asOf: base.finalAt,
    statusCode: "access_final", rotationAllowed: false }).rotationAllowed, false);
  assert.throws(() => cloudAccessTickResult({ ...base, asOf: base.stuckAt,
    statusCode: "stuck", rotationAllowed: false }));
  assert.throws(() => cloudAccessTickResult({ ...base, asOf: base.finalAt,
    statusCode: "access_final", rotationAllowed: true }));
});
