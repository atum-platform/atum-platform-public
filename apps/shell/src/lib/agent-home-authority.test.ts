import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { agentOperationInput, agentOperationResult, devicesOperationInput, devicesOperationResult, invocationOperationResult, occurrenceOperationInput,
  occurrenceOperationResult } from "./agent-home-authority.ts";
import { CloudAuthorityError, cloudRpcError } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import { cloudFailure } from "./matrix-cloud-domain.ts";
import type { MasAuthority } from "./matrix-authority.ts";

// Every accept and reject fixture of the frozen packs, through the route's validators.
type Fixture = { file: string; message?: string; expect: "accept" | "reject"; violation?: string };
const pack = (name: string) => {
  const root = new URL(`../../../../spec/${name}/v1/`, import.meta.url);
  const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { fixtures: Fixture[] };
  return contract.fixtures.filter(f => f.message).map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) as unknown }));
};
const agentHome = pack("agent-home"), deviceService = pack("device-service"), cloudExecution = pack("cloud-execution");
const binding = { ownerPrincipal: "3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b", agentPrincipal: "7c1e2d3f-4a5b-4c6d-8e7f-9a0b1c2d3e42" };
const refused = (run: () => unknown, status: number) => assert.throws(run, (error: unknown) => error instanceof CloudAuthorityError && error.status === status);

test("every agent-home request fixture is accepted or refused exactly as the pack says", () => {
  const requests = agentHome.filter(f => /^agent\.[a-z]+\.request$/.test(f.message!));
  assert.ok(requests.some(f => f.expect === "accept") && requests.some(f => f.expect === "reject"));
  for (const fixture of requests) {
    if (fixture.expect === "accept") assert.deepEqual(agentOperationInput(fixture.value, binding), fixture.value, fixture.file);
    else refused(() => agentOperationInput(fixture.value, binding), 400);
  }
});

test("every agent-home response fixture is a shape DA may answer with", () => {
  const ops: Record<string, string[]> = { "agent.ok.response": ["receipt", "dispatched", "release", "published"] };
  const responses = agentHome.filter(f => /^agent\.[a-z]+\.response$/.test(f.message!));
  assert.ok(responses.length > 0);
  for (const fixture of responses) {
    assert.equal(fixture.expect, "accept");
    for (const op of ops[fixture.message!] ?? [fixture.message!.split(".")[1]!]) assert.deepEqual(agentOperationResult(op, fixture.value), fixture.value, fixture.file);
  }
  refused(() => agentOperationResult("take", { item: null, stale: [1, 1] }), 503);
  refused(() => agentOperationResult("commit", { transactionId: binding.agentPrincipal, homeGeneration: 1, leaseTokenHash: "x" }), 503);
});

test("SQL refusals become exactly the pack's error envelopes", async () => {
  const sql = { "stale-term.error.json": { code: "P0001", message: "matrix_denied", details: "stale_term" },
    "stale-generation.error.json": { code: "PT409", message: "matrix_conflict", details: "stale_generation" },
    "queue-full.error.json": { code: "PT409", message: "matrix_conflict", details: "queue_full" } } as const;
  for (const [file, error] of Object.entries(sql)) {
    const fixture = agentHome.find(f => f.file.endsWith(file))!;
    const response = cloudFailure(cloudRpcError(error));
    assert.deepEqual(await response.json(), fixture.value, file);
  }
  assert.equal(cloudRpcError({ code: "P0001", message: "matrix_denied", details: "private text" }), undefined, "unknown text is never passed through");
});

test("occurrence and devices fixtures follow their packs", () => {
  for (const fixture of cloudExecution.filter(f => f.message === "occurrence.request")) {
    if (fixture.expect === "accept") occurrenceOperationInput(fixture.value); else refused(() => occurrenceOperationInput(fixture.value), 400);
  }
  for (const fixture of cloudExecution.filter(f => f.message === "occurrence.response")) assert.deepEqual(occurrenceOperationResult(fixture.value), fixture.value);
  for (const fixture of deviceService.filter(f => f.message === "devices.list.request")) {
    if (fixture.expect === "accept") devicesOperationInput(fixture.value); else refused(() => devicesOperationInput(fixture.value), 400);
  }
  for (const fixture of deviceService.filter(f => f.message === "devices.list.response")) assert.deepEqual(devicesOperationResult(fixture.value), fixture.value);
  assert.ok(cloudExecution.some(f => f.message === "occurrence.request" && f.expect === "reject"));
  assert.ok(deviceService.some(f => f.message === "devices.list.request" && f.expect === "reject"));
});

