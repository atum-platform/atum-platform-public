import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import { companyAIExecutionController } from "./company-ai-execution.ts";
import { companyPrivateCosController } from "./company-private-cos-controller.ts";
import { companyAgentNativeController } from "./company-agent-native.ts";

const controller = "75000000-0000-4000-8000-000000000001";
const executor = "75000000-0000-4000-8000-000000000002";
const task = "75000000-0000-4000-8000-000000000003";
const holder = "75000000-0000-4000-8000-000000000004";
const requestId = "75000000-0000-4000-8000-000000000005";
const bearer = "b".repeat(43);
const leaseToken = "l".repeat(43);
const credentialDigest = createHash("sha256").update(bearer).digest("hex");

function request(body: unknown) {
  return new Request("https://api.test/company-agent", {
    method: "POST",
    headers: { authorization: `Bearer ${bearer}`, "x-atum-controller": controller,
      "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

test("native admission sends only task, executor and host holder to SQL", async () => {
  let seen: unknown;
  const handle = companyAgentNativeController(async (name, args) => {
    seen = { name, args };
    return { schemaVersion: 2, state: "dispatched" };
  }, () => true);
  const response = await handle(request({ schemaVersion: 2, taskId: task, holderId: holder }),
    ["executors", executor, "native"]);
  assert.equal(response.status, 200);
  assert.deepEqual(seen, { name: "company_agent_native_dispatch", args: {
    p_controller: controller, p_credential_digest: credentialDigest,
    p_executor: executor, p_task: task, p_holder: holder,
  } });
  assert.equal((await handle(request({ schemaVersion: 2, taskId: task, holderId: holder, companyId: holder }),
    ["executors", executor, "native"])).status, 400);
});

test("home commits preserve the exact writer token and CAS envelope", async () => {
  const calls: unknown[] = [];
  const handle = companyAgentNativeController(async (name, args) => {
    calls.push({ name, args });
    return { schemaVersion: 1, pointer: { state: "committed" } };
  }, () => true);
  const body = { schemaVersion: 1, operation: "commit", requestId, taskId: task,
    leaseToken, leaseGeneration: 2, expectedGeneration: 3, generation: 4,
    manifestKey: "v1/home/4.manifest", manifestSha256: "a".repeat(64),
    sizeBytes: 100, imageDigest: `sha256:${"b".repeat(64)}`, configDigest: `sha256:${"c".repeat(64)}`,
    nativeSessionId: holder, profileDigest: "d".repeat(64),
    quiesced: true, intent: "release" };
  assert.equal((await handle(request(body), ["executors", executor, "home"])).status, 200);
  assert.deepEqual(calls[0], { name: "company_agent_home", args: {
    p_controller: controller, p_credential_digest: credentialDigest,
    p_executor: executor, p_input: body,
  } });
  assert.equal((await handle(request({ ...body, generation: 5 }),
    ["executors", executor, "home"])).status, 400);
});

test("disabled native authority fails before SQL", async () => {
  let called = false;
  const handle = companyAgentNativeController(async () => { called = true; }, () => false);
  assert.equal((await handle(request({ schemaVersion: 2, taskId: task, holderId: holder }),
    ["executors", executor, "native"])).status, 503);
  assert.equal(called, false);
});


test("company and private controller entry points reach native admission", async () => {
  const rpc = async (name: string) => {
    assert.equal(name, "company_agent_native_dispatch");
    return { schemaVersion: 2, state: "dispatched" };
  };
  const handlers = [
    companyAIExecutionController(rpc, { readCompanyAIEvent: async () => ({}) }, () => true),
    companyPrivateCosController(rpc, { room: async () => ({}), read: async () => ({}), welcome: async () => ({}) }, () => true),
  ];
  for (const handle of handlers) {
    const response = await handle(request({ schemaVersion: 2, taskId: task, holderId: holder }),
      ["executors", executor, "native"]);
    assert.equal(response.status, 200);
  }
});


test("redacted RPC errors preserve native conflict and denial status", async () => {
  for (const status of [400, 403, 409]) {
    const handle = companyAgentNativeController(async () => {
      throw Object.assign(new Error("redacted"), { status });
    }, () => true);
    const response = await handle(request({ schemaVersion: 2, taskId: task, holderId: holder }),
      ["executors", executor, "native"]);
    assert.equal(response.status, status);
  }
});

test("native SQL reasons survive the real redaction boundary without leaking messages", async () => {
  const { nativeRpcError } = await import("./company-agent-native-error.ts");
  for (const [message, reason, sqlcode] of [
    ["company_agent_home_busy", "busy", "PT409"],
    ["company_agent_home_generation_conflict", "generation_conflict", "PT409"],
    ["company_agent_home_request_conflict", "request_conflict", "PT409"],
    ["company_agent_native_conflict", "coordinate_conflict", "PT409"],
    ["company_agent_home_fenced", "stale_writer", "42501"],
    ["company_agent_task_stopped", "stopped", "42501"],
    ["secret arbitrary database message", "denied", "42501"],
  ] as const) {
    const handle = companyAgentNativeController(async () => {
      throw nativeRpcError("company_agent_home", { code: sqlcode, message });
    }, () => true);
    const response = await handle(request({ schemaVersion: 2, taskId: task, holderId: holder }),
      ["executors", executor, "native"]);
    assert.equal(response.status, sqlcode === "PT409" ? 409 : 403);
    assert.deepEqual(await response.json(), { schemaVersion: 1,
      error: { code: sqlcode === "PT409" ? "conflict" : "denied", reason } });
  }
});
