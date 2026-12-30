import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";

import type { ManagedRecallRequest, ManagedRecallResponse } from "@atum/protocol";

import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";
import type { MatrixRecallDomain } from "./managed-recall.ts";

const controller = "73000000-0000-4000-8000-000000000001";
const executor = "73000000-0000-4000-8000-000000000002";
const owner = "73000000-0000-4000-8000-000000000003";
const agent = "73000000-0000-4000-8000-000000000004";
const issuer = "https://mas.test/";
const token = "s".repeat(43);

const recallRequest = (agentPrincipal = agent, audience: "private_owner" | "background_private" = "private_owner"):
ManagedRecallRequest => ({
  requestId: randomUUID(),
  audience: { class: audience },
  agentPrincipal,
  query: "What should I remember for this turn?",
  limits: { maxItems: 5, maxContentBytes: 1_536 },
});

function request(body: unknown, options: { query?: string; headers?: Record<string, string> } = {}) {
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/recall${options.query ?? ""}`, {
    method: "POST",
    headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller, "content-type": "application/json", ...options.headers },
    body: JSON.stringify(body),
  });
}

function fixture(options: { revokeDuringRecall?: boolean; noRecall?: boolean } = {}) {
  const calls: string[] = [];
  const recallCalls: unknown[][] = [];
  const state = {
    binding: { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent, masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" },
    enrollment: { state: "active", trust: "trusted" },
  };
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "cloud_controller_mas_binding") {
      assert.deepEqual(args, { p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token) });
      return state.binding;
    }
    if (name === "cloud_execution_status") return { agents: [{ agentPrincipal: agent, executor: "cloud", readiness: "ready", enrollment: state.enrollment }] };
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("not used"); },
    session: async () => { throw new Error("not used"); },
    agentUser: async () => { throw new Error("not used"); },
    userStatus: async ({ masUser }) => { calls.push(`status:${masUser}`); return "active"; },
  };
  const recall: MatrixRecallDomain = async (...args) => {
    recallCalls.push(args);
    if (options.revokeDuringRecall) state.enrollment = { state: "revoked", trust: "trusted" };
    const input = args[2] as ManagedRecallRequest;
    const body: ManagedRecallResponse = {
      requestId: input.requestId,
      audience: input.audience,
      status: "ok",
      items: [],
      coverage: [],
      contentBytes: 0,
    };
    return { status: 200, body };
  };
  const handle = matrixCloudController(
    { issuer }, mas, rpc, () => true, () => true, {},
    undefined, undefined, undefined, undefined, undefined, undefined,
    options.noRecall ? undefined : recall,
  );
  return { calls, recallCalls, state, handle };
}

const path = ["executors", executor, "recall"];

test("cloud recall derives owner and agent from the executor and rechecks both after retrieval", async () => {
  const f = fixture();
  const input = recallRequest(agent, "background_private");
  const response = await f.handle(request(input), path);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), {
    requestId: input.requestId,
    audience: { class: "background_private" },
    status: "ok",
    items: [],
    coverage: [],
    contentBytes: 0,
  });
  assert.equal(f.recallCalls.length, 1);
  assert.deepEqual(f.recallCalls[0]?.slice(0, 3), [{ principal: owner, issuer }, agent, input]);
  assert.equal((f.recallCalls[0]?.[3] as { route?: unknown })?.route, "cloud");
  assert.ok((f.recallCalls[0]?.[3] as { signal?: unknown })?.signal instanceof AbortSignal);
  assert.deepEqual(f.calls, [
    "cloud_controller_mas_binding", "cloud_execution_status", "status:OWNER", "status:AGENT",
    "cloud_controller_mas_binding", "cloud_execution_status", "status:OWNER", "status:AGENT",
  ]);
});

test("cloud recall discards an answer when enrollment is revoked in flight", async () => {
  const f = fixture({ revokeDuringRecall: true });
  const response = await f.handle(request(recallRequest()), path);
  assert.equal(response.status, 403);
  assert.deepEqual(await response.json(), { error: "matrix_403" });
  assert.equal(f.recallCalls.length, 1);
});

test("cloud recall rejects forged agents, account fields and non-private audiences before retrieval", async () => {
  for (const [body, status] of [
    [recallRequest("73000000-0000-4000-8000-000000000099"), 403],
    [{ ...recallRequest(), accountId: owner }, 400],
    [{ ...recallRequest(), audience: { class: "shared_room", roomId: "!room:atumplatform.com" } }, 400],
    [{ ...recallRequest(), audience: { class: "unknown" } }, 400],
  ] as const) {
    const f = fixture();
    const response = await f.handle(request(body), path);
    assert.equal(response.status, status);
    assert.deepEqual(f.recallCalls, []);
  }
});

test("an unwired control plane fails closed after authenticating the executor", async () => {
  const f = fixture({ noRecall: true });
  const response = await f.handle(request(recallRequest()), path);
  assert.equal(response.status, 503);
  assert.deepEqual(await response.json(), { error: "matrix_503", details: { reason: "not_configured" } });
  assert.deepEqual(f.recallCalls, []);
});