// ── The controller route ────────────────────────────────────────────────────────────
const controller = "17500000-0000-4000-8000-000000000001";
const executor = "2f4e6d8c-0b1a-4c3e-9d5f-7a6b8c9d0e14";
const issuer = "https://auth.test/";
function controllerFixture(options: { answer?: unknown; reader?: boolean; allowed?: boolean } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const mas: MasAuthority = { introspect: async () => null, agentUser: async () => ({ id: "", matrixUser: "" }), userStatus: async () => "active",
    session: async () => null };
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (name === "cloud_controller_mas_binding") return options.reader
      ? { issuer, kind: "owner_reader", ownerPrincipal: binding.ownerPrincipal, agentPrincipal: null, masUser: "HUMAN", ownerMasUser: "HUMAN", deviceId: "COMPANION" }
      : { issuer, ownerPrincipal: binding.ownerPrincipal, agentPrincipal: binding.agentPrincipal, masUser: "AGENT", ownerMasUser: "HUMAN", userId: "@agent:test", deviceId: "DEVICE" };
    return options.answer;
  };
  const handle = matrixCloudController({ issuer }, mas, rpc, () => true, principal => options.allowed !== false && principal === binding.ownerPrincipal,
    { env: { ATUM_STORE_CLOUD_DELIVERY: "true" } });
  const call = (path: string, body: unknown) => handle(new Request(`https://api.test/api/matrix/v1/cloud/controller/${path}`, { method: "POST",
    headers: { authorization: `Bearer ${"c".repeat(43)}`, "x-atum-controller": controller, "content-type": "application/json" }, body: JSON.stringify(body) }), path.split("/"));
  return { calls, call };
}
const fixture = (file: string) => agentHome.find(f => f.file.endsWith(file))!.value as Record<string, unknown>;

test("controller list_native accepts optional registry lastSeenAt through the route", async () => {
  const original = deviceService.find(f => f.message === "devices.list.response" && f.expect === "accept")!.value as { deviceServices: Record<string, unknown>[] };
  assert.ok(original.deviceServices.length > 0);
  for (const lastSeenAt of [null, 1795000000000]) {
    const answer = { deviceServices: original.deviceServices.map(row => ({ ...row, lastSeenAt })) };
    const f = controllerFixture({ answer });
    const response = await f.call("devices", { executorId: executor, operation: "list_native" });
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), answer);
    assert.ok(f.calls.some(c => c.name === "cloud_controller_devices_list_native"));
    refused(() => devicesOperationResult({ deviceServices: answer.deviceServices.map(row => ({ ...row, lastSeenAt: "bad" })) }, "list_native"), 503);
  }
});

test("an agent operation reaches SQL only with its exact input and returns DA's exact answer", async () => {
  const f = controllerFixture({ answer: fixture("enqueue.response.json") });
  const response = await f.call("agent", fixture("enqueue-matrix.request.json"));
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), fixture("enqueue.response.json"));
  const sql = f.calls.find(c => c.name === "cloud_controller_agent")!;
  assert.deepEqual(Object.keys(sql.args).sort(), ["p_controller", "p_credential_digest", "p_executor", "p_input"]);
  assert.equal(sql.args.p_executor, executor);
  assert.deepEqual(sql.args.p_input, fixture("enqueue-matrix.request.json"));
  assert.match(String(sql.args.p_credential_digest), /^[0-9a-f]{64}$/u, "only the credential's digest reaches SQL");
});

