import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { matrixExecutionPolicy } from "./execution-policy.ts";

const root = new URL("../../../../spec/execution-policy/v1/", import.meta.url);
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}`, root), "utf8"));
const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const agent = "11111111-1111-4111-8111-111111111111";

function request(method: string, suffix: "execution-policy" | "execution-status", body?: unknown) {
  return new Request(`https://api.test/api/matrix/v1/agents/${agent}/${suffix}`, {
    method,
    ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }),
  });
}

test("owner policy GET and PUT use the frozen RPC shapes", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = matrixExecutionPolicy(async (name, args) => {
    calls.push({ name, args });
    return calls.length === 1 ? fixture("policy-default.response.json") : fixture("policy-saved.response.json");
  }, { open: () => true });

  const read = await handle(owner, request("GET", "execution-policy"), agent, "execution-policy");
  assert.equal(read.status, 200);
  assert.deepEqual(await read.json(), fixture("policy-default.response.json"));
  const update = fixture("policy-update.request.json");
  const written = await handle(owner, request("PUT", "execution-policy", update), agent, "execution-policy");
  assert.equal(written.status, 200);
  assert.deepEqual(await written.json(), fixture("policy-saved.response.json"));
  assert.deepEqual(calls, [
    { name: "matrix_execution_policy_read", args: { p_owner: owner.principal, p_agent: agent } },
    { name: "matrix_execution_policy_write", args: { p_owner: owner.principal, p_agent: agent, p_input: update } },
  ]);
});

test("every accepted status fixture crosses the provider boundary unchanged", async () => {
  const names = ["status-working.response.json", "status-yielding.response.json", "status-disabled-yielding.response.json",
    "status-disabled-active.response.json", "status-all-disabled.response.json", "status-idle.response.json", "status-unavailable.response.json"];
  for (const name of names) {
    const value = fixture(name);
    const calls: unknown[] = [];
    const handle = matrixExecutionPolicy(async (rpc, args) => { calls.push([rpc, args]); return value; }, { open: () => true });
    const response = await handle(owner, request("GET", "execution-status"), agent, "execution-status");
    assert.equal(response.status, 200, name);
    assert.deepEqual(await response.json(), value, name);
    assert.deepEqual(calls, [["matrix_execution_status", { p_owner: owner.principal, p_agent: agent }]], name);
  }
});

test("uppercase route UUIDs normalize to the canonical lowercase agent", async () => {
  let args: Record<string, unknown> | undefined;
  const handle = matrixExecutionPolicy(async (_name, value) => {
    args = value;
    return fixture("policy-default.response.json");
  }, { open: () => true });
  const response = await handle(owner, request("GET", "execution-policy"), agent.toUpperCase(), "execution-policy");
  assert.equal(response.status, 200);
  assert.equal(args?.p_agent, agent);
});

test("strict request validation rejects duplicate and injected destination fields", async () => {
  let calls = 0;
  const handle = matrixExecutionPolicy(async () => { calls += 1; return fixture("policy-saved.response.json"); }, { open: () => true });
  for (const name of ["policy-update-duplicate.request.json", "policy-update-runtime-injection.request.json"]) {
    const response = await handle(owner, request("PUT", "execution-policy", fixture(name)), agent, "execution-policy");
    assert.deepEqual([response.status, await response.json()], [400, fixture("error-invalid.response.json")], name);
  }
  assert.equal(calls, 0);
});

test("provider conflicts preserve only their closed reason and current revision", async () => {
  const cases = [
    [{ _executionPolicyError: { reason: "request_conflict" } }, "error-request-conflict.response.json"],
    [{ _executionPolicyError: { reason: "revision_conflict", revision: 7 } }, "error-revision-conflict.response.json"],
    [{ _executionPolicyError: { reason: "inventory_changed", revision: 7 } }, "error-inventory-changed.response.json"],
  ] as const;
  for (const [provider, expected] of cases) {
    const handle = matrixExecutionPolicy(async () => provider, { open: () => true });
    const response = await handle(owner, request("GET", "execution-policy"), agent, "execution-policy");
    const body = await response.json();
    assert.equal(response.status, 409, expected);
    assert.equal(body.error, fixture(expected).error, expected);
    assert.equal(body.details.reason, fixture(expected).details.reason, expected);
    if ("revision" in fixture(expected)) assert.equal(body.revision, 7, expected);
    else assert.equal("revision" in body, false, expected);
  }
});

test("malformed provider output and a closed owner gate are unavailable without data", async () => {
  const malformed = matrixExecutionPolicy(async () => ({ ...fixture("status-secret.response.json") }), { open: () => true });
  const bad = await malformed(owner, request("GET", "execution-status"), agent, "execution-status");
  assert.deepEqual([bad.status, await bad.json()], [503, fixture("error-unavailable.response.json")]);

  let called = false;
  const closed = matrixExecutionPolicy(async () => { called = true; return null; }, { open: () => false });
  const denied = await closed(owner, request("GET", "execution-policy"), agent, "execution-policy");
  assert.deepEqual([denied.status, await denied.json()], [503, fixture("error-unavailable.response.json")]);
  assert.equal(called, false);

  const wrongAgent = matrixExecutionPolicy(async () => ({
    ...fixture("policy-default.response.json"),
    agentPrincipal: "22222222-2222-4222-8222-222222222222",
  }), { open: () => true });
  const mismatched = await wrongAgent(owner, request("GET", "execution-policy"), agent, "execution-policy");
  assert.equal(mismatched.status, 503);
});

test("wrong methods, query strings and non-principal paths are invalid before RPC", async () => {
  let calls = 0;
  const handle = matrixExecutionPolicy(async () => { calls += 1; return null; }, { open: () => true });
  const invalid = [
    [request("POST", "execution-policy", {}), agent, "execution-policy"],
    [new Request(`https://api.test/api/matrix/v1/agents/${agent}/execution-policy?x=1`), agent, "execution-policy"],
    [request("GET", "execution-policy"), "not-a-principal", "execution-policy"],
    [request("PUT", "execution-status", {}), agent, "execution-status"],
  ] as const;
  for (const [input, principal, action] of invalid) {
    const response = await handle(owner, input, principal, action);
    assert.equal(response.status, 400);
  }
  assert.equal(calls, 0);
});
