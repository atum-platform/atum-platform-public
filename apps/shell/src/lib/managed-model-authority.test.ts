import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { cloudRpcError } from "./cloud-execution-authority.ts";
import { matrixManagedModel } from "./managed-model-authority.ts";

const root = new URL("../../../../spec/model-choice/v1.1/", import.meta.url);
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}`, root), "utf8"));
const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const agent = "11111111-1111-4111-8111-111111111111";

function projectedLegacyOffer(name: string) {
  const fixtureResponse = fixture(name);
  const models = [
    ["nguyet-thuc", "GPT-6 Luna"],
    ["sonnet", "Sonnet 5.5"],
    ["gemini", "Gemini 3.8 Flash"],
    ["glm", "GLM 5.3 Flash"],
  ].map(([alias, displayName]) => ({
    ...fixtureResponse.models.find((row: { alias: string }) => row.alias === alias), displayName,
  }));
  return { ...fixtureResponse, models };
}

function request(method: string, suffix: "models" | "model-choice", body?: unknown) {
  return new Request(`https://api.test/api/matrix/v1/agents/${agent}/${suffix}`, {
    method,
    ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }),
  });
}

test("GET offer and PUT choice use the frozen provider RPCs", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = matrixManagedModel(async (name, args) => {
    calls.push({ name, args });
    return calls.length === 1 ? fixture("provider-default.response.json") : fixture("provider-saved.response.json");
  }, { open: () => true });

  const read = await handle(owner, request("GET", "models"), agent, "models");
  assert.equal(read.status, 200);
  assert.deepEqual(await read.json(), projectedLegacyOffer("provider-default.response.json"));
  const input = fixture("choice-write.request.json");
  const written = await handle(owner, request("PUT", "model-choice", input), agent, "model-choice");
  assert.equal(written.status, 200);
  assert.deepEqual(await written.json(), projectedLegacyOffer("provider-saved.response.json"));
  assert.deepEqual(calls, [
    { name: "matrix_model_choice_read", args: { p_owner: owner.principal, p_agent: agent } },
    { name: "matrix_model_choice_write", args: { p_owner: owner.principal, p_agent: agent, p_input: input } },
  ]);
});

test("uppercase route UUIDs normalize and bind the response to that agent", async () => {
  let args: Record<string, unknown> | undefined;
  const handle = matrixManagedModel(async (_name, value) => { args = value; return fixture("provider-default.response.json"); }, { open: () => true });
  const response = await handle(owner, request("GET", "models"), agent.toUpperCase(), "models");
  assert.equal(response.status, 200);
  assert.equal(args?.p_agent, agent);

  const mismatch = matrixManagedModel(async () => ({ ...fixture("provider-default.response.json"),
    agentPrincipal: "22222222-2222-4222-8222-222222222222" }), { open: () => true });
  assert.equal((await mismatch(owner, request("GET", "models"), agent, "models")).status, 503);
});

test("write validation refuses secrets, connections, Max and unknown fields before RPC", async () => {
  let calls = 0;
  const handle = matrixManagedModel(async () => { calls += 1; return fixture("provider-saved.response.json"); }, { open: () => true });
  const base = fixture("choice-write.request.json");
  const invalid = [
    fixture("choice-write-secret.request.json"),
    { ...base, choice: { v: 2, source: "connection", connectionId: "chatgpt-plan", model: "gpt-6-luna" } },
    { ...base, choice: { ...base.choice, effort: "max" } },
    { ...base, owner: owner.principal },
  ];
  for (const body of invalid) {
    const response = await handle(owner, request("PUT", "model-choice", body), agent, "model-choice");
    assert.deepEqual([response.status, await response.json()], [400, fixture("error-invalid.response.json")]);
  }
  assert.equal(calls, 0);
});

test("provider conflicts retain only their closed retry fields", async () => {
  const cases = [
    [{ _modelChoiceError: { reason: "request_conflict" } }, "error-request-conflict.response.json"],
    [{ _modelChoiceError: { reason: "revision_conflict", revision: 1 } }, "error-revision-conflict.response.json"],
    [{ _modelChoiceError: { reason: "policy_changed", policyDigest: fixture("provider-default.response.json").policyDigest } }, "error-policy-changed.response.json"],
    [{ _modelChoiceError: { reason: "cost_limit" } }, "error-choice-unavailable.response.json"],
    [{ _modelChoiceError: { reason: "entitlement_required" } }, "error-entitlement.response.json"],
  ] as const;
  for (const [provider, expected] of cases) {
    const handle = matrixManagedModel(async () => provider, { open: () => true });
    const response = await handle(owner, request("GET", "models"), agent, "models");
    assert.deepEqual([response.status, await response.json()], [Number(expected.includes("entitlement") ? 403 : 409), fixture(expected)], expected);
  }
});