test("a malformed agent operation never reaches the participant check or SQL", async () => {
  for (const body of [fixture("enqueue-names-agent.request.json"), fixture("commit-skips-generation.request.json"), { ...fixture("take.request.json"), leaseToken: 7 }]) {
    const f = controllerFixture({ answer: {} });
    assert.equal((await f.call("agent", body)).status, 400);
    assert.deepEqual(f.calls, []);
  }
});

test("S3 keys are pinned to the binding's owner and agent", async () => {
  const commit = fixture("commit.request.json");
  const other = "9b2d4e6f-8a1c-4b3d-8e5f-7a9b1c3d5e7f";
  const foreign = { ...commit, outbox: { ...(commit.outbox as object), bodyKey: `v1/${other}/${binding.agentPrincipal}/outbox/5f6a7b8c-9d0e-4f1a-9b2c-4d5e6f7a8b9c` } };
  const f = controllerFixture({ answer: fixture("commit.response.json") });
  assert.equal((await f.call("agent", foreign)).status, 400);
  assert.ok(!f.calls.some(c => c.name === "cloud_controller_agent"));
  assert.equal((await f.call("agent", commit)).status, 200);
});

test("the owner allowlist and the executor kind gate every S1 resource after the binding", async () => {
  const closed = controllerFixture({ answer: fixture("home.response.json"), allowed: false });
  assert.equal((await closed.call("agent", fixture("home.request.json"))).status, 403);
  assert.deepEqual(closed.calls.map(c => c.name), ["cloud_controller_mas_binding"]);
  const reader = controllerFixture({ answer: fixture("home.response.json"), reader: true });
  assert.equal((await reader.call("agent", fixture("home.request.json"))).status, 403);
  assert.ok(!reader.calls.some(c => c.name === "cloud_controller_agent"));
  const lease = controllerFixture({ answer: { held: false }, allowed: false });
  assert.equal((await lease.call("lease", { executorId: executor, protocol: 3, operation: "release", leaseToken: binding.agentPrincipal })).status, 403,
    "the allowlist also closes the existing controller resources");
});

test("a malformed authority answer is 503, never forwarded", async () => {
  const f = controllerFixture({ answer: { seq: 17, state: "queued", duplicate: false, ownerPrincipal: binding.ownerPrincipal } });
  assert.equal((await f.call("agent", fixture("enqueue-matrix.request.json"))).status, 503);
});

// A dispatched occurrence answer carries the grants/budget DA returns on a dispatch. The pack's own 1.7/1.8 dispatch fixtures supply them, so the
// Shell's shape is tested against the contract rather than a copy of it (2026-10-20: the shape lagged 1.7 and every routine with a model grant failed).
const dispatchGrants = (pack: "v1.7" | "v1.8", file: string) =>
  JSON.parse(readFileSync(new URL(`../../../../spec/cloud-execution/${pack}/fixtures/${file}`, import.meta.url), "utf8")) as
    { grants: { model: Record<string, unknown> }; budget: Record<string, unknown> };
const dispatchedOccurrence = (pack: "v1.7" | "v1.8", file: string) => {
  const { grants, budget } = dispatchGrants(pack, file);
  const missed = cloudExecution.find(f => f.message === "occurrence.response")!.value as Record<string, unknown>;
  const { skipReason: _skipReason, ...occurrence } = missed;
  return { ...occurrence, state: "dispatched", grants, budget };
};

test("an occurrence dispatch answer with the contract's managed-model grant is accepted", () => {
  for (const [pack, file] of [["v1.7", "managed-dispatch-default.response.json"], ["v1.7", "managed-dispatch-gemini.response.json"],
    ["v1.8", "google-dispatch-eligible.response.json"], ["v1.8", "google-dispatch-latched.response.json"],
    ["v1.8", "google-dispatch-managed-alias.response.json"]] as const) {
    const answer = dispatchedOccurrence(pack, file);
    assert.deepEqual(occurrenceOperationResult(answer), answer, `${pack}/${file}`);
  }
  const legacy = dispatchedOccurrence("v1.7", "managed-dispatch-default.response.json");
  const bare = { ...legacy, grants: { model: Object.fromEntries(["token", "expiresAt", "aliases", "ceilingMicroProtons", "funding"].map(k => [k, legacy.grants.model[k]])) } };
  assert.deepEqual(occurrenceOperationResult(bare), bare, "the pre-1.7 five-key model grant stays valid");
});

