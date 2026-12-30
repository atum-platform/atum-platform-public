import { describe, it } from "node:test";
import assert from "node:assert/strict";

import {
  isRetryableLifecycleWorkerError,
  lifecycleWorkerErrorCode,
  runLifecycleWorker,
} from "./lifecycle-runtime.js";

describe("lifecycle worker runtime", () => {
  it("fails the process loop on a signing-store error instead of wedging", async () => {
    let idleCalls = 0;
    const result = await runLifecycleWorker(
      { async signNextEnvelope() { throw Object.assign(new Error("permission denied"), { code: "42501" }); } },
      1000,
      { isStopping: () => false, async idle() { idleCalls += 1; } },
    );
    assert.deepEqual(result, { status: "failed", errorCode: "database_42501" });
    assert.equal(idleCalls, 0);
  });

  it("retries allowlisted transient failures without hiding a sustained outage", async () => {
    let attempts = 0;
    let idleCalls = 0;
    const reports: string[] = [];
    const result = await runLifecycleWorker(
      {
        async signNextEnvelope() {
          attempts += 1;
          throw Object.assign(new Error("private database detail"), { code: "40001" });
        },
      },
      1000,
      {
        isStopping: () => false,
        async idle() { idleCalls += 1; },
        report(event, metadata) { reports.push(`${event}:${metadata?.errorCode ?? ""}`); },
      },
    );
    assert.deepEqual(result, { status: "failed", errorCode: "database_40001" });
    assert.equal(attempts, 4);
    assert.equal(idleCalls, 3);
    assert.deepEqual(reports, Array(3).fill("transient_failure:database_40001"));
  });

  it("resets the transient failure budget after a successful poll", async () => {
    let attempts = 0;
    let stopping = false;
    let idleCalls = 0;
    const result = await runLifecycleWorker(
      {
        async signNextEnvelope() {
          attempts += 1;
          if (attempts <= 3 || (attempts >= 5 && attempts <= 7)) {
            throw Object.assign(new Error("socket detail"), { code: "ECONNRESET" });
          }
          if (attempts === 4) return { signed: true };
          stopping = true;
          return null;
        },
      },
      1000,
      { isStopping: () => stopping, async idle() { idleCalls += 1; } },
    );
    assert.deepEqual(result, { status: "stopped" });
    assert.equal(attempts, 8);
    assert.equal(idleCalls, 6);
  });

  it("exits on a long-lived flapping connection", async () => {
    let attempts = 0;
    let currentTime = 0;
    const result = await runLifecycleWorker(
      {
        async signNextEnvelope() {
          attempts += 1;
          currentTime += 10_000;
          if (attempts % 2 === 1) {
            throw Object.assign(new Error("socket detail"), { code: "ECONNRESET" });
          }
          return null;
        },
      },
      1000,
      { isStopping: () => false, async idle() {}, now: () => currentTime },
    );
    assert.deepEqual(result, { status: "failed", errorCode: "database_connection_failed" });
    assert.equal(attempts, 5);
  });

  it("reports quarantined poison envelopes without exposing their contents", async () => {
    let stopping = false;
    const reports: string[] = [];
    const result = await runLifecycleWorker(
      {
        async signNextEnvelope() {
          stopping = true;
          return { outbox_id: "de305d54-75b4-431b-adb2-eb6b9e546014", quarantined: true };
        },
      },
      1000,
      {
        isStopping: () => stopping,
        async idle() {},
        report(event, metadata) { reports.push(`${event}:${metadata?.outboxId ?? ""}`); },
      },
    );
    assert.deepEqual(result, { status: "stopped" });
    assert.deepEqual(reports, ["envelope_quarantined:de305d54-75b4-431b-adb2-eb6b9e546014"]);
  });

  it("sleeps after an empty steady-state poll", async () => {
    let stopping = false;
    let idleCalls = 0;
    const result = await runLifecycleWorker(
      { async signNextEnvelope() { return null; } },
      1000,
      {
        isStopping: () => stopping,
        async idle() { idleCalls += 1; stopping = true; },
      },
    );
    assert.deepEqual(result, { status: "stopped" });
    assert.equal(idleCalls, 1);
  });

  it("stops without idling when shutdown arrives during a transient failure", async () => {
    let stopping = false;
    let idleCalls = 0;
    const result = await runLifecycleWorker(
      {
        async signNextEnvelope() {
          stopping = true;
          throw Object.assign(new Error("socket detail"), { code: "ECONNRESET" });
        },
      },
      1000,
      { isStopping: () => stopping, async idle() { idleCalls += 1; } },
    );
    assert.deepEqual(result, { status: "stopped" });
    assert.equal(idleCalls, 0);
  });

  it("does not enter an idle wait when shutdown arrives during a poll", async () => {
    let stopping = false;
    let idleCalls = 0;
    const result = await runLifecycleWorker(
      { async signNextEnvelope() { stopping = true; return null; } },
      10_000,
      { isStopping: () => stopping, async idle() { idleCalls += 1; } },
    );
    assert.deepEqual(result, { status: "stopped" });
    assert.equal(idleCalls, 0);
  });

  it("preserves safe authority errors without logging arbitrary messages", () => {
    assert.equal(
      lifecycleWorkerErrorCode(new Error("lifecycle_signing_authority_mismatch")),
      "lifecycle_signing_authority_mismatch",
    );
    assert.equal(lifecycleWorkerErrorCode(new Error("quarantine_failed")), "signing_failed");
    assert.equal(
      lifecycleWorkerErrorCode(
        Object.assign(new Error("invalid_app_lifecycle_outbox_payload"), { code: "22023" }),
      ),
      "invalid_app_lifecycle_outbox_payload",
    );
    assert.equal(lifecycleWorkerErrorCode({ name: "ZodError" }), "lifecycle_payload_schema_invalid");
    assert.equal(lifecycleWorkerErrorCode(new Error("unsafe value: account@example.com")), "signing_failed");
    assert.equal(
      lifecycleWorkerErrorCode(Object.assign(new Error("private"), { code: "ECONNRESET" })),
      "database_connection_failed",
    );
    assert.equal(
      lifecycleWorkerErrorCode(Object.assign(new Error("private"), { code: "EPIPE" })),
      "database_connection_failed",
    );
    assert.equal(isRetryableLifecycleWorkerError({ code: "CONNECT_TIMEOUT" }), true);
    assert.equal(isRetryableLifecycleWorkerError({ code: "EAI_AGAIN" }), true);
    assert.equal(isRetryableLifecycleWorkerError({ code: "ENOTFOUND" }), true);
    assert.equal(isRetryableLifecycleWorkerError({ code: "40P01" }), true);
    assert.equal(isRetryableLifecycleWorkerError({ code: "42501" }), false);
  });
});