test("shared SQL error mapping keeps model conflicts distinct from outages and denials", () => {
  for (const reason of ["model_unavailable", "effort_unavailable", "cost_limit", "data_restricted", "policy_changed"]) {
    assert.equal(cloudRpcError({ message: "matrix_denied", details: reason })?.status, 409, reason);
  }
  for (const reason of ["policy_disabled", "provider_unavailable", "cloud_unavailable"]) {
    assert.equal(cloudRpcError({ message: "matrix_denied", details: reason })?.status, 503, reason);
  }
  assert.equal(cloudRpcError({ message: "matrix_denied", details: "entitlement_required" })?.status, 403);
});

test("closed flag, malformed provider output and invalid paths expose no model data", async () => {
  let calls = 0;
  const closed = matrixManagedModel(async () => { calls += 1; return null; }, { open: () => false });
  const unavailable = await closed(owner, request("GET", "models"), agent, "models");
  assert.deepEqual([unavailable.status, await unavailable.json()], [503, fixture("error-unavailable.response.json")]);
  assert.equal(calls, 0);

  const malformed = matrixManagedModel(async () => ({ ...fixture("provider-default.response.json"),
    accessToken: "synthetic-only" }), { open: () => true });
  assert.equal((await malformed(owner, request("GET", "models"), agent, "models")).status, 503);

  const invalid = [
    [new Request(`https://api.test/api/matrix/v1/agents/${agent}/models?x=1`), agent, "models"],
    [request("GET", "models"), "not-a-principal", "models"],
    [request("POST", "model-choice", {}), agent, "model-choice"],
  ] as const;
  const open = matrixManagedModel(async () => { calls += 1; return null; }, { open: () => true });
  for (const [input, principal, action] of invalid) {
    assert.equal((await open(owner, input, principal, action)).status, 400);
  }
  assert.equal(calls, 0);
});

// model-choice/1.3 destination routes: the same owner-only, flag-gated provider, with the 1.3 frozen fixtures.
const root13 = new URL("../../../../spec/model-choice/v1.3/", import.meta.url);
const fixture13 = (name: string) => JSON.parse(readFileSync(new URL(`fixtures/${name}`, root13), "utf8"));
type Action13 = "model-destinations" | "model-daily-cap";
function request13(method: string, suffix: Action13, body?: unknown) {
  return new Request(`https://api.test/api/matrix/v1/agents/${agent}/${suffix}`, {
    method,
    ...(body === undefined ? {} : { headers: { "content-type": "application/json" }, body: JSON.stringify(body) }),
  });
}
// The fixtures name a synthetic agent; the route binds the response to the one in the path.
const snapshot13 = (name = "destination.snapshot.json") => fixture13(name);

test("1.3 GET destinations and PUT choice/cap use the destination RPCs with server-derived owner and agent", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = matrixManagedModel(async (name, args) => { calls.push({ name, args }); return snapshot13(); }, { open: () => true });

  const read = await handle(owner, request13("GET", "model-destinations"), agent, "model-destinations");
  assert.equal(read.status, 200);
  assert.deepEqual(await read.json(), snapshot13());
  for (const name of ["destination-cloud-atum", "destination-mac-atum", "destination-mac-chatgpt", "destination-mac-own-key"]) {
    const input = fixture13(`${name}.request.json`);
    const written = await handle(owner, request13("PUT", "model-destinations", input), agent, "model-destinations");
    assert.equal(written.status, 200, name);
    assert.deepEqual(calls.at(-1), { name: "matrix_model_destination_write", args: { p_owner: owner.principal, p_agent: agent, p_input: input } });
  }
  for (const name of ["daily-cap-default", "daily-cap-unlimited"]) {
    const input = fixture13(`${name}.request.json`);
    const written = await handle(owner, request13("PUT", "model-daily-cap", input), agent, "model-daily-cap");
    assert.equal(written.status, 200, name);
    assert.deepEqual(calls.at(-1), { name: "matrix_model_daily_cap_write", args: { p_owner: owner.principal, p_agent: agent, p_input: input } });
  }
  assert.deepEqual(calls[0], { name: "matrix_model_destination_read", args: { p_owner: owner.principal, p_agent: agent } });
});