test("an occurrence model grant with a key the contract does not define is still refused", () => {
  const answer = dispatchedOccurrence("v1.7", "managed-dispatch-default.response.json");
  occurrenceOperationResult(answer);
  refused(() => occurrenceOperationResult({ ...answer, grants: { model: { ...answer.grants.model, surprise: 1 } } }), 503);
  refused(() => occurrenceOperationResult({ ...answer, grants: { model: { ...answer.grants.model, maxTurnMicroProtons: "10" } } }), 503);
  const google = dispatchedOccurrence("v1.8", "google-dispatch-latched.response.json");
  refused(() => occurrenceOperationResult({ ...google, grants: { model: { ...google.grants.model, googlePolicy: "other" } } }), 503);
});

test("devices and occurrences go to their own SQL capability", async () => {
  const devices = controllerFixture({ answer: deviceService.find(f => f.message === "devices.list.response")!.value });
  assert.equal((await devices.call("devices", deviceService.find(f => f.message === "devices.list.request" && f.expect === "accept")!.value)).status, 200);
  assert.ok(devices.calls.some(c => c.name === "cloud_controller_devices"));
  const missed = cloudExecution.find(f => f.message === "occurrence.response")!.value;
  const occurrences = controllerFixture({ answer: missed });
  const claim = cloudExecution.find(f => f.message === "occurrence.request" && f.expect === "accept")!.value as Record<string, unknown>;
  const response = await occurrences.call("occurrences", { ...claim, executorId: executor });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), missed);
  assert.ok(occurrences.calls.some(c => c.name === "cloud_controller_occurrence"));
  assert.equal((await occurrences.call("executors/x/agent", fixture("home.request.json"))).status, 400, "S1 resources are top-level only");
});

test("workspace-transaction operations require their own exact task binding", async () => {
  const f = controllerFixture({ answer: {} });
  assert.equal((await f.call(`executors/${executor}/files`, { operation: "ws_manifest", invocationId: binding.agentPrincipal })).status, 400);
  assert.deepEqual(f.calls, []);
});

for (const fixture of (() => {
  const root = new URL("../../../../spec/agent-home/v1.1/", import.meta.url);
  const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { fixtures: Fixture[] };
  return contract.fixtures.filter(f => f.message && /agent\.(?:take|abandon|outbox)\.(?:request|response)/u.test(f.message))
    .map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) }));
})()) {
  test(`1.1 ${fixture.file}`, () => {
    const run = () => fixture.message!.endsWith("request") ? agentOperationInput(fixture.value, binding)
      : agentOperationResult(fixture.message!.split(".")[1]!, fixture.value);
    if (fixture.expect === "accept") assert.deepEqual(run(), fixture.value);
    else assert.throws(run);
  });
}

// ── atum.agent-home/1.6: successor requeue/resume envelope (migration 0257) ──────────
const pack16 = (() => {
  const root = new URL("../../../../spec/agent-home/v1.6/", import.meta.url);
  const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { fixtures: Fixture[] };
  return contract.fixtures.filter(f => f.message).map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) as unknown }));
})();
const pack15 = (() => {
  const root = new URL("../../../../spec/agent-home/v1.5/", import.meta.url);
  const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as { fixtures: Fixture[] };
  return contract.fixtures.filter(f => f.message).map(f => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) as unknown }));
})();
const requeueRequest = () => pack16.find(f => f.file.endsWith("fixtures/requeue.request.json"))!.value as Record<string, unknown>;

test("agent-home/1.5 home responses use the widened 2 GiB boundary", () => {
  for (const fixture of pack15.filter(f => /home-(?:over-)?2-gib[.]response[.]json$/u.test(f.file))) {
    if (fixture.expect === "accept") assert.deepEqual(agentOperationResult("home", fixture.value), fixture.value, fixture.file);
    else refused(() => agentOperationResult("home", fixture.value), 503);
  }
});

