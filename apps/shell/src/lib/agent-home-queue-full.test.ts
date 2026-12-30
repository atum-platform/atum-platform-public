import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { agentOperationResult } from "./agent-home-authority.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { domainRpcError } from "./domain-rpc-error.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import { cloudFailure } from "./matrix-cloud-domain.ts";
import type { MasAuthority } from "./matrix-authority.ts";

// Controller input loss, step 1: the Shell translates the enqueue RPC's shared terminal `queue_full` refusal
// (`{seq, state:"dropped", duplicate, terminalReason:"queue_full"}`, first call and duplicate alike) into the
// same 409 the PT409 raise produces, and fails closed on every near miss.

const specFixture = readFileSync(new URL("../../../../spec/agent-home/v1.7/fixtures/queue-full.error.json", import.meta.url), "utf8");
const specBytes = JSON.stringify(JSON.parse(specFixture));
const pt409 = { code: "PT409", message: "matrix_conflict", details: "queue_full", hint: null };
const refused = (run: () => unknown, status: number, reason?: string) => assert.throws(run, (error: unknown) =>
  error instanceof CloudAuthorityError && error.status === status && (reason === undefined || error.reason === reason));
const headers = (response: Response) => JSON.stringify([...response.headers.entries()].sort());

const refusal = (duplicate: boolean) => ({ seq: 7, state: "dropped", duplicate, terminalReason: "queue_full" });

test("a shared terminal queue_full refusal, fresh or duplicate, is the 409 queue_full", () => {
  for (const duplicate of [false, true]) refused(() => agentOperationResult("enqueue", refusal(duplicate)), 409, "queue_full");
});

test("the translation is enqueue-only: another operation answering the shape is 503", () => {
  for (const operation of ["requeue", "abandon", "receipt", "take", "unknown", "constructor", "toString", "__proto__"]) {
    for (const duplicate of [false, true])
      refused(() => agentOperationResult(operation, refusal(duplicate)), 503, "response_invalid");
  }
});

test("every ordinary enqueue answer, including a stale drop, is unchanged", () => {
  for (const state of ["queued", "waiting_device", "taken", "done", "dropped"]) for (const duplicate of [false, true]) {
    const answer = { seq: 7, state, duplicate };
    assert.deepEqual(agentOperationResult("enqueue", answer), answer);
  }
});

test("near misses of the refusal shape fail closed as 503 response_invalid", () => {
  const nearMisses: unknown[] = [
    ...["queued", "waiting_device", "taken", "done"].map(state => ({ ...refusal(false), state })),
    ...["daily_cap", "stale", "", null, undefined, "QUEUE_FULL"].map(terminalReason => ({ ...refusal(false), terminalReason })),
    { ...refusal(false), extra: true },
    { ...refusal(true), details: { reason: "queue_full" } },
    ...[0, -1, 1.5, NaN, Infinity, Number.MAX_SAFE_INTEGER + 1, "7"].map(seq => ({ ...refusal(false), seq })),
    { ...refusal(false), duplicate: "false" },
    { state: "dropped", duplicate: false, terminalReason: "queue_full" },
    { seq: 7, state: "dropped", terminalReason: "queue_full" },
    { seq: 7, state: "dropped", duplicate: false, reason: "queue_full" },
    [refusal(false)], null, "queue_full",
  ];
  for (const value of nearMisses) refused(() => agentOperationResult("enqueue", value), 503, "response_invalid");
});

test("the translated 409 is byte-identical to the PT409 path and to the pack's fixture, headers included", async () => {
  const today = cloudFailure(domainRpcError("cloud_controller_agent", pt409), true);
  const todayBytes = await today.text();
  assert.equal(today.status, 409);
  assert.equal(todayBytes, specBytes);
  for (const duplicate of [false, true]) {
    let response: Response | undefined;
    try { agentOperationResult("enqueue", refusal(duplicate)); } catch (error) { response = cloudFailure(error, true); }
    assert.ok(response);
    assert.equal(response.status, 409);
    assert.equal(await response.text(), todayBytes);
    assert.equal(headers(response), headers(today));
  }
});

// ── Through the controller route ────────────────────────────────────────────────────
const controller = "17500000-0000-4000-8000-000000000001";
const executor = "2f4e6d8c-0b1a-4c3e-9d5f-7a6b8c9d0e14";
const issuer = "https://auth.test/";
const owner = "3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b", agent = "7c1e2d3f-4a5b-4c6d-8e7f-9a0b1c2d3e42";
const enqueue = JSON.parse(readFileSync(new URL("../../../../spec/agent-home/v1/fixtures/enqueue-matrix.request.json", import.meta.url), "utf8")) as Record<string, unknown>;

async function route(answer: () => unknown, request = enqueue) {
  const calls: string[] = [];
  const mas: MasAuthority = { introspect: async () => null, agentUser: async () => ({ id: "", matrixUser: "" }), userStatus: async () => "active",
    session: async () => null };
  const rpc = async (name: string) => {
    calls.push(name);
    if (name === "cloud_controller_mas_binding")
      return { issuer, ownerPrincipal: owner, agentPrincipal: agent, masUser: "AGENT", ownerMasUser: "HUMAN", userId: "@agent:test", deviceId: "DEVICE" };
    return answer();
  };
  const handle = matrixCloudController({ issuer }, mas, rpc, () => true, principal => principal === owner, { env: { ATUM_STORE_CLOUD_DELIVERY: "true" } });
  const response = await handle(new Request("https://api.test/api/matrix/v1/cloud/controller/agent", { method: "POST",
    headers: { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": controller, "content-type": "application/json" },
    body: JSON.stringify(request) }), ["agent"]);
  assert.deepEqual(calls, ["cloud_controller_mas_binding", "cloud_controller_agent"]);
  return { response, text: await response.text() };
}

test("the route answers the PT409 raise, a fresh refusal and a duplicate refusal with the same bytes and headers", async () => {
  const raised = await route(() => { throw domainRpcError("cloud_controller_agent", pt409); });
  assert.equal(raised.response.status, 409);
  assert.equal(raised.text, specBytes);
  for (const duplicate of [false, true]) {
    const translated = await route(() => refusal(duplicate));
    assert.equal(translated.response.status, 409);
    assert.equal(translated.text, raised.text);
    assert.equal(headers(translated.response), headers(raised.response));
  }
});

test("the route keeps a stale drop, a queued answer and a duplicate as 200 with DA's exact answer", async () => {
  for (const answer of [{ seq: 7, state: "dropped", duplicate: true }, { seq: 7, state: "dropped", duplicate: false },
    { seq: 7, state: "queued", duplicate: false }, { seq: 7, state: "queued", duplicate: true }]) {
    const { response, text } = await route(() => answer);
    assert.equal(response.status, 200);
    assert.equal(text, JSON.stringify(answer));
  }
});

test("the route fails closed on a mismatched or extended refusal shape", async () => {
  for (const answer of [{ ...refusal(false), state: "queued" }, { ...refusal(true), state: "done" }, { ...refusal(false), terminalReason: "daily_cap" },
    { ...refusal(false), extra: 1 }]) {
    const { response, text } = await route(() => answer);
    assert.equal(response.status, 503);
    assert.deepEqual(JSON.parse(text), { error: "matrix_503", details: { reason: "response_invalid" } });
  }
});

test("the route rejects an enqueue refusal returned for a home request", async () => {
  const { response, text } = await route(() => refusal(true), { executorId: executor, operation: "home" });
  assert.equal(response.status, 503);
  assert.deepEqual(JSON.parse(text), { error: "matrix_503", details: { reason: "response_invalid" } });
});