test("1.3 writes refuse what the contract rejects before any RPC", async () => {
  let calls = 0;
  const handle = matrixManagedModel(async () => { calls += 1; return snapshot13(); }, { open: () => true });
  const bad = [
    ["model-destinations", "destination-cloud-chatgpt.request.json"],
    ["model-destinations", "destination-cloud-own-key.request.json"],
    ["model-destinations", "destination-mac-atum-max.request.json"],
    ["model-destinations", "destination-mac-atum-provider-model.request.json"],
    ["model-destinations", "destination-secret.request.json"],
    ["model-daily-cap", "daily-cap-negative.request.json"],
  ] as const;
  for (const [action, name] of bad) {
    const response = await handle(owner, request13("PUT", action, fixture13(name)), agent, action);
    assert.deepEqual([response.status, await response.json()], [400, fixture13("error-invalid.response.json")], name);
  }
  const base = fixture13("destination-cloud-atum.request.json");
  for (const body of [{ ...base, owner: owner.principal }, { ...base, agentPrincipal: agent }]) {
    assert.equal((await handle(owner, request13("PUT", "model-destinations", body), agent, "model-destinations")).status, 400);
  }
  assert.equal(calls, 0);
});

test("1.3 closed flag, wrong methods and malformed or inconsistent snapshots expose nothing", async () => {
  let calls = 0;
  const closed = matrixManagedModel(async () => { calls += 1; return null; }, { open: () => false });
  const refusal = await closed(owner, request13("GET", "model-destinations"), agent, "model-destinations");
  assert.deepEqual([refusal.status, await refusal.json()], [503, fixture13("error-unavailable.response.json")]);
  assert.equal(calls, 0);

  const open = matrixManagedModel(async () => { calls += 1; return null; }, { open: () => true });
  for (const [input, action] of [
    [request13("POST", "model-destinations", {}), "model-destinations"],
    [request13("GET", "model-daily-cap"), "model-daily-cap"],
    [request13("POST", "model-daily-cap", {}), "model-daily-cap"],
    [new Request(`https://api.test/api/matrix/v1/agents/${agent}/model-destinations?x=1`), "model-destinations"],
  ] as const) {
    assert.equal((await open(owner, input, agent, action)).status, 400);
  }
  assert.equal(calls, 0);

  for (const provider of [
    { ...snapshot13(), accessToken: "synthetic-only" },
    { ...snapshot13(), agentPrincipal: "22222222-2222-4222-8222-222222222222" },
    snapshot13("destination-duplicate.snapshot.json"),
    snapshot13("destination-exhausted-below-cap.snapshot.json"),
    snapshot13("destination-spend-mismatch.snapshot.json"),
  ]) {
    const handle = matrixManagedModel(async () => ({ ...provider, agentPrincipal: provider.agentPrincipal ?? agent }), { open: () => true });
    const response = await handle(owner, request13("GET", "model-destinations"), agent, "model-destinations");
    assert.equal(response.status, 503);
  }
});

test("1.3 provider conflicts keep their closed retry fields on both writes", async () => {
  const cases = [
    [{ _modelChoiceError: { reason: "request_conflict" } }, "error-request-conflict.response.json"],
    [{ _modelChoiceError: { reason: "revision_conflict", revision: 1 } }, "error-revision-conflict.response.json"],
    [{ _modelChoiceError: { reason: "policy_changed", policyDigest: snapshot13().policyDigest } }, "error-policy-changed.response.json"],
    [{ _modelChoiceError: { reason: "cost_limit" } }, "error-choice-unavailable.response.json"],
  ] as const;
  for (const [provider, expected] of cases) {
    const handle = matrixManagedModel(async () => provider, { open: () => true });
    const choice = await handle(owner, request13("PUT", "model-destinations", fixture13("destination-cloud-atum.request.json")), agent, "model-destinations");
    assert.deepEqual([choice.status, await choice.json()], [409, fixture13(expected)], expected);
    const cap = await handle(owner, request13("PUT", "model-daily-cap", fixture13("daily-cap-default.request.json")), agent, "model-daily-cap");
    assert.deepEqual([cap.status, await cap.json()], [409, fixture13(expected)], expected);
  }
});