test("every requeue fixture of the 1.6 successor pack is accepted or refused exactly as the pack says", () => {
  const requests = pack16.filter(f => f.message === "agent.requeue.request");
  assert.ok(requests.filter(f => f.expect === "accept").length >= 3 && requests.filter(f => f.expect === "reject").length >= 8);
  for (const f of requests) {
    if (f.expect === "accept") assert.deepEqual(agentOperationInput(f.value, binding), f.value, f.file);
    else refused(() => agentOperationInput(f.value, binding), 400);
  }
  const responses = pack16.filter(f => f.message === "agent.requeue.response");
  assert.ok(responses.some(f => f.expect === "accept") && responses.some(f => f.expect === "reject"));
  for (const f of responses) {
    if (f.expect === "accept") assert.deepEqual(agentOperationResult("requeue", f.value), f.value, f.file);
    else refused(() => agentOperationResult("requeue", f.value), 503);
  }
});

test("resume facts are the pack's shape wherever DA reports them (an occurrence's responses)", () => {
  const occurrence = cloudExecution.find(f => f.message === "occurrence.response")!.value as Record<string, unknown>;
  const facts = pack16.filter(f => f.message === "resume.facts");
  assert.ok(facts.some(f => f.expect === "accept") && facts.some(f => f.expect === "reject"));
  for (const f of facts) {
    const answer = { ...occurrence, resume: f.value };
    if (f.expect === "accept") assert.deepEqual(occurrenceOperationResult(answer), answer, f.file);
    else refused(() => occurrenceOperationResult(answer), 503);
  }
  assert.deepEqual(occurrenceOperationResult(occurrence), occurrence, "an occurrence that was never put back has no resume key");
});

test("a requeue reaches SQL with exactly its input and DA's answer comes back exactly", async () => {
  const answer = { seq: requeueRequest().seq, state: "queued", attempt: 1 };
  const f = controllerFixture({ answer });
  const response = await f.call("agent", requeueRequest());
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), answer);
  const sql = f.calls.find(c => c.name === "cloud_controller_agent")!;
  assert.deepEqual(sql.args.p_input, requeueRequest());
  assert.equal(sql.args.p_executor, executor);
  for (const wrong of [{ ...answer, attempt: 101 }, { ...answer, state: "taken" }, { ...answer, leaseToken: "x" }, { seq: answer.seq, state: "queued" }]) {
    assert.equal((await controllerFixture({ answer: wrong }).call("agent", requeueRequest())).status, 503, JSON.stringify(wrong));
  }
});

test("a malformed requeue never reaches SQL", async () => {
  const request = requeueRequest();
  for (const body of [{ ...request, tools: Array.from({ length: 13 }, (_, i) => `t${i}`) }, { ...request, tools: ["rm -rf /"] }, { ...request, effect: "other" },
      { ...request, occurrenceId: request.invocationId }, { ...request, agentPrincipal: binding.agentPrincipal }, { ...request, text: "hello" },
      Object.fromEntries(Object.entries(request).filter(([key]) => key !== "leaseGeneration"))]) {
    const f = controllerFixture({ answer: {} });
    assert.equal((await f.call("agent", body)).status, 400, JSON.stringify(body));
    assert.deepEqual(f.calls, []);
  }
});

test("requeue is answered with the pack's refusals, and an older database's refusal is the same 400 any malformed request gets", () => {
  const sql = (code: string, message: string, details: string) => cloudRpcError({ code, message, details });
  assert.equal(sql("P0001", "matrix_denied", "stale_term")?.status, 403, "not the agent's current lease");
  assert.equal(sql("PT409", "matrix_conflict", "wrong_state")?.status, 409, "an ineligible requeue, the owner's Stop, a finished turn");
  assert.equal(sql("PT409", "matrix_conflict", "not_taken")?.status, 409, "an item that is queued");
  assert.equal(sql("P0001", "cloud_request_conflict", "")?.status, 409, "a model call in flight settles first");
  const old = sql("P0001", "matrix_invalid", "invalid");
  assert.ok(old instanceof CloudAuthorityError && old.status === 400 && old.reason === "invalid", "a database without requeue answers invalid");
});

