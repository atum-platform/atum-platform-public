import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import { companyAIPublicationController } from "./company-ai-publication.ts";

const controller = "75000000-0000-4000-8000-000000000001";
const task = "75000000-0000-4000-8000-000000000002";
const outbox = "75000000-0000-4000-8000-000000000003";
const bearer = "b".repeat(43);
const scopeDigest = "c".repeat(64);

function request(body: unknown, headers: Record<string, string> = {}) {
  return new Request("https://api.test/publish-check", { method: "POST", headers: {
    authorization: `Bearer ${bearer}`, "x-atum-controller": controller,
    "content-type": "application/json", ...headers,
  }, body: JSON.stringify(body) });
}
const input = { schemaVersion: 1, taskId: task, outboxId: outbox, scopeDigest, correctionRevision: 0 };

test("publication returns only the SQL-derived exact room/thread and deterministic transaction", async () => {
  const value = { schemaVersion: 1, verdict: "publish", taskId: task, outboxId: outbox,
    roomId: "!company:company-ai.test", threadRootEventId: "$root:company-ai.test",
    triggerEventId: "$mention:company-ai.test", transactionId: "75000000-0000-4000-8000-000000000004" } as const;
  const handle = companyAIPublicationController(async (name, args) => {
    assert.equal(name, "company_ai_publish_check");
    assert.deepEqual(args, { p_controller: controller, p_credential_digest: createHash("sha256").update(bearer).digest("hex"), p_task: task, p_outbox: outbox, p_scope_digest: scopeDigest, p_correction_revision: 0 });
    return value;
  }, () => true);
  const result = await handle(request(input), ["publish-check"]);
  assert.equal(result.status, 200);
  assert.deepEqual(await result.json(), value);
});

test("scope, correction and sibling-source refusals stay body-free with retry none", async () => {
  for (const reason of ["scope_mismatch", "correction_changed", "source_stale"] as const) {
    const value = { schemaVersion: 1, verdict: "withhold", taskId: task, outboxId: outbox,
      state: "body_free_terminal", reason, retry: "none" } as const;
    const handle = companyAIPublicationController(async () => value, () => true);
    const result = await handle(request(input), ["publish-check"]);
    assert.equal(result.status, 200);
    const body = await result.json();
    assert.deepEqual(body, value);
    assert.ok(!("roomId" in body));
  }
});

test("room selectors in body or headers are refused before SQL", async () => {
  let calls = 0;
  const handle = companyAIPublicationController(async () => { calls++; return null; }, () => true);
  assert.equal((await handle(request({ ...input, roomId: "!sibling:company-ai.test" }), ["publish-check"])).status, 400);
  assert.equal((await handle(request(input, { "x-atum-room": "!sibling:company-ai.test" }), ["publish-check"])).status, 400);
  assert.equal(calls, 0);
});

test("publication forwards controller identity and preserves SQL denial", async () => {
  const handle = companyAIPublicationController(async (_name, args) => {
    assert.equal(args.p_controller, controller);
    assert.equal(args.p_credential_digest, createHash("sha256").update(bearer).digest("hex"));
    throw { _error: "denied" };
  }, () => true);
  assert.equal((await handle(request(input), ["publish-check"])).status, 403);
});