test("1.7 negotiation adds the curated Proton catalog and fences stale policy", async () => {
  const envelope = JSON.parse(readFileSync(new URL("../../../../spec/model-choice/v1.7/fixtures/shelf-snapshot.json", import.meta.url), "utf8"));
  const handle = matrixManagedModel(async () => envelope.snapshot, { open: () => true });
  const req = () => new Request(`https://api.test/api/matrix/v1/agents/${agent}/models`, {
    headers: { "x-atum-model-choice-profile": "atum.model-choice/1.7" },
  });
  const response = await handle(owner, req(), agent, "models");
  assert.equal(response.status, 200);
  const expected = structuredClone(envelope);
  expected.snapshot.models[0].displayName = "GPT-6 Luna";
  expected.snapshot.models[1].displayName = "GPT-6.1 Sol";
  assert.deepEqual(await response.json(), expected);
  const legacy = await handle(owner, request("GET", "models"), agent, "models");
  assert.deepEqual(await legacy.json(), expected.snapshot);
  envelope.snapshot.policyVersion = "2026-11-09.2";
  assert.equal((await handle(owner, req(), agent, "models")).status, 503);
});

test("1.8 negotiation projects pinned model names with the original catalog and grant", async () => {
  const envelope = JSON.parse(readFileSync(new URL("../../../../spec/model-choice/v1.8/fixtures/shelf-snapshot.json", import.meta.url), "utf8"));
  const handle = matrixManagedModel(async () => envelope.snapshot, { open: () => true });
  const req = () => new Request(`https://api.test/api/matrix/v1/agents/${agent}/models`, {
    headers: { "x-atum-model-choice-profile": "atum.model-choice/1.8" },
  });
  const response = await handle(owner, req(), agent, "models");
  assert.equal(response.status, 200);
  const expected = structuredClone(envelope);
  expected.snapshot.models[0].displayName = "GPT-6 Luna";
  expected.snapshot.models[1].displayName = "GPT-6.1 Terra";
  assert.deepEqual(await response.json(), expected);
  const nhat = envelope.catalog.models.find((row: { alias: string }) => row.alias === "nhat-thuc");
  assert.deepEqual({ providerModel: nhat.providerModel, displayName: nhat.displayName },
    { providerModel: "openai/gpt-6.1-terra", displayName: "Nhật Thực 1.2" });
  const legacy = await handle(owner, request("GET", "models"), agent, "models");
  assert.deepEqual(await legacy.json(), expected.snapshot);
  envelope.snapshot.policyVersion = "2026-10-31.1";
  assert.equal((await handle(owner, req(), agent, "models")).status, 503);
});

test("offers Sonnet only when the governed offer admits it and preserves an unavailable saved Sonnet", async () => {
  const base = fixture("provider-default.response.json");
  const saved = fixture("provider-saved.response.json");
  const sonnet = base.models.find((row: { alias: string }) => row.alias === "sonnet");
  const denied = { state: "unavailable", reason: "model_not_allowed" };
  for (const [snapshot, visible] of [
    [base, true],
    [{ ...base, models: base.models.map((row: { alias: string }) =>
      row.alias === "sonnet" ? { ...sonnet, eligibility: denied } : row) }, false],
    [{ ...base, models: base.models.map((row: { alias: string }) =>
      row.alias === "sonnet" ? { ...sonnet, providerModel: "anthropic/another-model" } : row) }, false],
    [{ ...saved, grant: { profile: saved.grant.profile, state: denied.state, reason: denied.reason, policyDigest: saved.policyDigest },
      models: saved.models.map((row: { alias: string }) =>
        row.alias === "sonnet" ? { ...sonnet, eligibility: denied } : row) }, true],
  ] as const) {
    const handle = matrixManagedModel(async () => snapshot, { open: () => true });
    const response = await handle(owner, request("GET", "models"), agent, "models");
    assert.equal(response.status, 200);
    const result = await response.json();
    const row = result.models.find((model: { alias: string }) => model.alias === "sonnet");
    assert.equal(row?.displayName, visible ? "Sonnet 5.5" : undefined);
    if (row) assert.deepEqual(row.eligibility, snapshot.source === "saved" ? denied : sonnet.eligibility);
    assert.deepEqual(result.choice, snapshot.choice);
    assert.deepEqual(result.grant, snapshot.grant);
  }
});