test("the invocations route returns a put-back message's resume facts on recover, untouched", async () => {
  const recovered = { state: "claimed", invocationId: binding.agentPrincipal, expiresAt: Date.now(), resume: { attempt: 1, effect: "read_only", tools: ["read_file"] } };
  const f = controllerFixture({ answer: recovered });
  const response = await f.call("invocations", { operation: "recover", executorId: executor, protocol: 3, roomId: "!r:test", eventId: "$e", requestHash: "a".repeat(64) });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), recovered);
});

// ── Muse review (2026-10-18): `resume` is validated on every invocations answer, not only on an occurrence's ─────────────
const invocationAnswer = { state: "claimed", invocationId: binding.agentPrincipal, expiresAt: 1_760_000_000_000 };
const invocationRequests: Record<string, Record<string, unknown>> = {
  recover: { operation: "recover", executorId: executor, protocol: 3, roomId: "!r:test", eventId: "$e", requestHash: "a".repeat(64) },
  complete: { operation: "complete", executorId: executor, protocol: 3, roomId: "!r:test", eventId: "$e", requestHash: "a".repeat(64), senderDevice: "PHONE4TQ2N",
    admission: "automatic", leaseToken: binding.agentPrincipal, invocationId: binding.agentPrincipal, outcome: "answered", usage: { computeSeconds: 3 } },
  published: { operation: "published", executorId: executor, protocol: 3, roomId: "!r:test", eventId: "$e", requestHash: "a".repeat(64), senderDevice: "PHONE4TQ2N",
    admission: "automatic", invocationId: binding.agentPrincipal, publishedEvent: "$published" },
};

test("resume facts on an invocations answer are the pack's shape, as on an occurrence's", () => {
  const facts = pack16.filter(f => f.message === "resume.facts");
  assert.ok(facts.some(f => f.expect === "accept") && facts.some(f => f.expect === "reject"));
  for (const f of facts) {
    const answer = { ...invocationAnswer, resume: f.value };
    if (f.expect === "accept") assert.deepEqual(invocationOperationResult(answer), answer, f.file);
    else refused(() => invocationOperationResult(answer), 503);
  }
  assert.deepEqual(invocationOperationResult(invocationAnswer), invocationAnswer, "a message that was never put back has no resume key");
  for (const bad of [null, "resume", [], 1, {}, { attempt: 1, effect: "none" }, { attempt: 0, effect: "none", tools: [] }, { attempt: 1, effect: "none", tools: Array.from({ length: 13 }, (_, i) => `t${i}`) },
      { attempt: 1, effect: "none", tools: [7] }, { attempt: 1, effect: "none", tools: [], text: "the owner's words" }])
    refused(() => invocationOperationResult({ ...invocationAnswer, resume: bad }), 503);
  // Other keys of the participant function's answer are not this validator's business: they are forwarded as they are.
  const rich = { ...invocationAnswer, capability: "cloud-hermes-turn", transactionId: binding.agentPrincipal, outcome: "answered", resume: { attempt: 1, effect: "none", tools: [] } };
  assert.deepEqual(invocationOperationResult(rich), rich);
});

test("the invocations route answers 503, never forwards, a malformed resume (recover, complete, published), and the same 503 as an occurrence", async () => {
  const malformed = { attempt: 101, effect: "none", tools: [] };
  const occurrence = cloudExecution.find(f => f.message === "occurrence.response")!.value as Record<string, unknown>;
  const claim = cloudExecution.find(f => f.message === "occurrence.request" && f.expect === "accept")!.value as Record<string, unknown>;
  const reference = await controllerFixture({ answer: { ...occurrence, resume: malformed } }).call("occurrences", { ...claim, executorId: executor });
  assert.equal(reference.status, 503);
  for (const [operation, request] of Object.entries(invocationRequests)) {
    const bad = await controllerFixture({ answer: { ...invocationAnswer, resume: malformed } }).call("invocations", request);
    assert.equal(bad.status, 503, operation);
    assert.equal(await bad.text(), await reference.clone().text(), `${operation}: the same 503 body an occurrence gets`);
    const facts = { attempt: 2, effect: "side_effect_possible", tools: ["write_file"] };
    const good = await controllerFixture({ answer: { ...invocationAnswer, resume: facts } }).call("invocations", request);
    assert.equal(good.status, 200, operation);
    assert.deepEqual(await good.json(), { ...invocationAnswer, resume: facts }, operation);
    const plain = await controllerFixture({ answer: invocationAnswer }).call("invocations", request);
    assert.equal(plain.status, 200, `${operation}: no resume key is fine`);
  }
});

