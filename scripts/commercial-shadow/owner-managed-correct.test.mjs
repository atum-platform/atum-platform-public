import assert from "node:assert/strict";
import test from "node:test";

import { parseCorrectionArgs, runCorrection } from "./owner-managed-correct.mjs";

const reservationId = "57000000-0000-4000-8000-000000000001";

test("operator recovery checks pending state, applies exact evidence, and verifies settlement", async (t) => {
  const calls = [];
  t.mock.method(globalThis, "fetch", async (url, options) => {
    calls.push({ name: new URL(url).pathname.split("/").at(-1), body: JSON.parse(options.body) });
    assert.equal(options.redirect, "error");
    return Response.json(calls.length === 1 ? { status: "reconciliation_pending" }
      : calls.length === 2 ? null : { status: "corrected", actual_microcredits: 29 });
  });
  const result = await runCorrection({
    argv: ["--reservation-id", reservationId, "--actual-microcredits", "29",
      "--confirm-actual-microcredits", "29", "--reason", "provider receipt reviewed",
      "--project-ref", "local", "--confirm", reservationId],
    env: { NEXT_PUBLIC_SUPABASE_URL: "http://127.0.0.1:55321", SUPABASE_SERVICE_ROLE_KEY: "fixture-only" },
  });
  assert.deepEqual(calls, [
    { name: "owner_managed_reconciliation_snapshot", body: { target_reservation_id: reservationId } },
    { name: "correct_owner_managed_reconciliation", body: { target_reservation_id: reservationId,
      p_actual_microcredits: 29, reason: "provider receipt reviewed" } },
    { name: "owner_managed_reconciliation_snapshot", body: { target_reservation_id: reservationId } },
  ]);
  assert.equal(result.after.status, "corrected");
});

test("operator recovery refuses unconfirmed provider state without attempting a correction", async (t) => {
  const fetch = t.mock.method(globalThis, "fetch", async () => Response.json({ status: "dispatched" }));
  await assert.rejects(runCorrection({
    argv: ["--reservation-id", reservationId, "--actual-microcredits", "0",
      "--confirm-actual-microcredits", "0", "--reason", "provider receipt reviewed",
      "--project-ref", "local", "--confirm", reservationId],
    env: { NEXT_PUBLIC_SUPABASE_URL: "http://127.0.0.1:55321", SUPABASE_SERVICE_ROLE_KEY: "fixture-only" },
  }), /reservation_not_pending_dispatched/);
  assert.equal(fetch.mock.callCount(), 1);
});

test("requires exact reservation confirmation and a reason", () => {
  assert.deepEqual(parseCorrectionArgs(["--",
    "--reservation-id", reservationId,
    "--actual-microcredits", "29",
    "--confirm-actual-microcredits", "29",
    "--reason", "provider receipt reviewed",
    "--project-ref", "local",
    "--confirm", reservationId,
  ]), { reservationId, actualMicrocredits: 29, reason: "provider receipt reviewed", projectRef: "local" });
  assert.throws(() => parseCorrectionArgs([
    "--reservation-id", reservationId,
    "--actual-microcredits", "29",
    "--confirm-actual-microcredits", "29",
    "--reason", "provider receipt reviewed",
    "--project-ref", "local",
    "--confirm", "57000000-0000-4000-8000-000000000002",
  ]), /confirm_must_equal_reservation_id/);
  assert.throws(() => parseCorrectionArgs([
    "--reservation-id", reservationId,
    "--actual-microcredits", "29",
    "--confirm-actual-microcredits", "290",
    "--reason", "provider receipt reviewed",
    "--project-ref", "local",
    "--confirm", reservationId,
  ]), /confirm_actual_must_equal_actual_microcredits/);
});

test("rejects negative, fractional, and unsafe correction amounts", () => {
  for (const amount of ["-1", "1.5", "9007199254740992"]) {
    assert.throws(() => parseCorrectionArgs([
      "--reservation-id", reservationId,
      "--actual-microcredits", amount,
      "--confirm-actual-microcredits", amount,
      "--reason", "provider receipt reviewed",
      "--project-ref", "local",
      "--confirm", reservationId,
    ]), /actual_microcredits/);
  }
});