// atum.agent-home/1.8: the strict silent commit form, through the same validator the route uses.
test("the 1.8 silent commit is accepted, and every other shape of it is refused", () => {
  const root = new URL("../../../../spec/agent-home/v1.8/fixtures/", import.meta.url);
  const read = (name: string) => JSON.parse(readFileSync(new URL(name, root), "utf8")) as Record<string, unknown>;
  const silent = read("commit-occurrence-silent.request.json");
  assert.deepEqual(agentOperationInput(silent, binding), silent);
  const { home: _home, ...withoutHome } = silent;
  assert.deepEqual(agentOperationInput(withoutHome, binding), withoutHome);
  const delivered = read("commit.request.json");
  const { invocationId: _invocationId, ...deliveredWithoutInvocation } = delivered;
  const deliveredOccurrence = { ...deliveredWithoutInvocation, occurrenceId: silent.occurrenceId };
  for (const [name, body] of Object.entries({
    "silent + outbox": read("commit-occurrence-silent-with-outbox.request.json"),
    "silent + invocationId": { ...silent, invocationId: "5f6a7b8c-9d0e-4f1a-9b2c-4d5e6f7a8b9c" },
    "silent, stopped": read("commit-occurrence-silent-stopped.request.json"),
    "silent, failed": { ...silent, outcome: "failed" },
    "silent, uncertain": { ...silent, outcome: "uncertain" },
    "silent turn": read("commit-turn-silent.request.json"),
    "silent with another delivery value": { ...silent, delivery: "delivered" },
    "delivered invocation + delivery": { ...delivered, delivery: "silent" },
    "delivered occurrence + delivery": { ...deliveredOccurrence, delivery: "silent" },
  })) refused(() => agentOperationInput(body, binding), 400), void name;
  assert.deepEqual(agentOperationInput(delivered, binding), delivered, "the delivered form is unchanged");
});

test("a 1.8 silent commit reaches SQL unchanged and a silent commit with an outbox never does", async () => {
  const root = new URL("../../../../spec/agent-home/v1.8/fixtures/", import.meta.url);
  const read = (name: string) => JSON.parse(readFileSync(new URL(name, root), "utf8")) as Record<string, unknown>;
  const f = controllerFixture({ answer: fixture("commit.response.json") });
  const silent = read("commit-occurrence-silent.request.json");
  assert.equal((await f.call("agent", silent)).status, 200);
  assert.deepEqual(f.calls.find(c => c.name === "cloud_controller_agent")!.args.p_input, silent);
  const bad = controllerFixture({ answer: {} });
  assert.equal((await bad.call("agent", read("commit-occurrence-silent-with-outbox.request.json"))).status, 400);
  assert.deepEqual(bad.calls, []);
});

test("roundup coverage and superseded survive the occurrence response validator only", () => {
  const coverage=JSON.parse(readFileSync(new URL("../../../../spec/weekly-roundup/v1/fixtures/coverage.json",import.meta.url),"utf8"));
  const base=cloudExecution.find(f => f.file.endsWith("occurrence-skipped-missed.response.json"))?.value as Record<string,unknown>;
  assert.ok(base);
  assert.deepEqual(occurrenceOperationResult({...base,coverage}),{...base,coverage});
  assert.deepEqual(occurrenceOperationResult({...base,state:"skipped",skipReason:"superseded"}),{...base,state:"skipped",skipReason:"superseded"});
  refused(() => occurrenceOperationResult({...base,coverage:{...coverage,sinceMs:coverage.throughMs}}),503);
});

test("platform run ceiling is additive, positive and optional in dispatch budgets", () => {
  const fixture=cloudExecution.find(f => f.file.endsWith("occurrence-skipped-missed.response.json"))?.value as Record<string,unknown>;
  assert.ok(fixture);
  const budget={reservationId:fixture.occurrenceId,funding:"trial",ceilingMicroProtons:1000,computeSeconds:60,firstAdmission:true};
  const capped={...fixture,budget:{...budget,runTokenBudget:{inputTokens:300000,outputTokens:12000}}};
  assert.deepEqual(occurrenceOperationResult(capped),capped);
  assert.deepEqual(occurrenceOperationResult(fixture),fixture);
  refused(() => occurrenceOperationResult({...capped,budget:{...budget,runTokenBudget:{inputTokens:0,outputTokens:12000}}}),503);
});

// 1.6 supersedes only the attempt bound; every malformed successor fixture still fails.
test("1.6 retained attempt 3 and maximum attempt 100 traverse requeue and invocation HTTP responses", async () => {
  for (const attempt of [3, 100]) {
    const queued = { seq: requeueRequest().seq, state: "queued", attempt };
    const putBack = await controllerFixture({ answer: queued }).call("agent", requeueRequest());
    assert.equal(putBack.status, 200);
    assert.deepEqual(await putBack.json(), queued);
    for (const operation of ["claim", ...Object.keys(invocationRequests)]) {
      const input = invocationRequests[operation] ?? { ...invocationRequests.recover, operation };
      const answer = { ...invocationAnswer, resume: { attempt, effect: "none", tools: [] } };
      const response = await controllerFixture({ answer }).call("invocations", input);
      assert.equal(response.status, 200, `${operation}/${attempt}`);
      assert.deepEqual(await response.json(), answer);
    }
  }
  for (const attempt of [0, -1, 1.5, 101]) {
    refused(() => agentOperationResult("requeue", { seq: 1, state: "queued", attempt }), 503);
    refused(() => invocationOperationResult({ ...invocationAnswer, resume: { attempt, effect: "none", tools: [] } }), 503);
  }
});

test("Read A contactFacts routes through POST /cloud/controller/agent and refuses note or malformed payloads", async () => {
  const req = {
    executorId: executor,
    operation: "contactFacts",
    seq: 7,
    leaseToken: "7c9e6679-7425-40de-944b-e07fc1f90ae7",
    invocationId: "7c9e6679-7425-40de-944b-e07fc1f90ae8",
    roomId: "!private:authority.test",
    eventId: "$owner-turn-1",
  };
  const answer = {
    schemaVersion: 1,
    bookRevision: 2,
    contacts: [
      { matrixUser: "@binh:authority.test", alias: "Bình", relationship: "SENTINEL-PRIVATE-FRIEND", revision: 1 },
    ],
  };
  assert.deepEqual(agentOperationInput(req, binding), req);
  assert.deepEqual(agentOperationResult("contactFacts", answer), answer);

  // Extra/missing fields fail 400 invalid before SQL.
  refused(() => agentOperationInput({ ...req, extra: 1 }, binding), 400);
  refused(() => agentOperationInput({ ...req, roomId: "not-a-room" }, binding), 400);
  // Any `note` field returned by SQL is refused at the Shell edge with 503 response_invalid.
  refused(() => agentOperationResult("contactFacts", {
    schemaVersion: 1,
    bookRevision: 2,
    contacts: [
      { matrixUser: "@binh:authority.test", alias: "Bình", relationship: "friend", note: "secret", revision: 1 },
    ],
  }), 503);

  const f = controllerFixture({ answer });
  const response = await f.call("agent", req);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), answer);
  const sql = f.calls.find(c => c.name === "cloud_controller_agent")!;
  assert.deepEqual(sql.args.p_input, req);

  // owner_reader binding cannot call contactFacts.
  const reader = controllerFixture({ reader: true, answer });
  assert.equal((await reader.call("agent", req)).status, 403);
  assert.ok(!reader.calls.some(c => c.name === "cloud_controller_agent"));
});
