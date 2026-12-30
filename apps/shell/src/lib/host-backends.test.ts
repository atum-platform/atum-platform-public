import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { test } from "node:test";
import { authenticateSupervisor } from "./connection-mint.ts";
import { BoundaryError, bridgeHeader, bridgeVersion } from "./connection-device-flow.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";
import { googleConnectionAuthority, sealGoogleCredential, GOOGLE_SCOPES } from "./google-connection-authority.ts";
import { hostGoogle } from "./host-google.ts";
import { hostFiles } from "./host-files.ts";
import { hostProfiles } from "./host-profiles.ts";
import { hostDiscovery } from "./host-discovery.ts";
import { domainRpcError } from "./domain-rpc-error.ts";

const owner = "47300000-0000-4000-8000-000000000001";
const agent = "47300000-0000-4000-8000-000000000002";
const computer = "47300000-0000-4000-8000-000000000003";
const incarnation = "47300000-0000-4000-8000-000000000004";
const issuer = "https://mas.test/";
const runtime = "synthetic-runtime";
const processId = "a".repeat(64);
const grant = "47300000-0000-4000-8000-0000000000a1";
const task = "47300000-0000-4000-8000-0000000000a2";
const binding = { owner, agent, computer, incarnation, generation: 1, audience: "owner", runtime: "hermes", state: "active", desired: "running" };
const identity = { ...binding, issuer, ownerMasUser: "OWNER", masUser: "AGENT" };

function fixture() {
  const state = { binding: { ...binding }, identity: { ...identity }, revoked: false, allowed: true, ownerStatus: "active", agentStatus: "active" };
  const authenticate = authenticateSupervisor({
    enrollments: async () => state.allowed ? [{ computer, incarnation, owners: [owner],
      digest: createHash("sha256").update("synthetic-host-secret").digest("hex") }] : [],
    checkRuntime: async credential => { assert.equal(credential, runtime); if (state.revoked) throw new BoundaryError(403); return state.binding; },
  });
  const mas = { userStatus: async ({ masUser }: { masUser: string }) => (masUser === "OWNER" ? state.ownerStatus : state.agentStatus) as "active" };
  return { state, authenticate, mas };
}
function post(path: string, body: unknown, headers: Record<string, string> = {}, query = "") {
  return new Request(`https://shell.test/api/matrix/v1/cloud/host/${path}${query}`, { method: "POST",
    headers: { [bridgeHeader]: bridgeVersion, authorization: "Bearer synthetic-host-secret", "x-atum-computer": computer,
      "x-atum-incarnation": incarnation, "x-atum-runtime-credential": runtime, "content-type": "application/json", ...headers },
    body: JSON.stringify(body) });
}
const envelope = (extra: Record<string, unknown> = {}) => ({ owner, agent, generation: 1, operationId: "operation-one", processCredentialId: processId, ...extra });
const HEADER_REFUSALS: Array<Record<string, string>> = [{ authorization: "Bearer synthetic-process" }, { "x-atum-runtime-credential": "" },
  { origin: "https://evil.test" }, { cookie: "session=owner" }, { "x-atum-principal": owner }, { "x-atum-controller": owner }];
const BODY_REFUSALS = (body: Record<string, unknown>): Array<Record<string, unknown>> => [{ ...body, owner: agent }, { ...body, agent: owner },
  { ...body, generation: 0 }, { ...body, generation: 2 }, { ...body, extra: "ignored?" }, { ...body, processCredentialId: "not-a-digest" },
  { ...body, operationId: "" }];
const without = (body: Record<string, unknown>, key: string) => { const copy = { ...body }; delete copy[key]; return copy; };

// ── Google ──────────────────────────────────────────────────────────────────────────────
test("google: the bearer's owner and agent mint through hostToken; the answer is released only to the same host and process", async () => {
  const f = fixture(); const calls: string[] = [];
  const handle = hostGoogle({ authenticateSupervisor: f.authenticate, hostToken: async credential => {
    assert.equal(credential, runtime); calls.push("mint"); return { profile: "atum.google-connection/1", state: "active", accessToken: "A".repeat(40), expiresAt: 1 }; } });
  const response = await handle(post("google-token", envelope()));
  assert.equal(response.status, 200);
  assert.equal(response.headers.get(bridgeHeader), bridgeVersion);
  assert.equal(((await response.json()) as { accessToken: string }).accessToken, "A".repeat(40));
  assert.deepEqual(calls, ["mint"]);
  const revoking = hostGoogle({ authenticateSupervisor: f.authenticate, hostToken: async () => { f.state.revoked = true;
    return { accessToken: "B".repeat(40) }; } });
  const refused = await revoking(post("google-token", envelope()));
  assert.equal(refused.status, 403);
  assert.deepEqual(await refused.json(), { state: "refused" });
});

test("google: header, body, enrollment and identity refusals never reach the mint", async () => {
  for (const headers of HEADER_REFUSALS) {
    const f = fixture(); let minted = 0;
    const handle = hostGoogle({ authenticateSupervisor: f.authenticate, hostToken: async () => { minted++; return { accessToken: "x" }; } });
    assert.ok([401, 403].includes((await handle(post("google-token", envelope(), headers))).status));
    assert.equal(minted, 0);
  }
  for (const body of [...BODY_REFUSALS(envelope()), without(envelope(), "operationId"), without(envelope(), "processCredentialId")]) {
    const f = fixture(); let minted = 0;
    const handle = hostGoogle({ authenticateSupervisor: f.authenticate, hostToken: async () => { minted++; return { accessToken: "x" }; } });
    assert.ok([400, 403].includes((await handle(post("google-token", body))).status), JSON.stringify(body));
    assert.equal(minted, 0);
  }
  for (const arrange of [(f: ReturnType<typeof fixture>) => { f.state.revoked = true; }, (f: ReturnType<typeof fixture>) => { f.state.allowed = false; },
    (f: ReturnType<typeof fixture>) => { f.state.binding.runtime = "controller"; }, (f: ReturnType<typeof fixture>) => { f.state.binding.audience = "company"; }]) {
    const f = fixture(); arrange(f); let minted = 0;
    const handle = hostGoogle({ authenticateSupervisor: f.authenticate, hostToken: async () => { minted++; return { accessToken: "x" }; } });
    assert.equal((await handle(post("google-token", envelope()))).status, 403);
    assert.equal(minted, 0);
  }
  const f = fixture(); const handle = hostGoogle({ authenticateSupervisor: f.authenticate, hostToken: async () => ({ accessToken: "x" }) });
  assert.equal((await handle(post("google-token", envelope(), {}, "?owner=foreign"))).status, 400);
  assert.equal((await handle(post("google-token", envelope(), { [bridgeHeader]: "wrong" }))).status, 409);
  assert.equal((await handle(post("google-token", envelope(), { "content-type": "text/plain" }))).status, 400);
});

test("google: a refusal from SQL (eligibility, google_data, source gate, no connection) is a bare refusal with no token", async () => {
  for (const status of [403, 503] as const) {
    const f = fixture();
    const handle = hostGoogle({ authenticateSupervisor: f.authenticate, hostToken: async () => { throw new CloudAuthorityError(status, status === 403 ? "not_eligible" : "unavailable"); } });
    const response = await handle(post("google-token", envelope()));
    assert.equal(response.status, status);
    assert.deepEqual(await response.json(), { state: status === 403 ? "refused" : "unavailable" });
  }
  const rateLimited = fixture();
  const handleRateLimited = hostGoogle({
    authenticateSupervisor: rateLimited.authenticate,
    hostToken: async () => { throw new CloudAuthorityError(503, "provider_unavailable", undefined, undefined, undefined, 27); },
  });
  const rlResponse = await handleRateLimited(post("google-token", envelope()));
  assert.equal(rlResponse.status, 503);
  assert.equal(rlResponse.headers.get("retry-after"), "27");
  assert.deepEqual(await rlResponse.json(), { state: "unavailable" });
});

test("google hostToken: prepare and confirm carry only the bearer; the refresh token reaches Google and nothing else", async () => {
  const key = randomBytes(32);
  const env = { ATUM_MATRIX_GOOGLE_ENABLED: "true", ATUM_GOOGLE_WEB_CLIENT_ID: "client", ATUM_GOOGLE_WEB_CLIENT_SECRET: "secret",
    ATUM_GOOGLE_REDIRECT_URI: "https://shell.test/api/matrix/v1/google/callback", GOOGLE_GRANT_SEALING_KEY: key.toString("base64url") };
  const sealed = sealGoogleCredential("refresh-token-plaintext", key, "refresh", owner, undefined);
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  let confirmed = true;
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "agent_runtime_google_prepare") return { ownerPrincipal: owner, agentPrincipal: agent, revision: 4, refreshCiphertext: sealed,
      keyVersion: 1, scopes: [...GOOGLE_SCOPES], latchedAt: 0 };
    if (name === "agent_runtime_google_confirm") return confirmed;
    throw new Error("unexpected " + name);
  };
  const sent: string[] = [];
  const fetchImpl = (async (_url: unknown, init: RequestInit) => { sent.push(String(init.body));
    return Response.json({ access_token: "g".repeat(40), token_type: "Bearer", expires_in: 3000, scope: GOOGLE_SCOPES.join(" ") }); }) as typeof fetch;
  const authority = googleConnectionAuthority(rpc, { env: () => env, fetchImpl, now: () => 1_000_000 });
  const token = await authority.hostToken(runtime);
  assert.deepEqual(calls.map(call => call.name), ["agent_runtime_google_prepare", "agent_runtime_google_confirm"]);
  assert.deepEqual(calls[0]!.args, { p_credential: runtime });
  assert.deepEqual(calls[1]!.args, { p_credential: runtime, p_revision: 4 });
  assert.ok(sent[0]!.includes("refresh_token=refresh-token-plaintext"));
  assert.equal(token.accessToken, "g".repeat(40));
  assert.ok(!JSON.stringify(token).includes("refresh"));
  // Eligibility or the gate changed while Google answered: the access token is dropped.
  confirmed = false;
  await assert.rejects(authority.hostToken(runtime), (error: unknown) => error instanceof CloudAuthorityError && error.status === 403);
  // The provider flag closes the mint before SQL is asked anything.
  calls.length = 0;
  await assert.rejects(googleConnectionAuthority(rpc, { env: () => ({}), fetchImpl }).hostToken(runtime), CloudAuthorityError);
  assert.deepEqual(calls, []);
});

// ── Files ───────────────────────────────────────────────────────────────────────────────
const taskBase = { executorId: agent, grantId: grant, taskId: task };
const resource = { storage: "storage", space: "personal", opaque: "ws-node" };
const FILE_FORMS: Array<Record<string, unknown>> = [
  { executorId: agent, operation: "ws_grant" },
  { ...taskBase, operation: "ws_manifest" },
  { ...taskBase, operation: "ws_abandon" },
  { ...taskBase, operation: "ws_read", resource, etag: "\"e1\"" },
  { ...taskBase, operation: "ws_stage", artifactId: task, sha256: "b".repeat(64), size: 10 },
  { ...taskBase, operation: "ws_commit", inputManifestHash: "c".repeat(64), dependencies: [],
    placements: [{ path: "brief.md", mode: "create", baseEtag: null, artifactId: task, sha256: "b".repeat(64) }] },
  { ...taskBase, operation: "ws_place", step: "activate", resource },
  { ...taskBase, operation: "ws_place", step: "guard", admissionId: task },
  { ...taskBase, operation: "ws_place", step: "finish", admissionId: task, result: { result: "committed", dependencyCheck: { at: 1, changed: [] },
    outputs: [{ path: "brief.md", state: "placed", placed: { resource, etag: "\"e2\"" }, siblingPath: null }] } },
  { ...taskBase, operation: "ws_place", step: "record", recordSha256: "d".repeat(64),
    summary: { result: "committed", inputManifestHash: "c".repeat(64), outputs: [{ path: "brief.md", state: "placed" }] } },
];
function filesFixture(answer: unknown = { state: "active", authorization: {} }) {
  const f = fixture(); const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const rpc: Rpc = async (name, args) => { calls.push({ name, args }); if (f.state.revoked) throw new MatrixAuthorityError(403); return answer; };
  return { f, calls, handle: hostFiles({ authenticateSupervisor: f.authenticate, rpc }) };
}

test("files: every ws_* step in the host form reaches SQL with the bearer and the exact body", async () => {
  for (const form of FILE_FORMS) {
    const { calls, handle } = filesFixture();
    const body = { ...envelope(), ...form };
    const response = await handle(post("files", body));
    assert.equal(response.status, 200, JSON.stringify(form).slice(0, 60));
    assert.deepEqual(calls, [{ name: "agent_runtime_file_operation", args: { p_credential: runtime, p_input: body } }]);
  }
});

test("files: a lease token, another executor, a foreign identity or any malformed step never reaches SQL", async () => {
  const manifest = { ...envelope(), ...FILE_FORMS[1] };
  const refusals: Array<Record<string, unknown>> = [
    { ...manifest, leaseToken: task }, { ...manifest, executorId: owner }, { ...manifest, operation: "ws_unknown" },
    { ...manifest, operation: "read" }, { ...manifest, taskId: "not-a-uuid" }, { ...manifest, agentPrincipal: agent },
    ...BODY_REFUSALS(manifest), without(manifest, "operationId"), without(manifest, "owner"),
    { ...envelope(), ...FILE_FORMS[0], taskId: task },
    { ...envelope(), ...FILE_FORMS[5], placements: [] , extra: 1 },
    { ...envelope(), ...FILE_FORMS[4], size: 33_554_433 },
    { ...envelope(), ...FILE_FORMS[6], step: "unknown" },
  ];
  for (const body of refusals) {
    const { calls, handle } = filesFixture();
    assert.ok([400, 403].includes((await handle(post("files", body))).status), JSON.stringify(body).slice(0, 80));
    assert.deepEqual(calls, []);
  }
  for (const headers of HEADER_REFUSALS) {
    const { calls, handle } = filesFixture();
    assert.ok([401, 403].includes((await handle(post("files", manifest, headers))).status));
    assert.deepEqual(calls, []);
  }
  const { calls, handle } = filesFixture();
  assert.equal((await handle(post("files", manifest, {}, "?x=1"))).status, 400);
  assert.deepEqual(calls, []);
});

test("files: SQL denials are 403, an unknown answer is unavailable, a denied step stays an answer for the broker", async () => {
  const { f, handle } = filesFixture(); f.state.revoked = true;
  assert.equal((await handle(post("files", { ...envelope(), ...FILE_FORMS[1] }))).status, 403);
  for (const answer of [null, "active", { state: "mystery" }, {}]) {
    const response = await filesFixture(answer).handle(post("files", { ...envelope(), ...FILE_FORMS[1] }));
    assert.equal(response.status, 503);
  }
  const denied = await filesFixture({ state: "denied", reason: "stale_term" }).handle(post("files", { ...envelope(), ...FILE_FORMS[1] }));
  assert.equal(denied.status, 200);
  assert.deepEqual(await denied.json(), { state: "denied", reason: "stale_term" });
});

// ── Profiles ────────────────────────────────────────────────────────────────────────────
const rosterEntry = { principal: agent, displayName: "Main", isMain: true, definitionRevision: 1, identityRevision: 1, avatarUrl: null };
const listAnswer = { executorId: agent, originPrincipal: agent, originIsMain: true, agents: [rosterEntry] };
function profileFixture(answer: unknown = listAnswer) {
  const f = fixture(); const calls: Array<{ name: string; args: Record<string, unknown> }> = []; const avatars: unknown[][] = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (f.state.revoked) throw new MatrixAuthorityError(403);
    if (name === "agent_runtime_chats_binding") return f.state.identity;
    return answer;
  };
  const handle = hostProfiles({ issuer, authenticateSupervisor: f.authenticate, rpc, mas: f.mas,
    avatar: async (...args) => { avatars.push(args); return { avatarUrl: null }; } });
  return { f, calls, avatars, handle };
}
const profileCalls = (calls: Array<{ name: string; args: Record<string, unknown> }>) => calls.filter(call => call.name === "agent_runtime_agent_profiles");

test("profiles: list, read and update go to SQL with the bearer; the answer is bound to the agent", async () => {
  for (const payload of [{ operation: "list" }, { operation: "read" }, { operation: "update", expectedDefinitionRevision: 1, expectedIdentityRevision: 1, soul: "x" }]) {
    const { calls, handle } = profileFixture();
    const response = await handle(post("profiles", envelope({ payload })));
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), listAnswer);
    assert.deepEqual(profileCalls(calls).map(call => call.args), [{ p_credential: runtime, p_input: payload }]);
  }
});

test("profiles: avatar edits write through the Matrix avatar writer and then read back", async () => {
  const { calls, avatars, handle } = profileFixture({ executorId: agent, originPrincipal: agent, originIsMain: true,
    profile: { ...rosterEntry, soul: "" } });
  const response = await handle(post("profiles", envelope({ payload: { operation: "avatar", avatar: null } })));
  assert.equal(response.status, 200);
  assert.deepEqual(avatars, [[owner, agent, agent, null]]);
  assert.deepEqual(profileCalls(calls).map(call => call.args.p_input), [{ operation: "read" }]);
});

test("profiles: invalid payloads, foreign identity, locked participants and a binding that moves during I/O never release a result", async () => {
  for (const payload of [{ operation: "create" }, { operation: "list", target: agent }, { operation: "read", target: "nope" }, { operation: "update" }, "list"]) {
    const { calls, handle } = profileFixture();
    assert.equal((await handle(post("profiles", envelope({ payload })))).status, 400);
    assert.deepEqual(profileCalls(calls), []);
  }
  for (const body of [...BODY_REFUSALS(envelope({ payload: { operation: "list" } })), without(envelope({ payload: { operation: "list" } }), "payload")]) {
    const { calls, handle } = profileFixture();
    assert.ok([400, 403].includes((await handle(post("profiles", body))).status));
    assert.deepEqual(profileCalls(calls), []);
  }
  for (const arrange of [(f: ReturnType<typeof fixture>) => { f.state.ownerStatus = "locked"; }, (f: ReturnType<typeof fixture>) => { f.state.agentStatus = "deactivated"; },
    (f: ReturnType<typeof fixture>) => { f.state.identity.issuer = "https://foreign.test/"; }, (f: ReturnType<typeof fixture>) => { f.state.identity.owner = agent; }]) {
    const { f, calls, handle } = profileFixture(); arrange(f);
    assert.equal((await handle(post("profiles", envelope({ payload: { operation: "list" } })))).status, 403);
    assert.deepEqual(profileCalls(calls), []);
  }
  const moving = profileFixture(); let read = 0;
  const handle = hostProfiles({ issuer, authenticateSupervisor: moving.f.authenticate, mas: moving.f.mas,
    rpc: async (name) => name === "agent_runtime_chats_binding" ? { ...identity, ownerMasUser: ++read > 1 ? "REPLACED" : "OWNER" } : listAnswer });
  assert.equal((await handle(post("profiles", envelope({ payload: { operation: "list" } })))).status, 403);
  const foreign = profileFixture({ ...listAnswer, executorId: owner });
  assert.equal((await foreign.handle(post("profiles", envelope({ payload: { operation: "list" } })))).status, 503);
});

// ── Discovery ───────────────────────────────────────────────────────────────────────────
for (const catalog of ["store", "apps"] as const) {
  test(`discovery ${catalog}: the public catalog for the bearer's own owner, with no launch authority`, async () => {
    const f = fixture(); const seen: unknown[] = [];
    const handle = hostDiscovery({ issuer, authenticateSupervisor: f.authenticate, mas: f.mas,
      rpc: async name => { assert.equal(name, "agent_runtime_chats_binding"); return f.state.identity; },
      store: async (who, request, resource) => { seen.push({ store: who, resource, capabilities: request.headers.get("Atum-Store-Capabilities") }); return { items: [] }; },
      apps: async (who, resource, input) => { seen.push({ apps: who, resource, input }); return { apps: [] }; } }, catalog);
    const response = await handle(post(`discovery/${catalog}`, envelope()));
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { executorId: agent, agentPrincipal: agent, catalog, result: catalog === "store" ? { items: [] } : { apps: [] } });
    const who = { principal: owner, issuer, subject: "OWNER" };
    assert.deepEqual(seen, [catalog === "store" ? { store: who, resource: { kind: "store", action: "catalog" },
      capabilities: "store.ownership.1,skills.prefix.1,agents.schedules.1" } : { apps: who, resource: "apps", input: null }]);
  });
}

test("discovery: refusals and a moved binding never reach or release a catalog", async () => {
  const dependencies = (f: ReturnType<typeof fixture>, flags: { reads: number }) => ({ issuer, authenticateSupervisor: f.authenticate, mas: f.mas,
    rpc: (async () => ({ ...f.state.identity, ownerMasUser: ++flags.reads > 1 && f.state.revoked ? "REPLACED" : "OWNER" })) as Rpc,
    store: async () => { throw new Error("must not read"); } });
  for (const headers of HEADER_REFUSALS) {
    const f = fixture();
    assert.ok([401, 403].includes((await hostDiscovery(dependencies(f, { reads: 0 }), "store")(post("discovery/store", envelope(), headers))).status));
  }
  for (const body of [...BODY_REFUSALS(envelope()), { ...envelope(), payload: {} }]) {
    const f = fixture();
    assert.ok([400, 403].includes((await hostDiscovery(dependencies(f, { reads: 0 }), "store")(post("discovery/store", body))).status));
  }
  const f = fixture(); f.state.ownerStatus = "locked";
  assert.equal((await hostDiscovery(dependencies(f, { reads: 0 }), "store")(post("discovery/store", envelope()))).status, 403);
  const g = fixture(); let reads = 0;
  const moved = hostDiscovery({ issuer, authenticateSupervisor: g.authenticate, mas: g.mas,
    rpc: async () => ({ ...g.state.identity, masUser: ++reads > 1 ? "OTHER" : "AGENT" }), store: async () => ({ items: [] }) }, "store");
  assert.equal((await moved(post("discovery/store", envelope()))).status, 403);
  const apps = hostDiscovery({ issuer, authenticateSupervisor: g.authenticate, mas: g.mas, rpc: async () => g.state.identity, store: async () => ({}) }, "apps");
  assert.equal((await apps(post("discovery/apps", envelope()))).status, 503);
});

// ── SQL error mapping ───────────────────────────────────────────────────────────────────
test("host backend SQL denials are 403, invalid is 400, contention and unknown failures stay unavailable", () => {
  for (const name of ["agent_runtime_file_operation", "agent_runtime_google_prepare", "agent_runtime_agent_profiles"]) {
    for (const message of ["runtime_credential_denied", "runtime_stale", "runtime_ineligible", "matrix_denied"]) {
      const failure = domainRpcError(name, { code: message === "runtime_stale" ? "55000" : "P0001", message }) as MatrixAuthorityError | CloudAuthorityError;
      assert.equal(failure.status, 403, `${name} ${message}`);
    }
    assert.equal((domainRpcError(name, { code: "P0001", message: "matrix_invalid" }) as MatrixAuthorityError).status, 400);
    for (const error of [{ code: "40001", message: "runtime_stale" }, { code: "XX000", message: "unknown" }])
      assert.equal((domainRpcError(name, error) as MatrixAuthorityError).status, 503);
  }
  const eligible = domainRpcError("agent_runtime_google_prepare", { code: "P0001", message: "matrix_denied", details: "not_eligible" }) as CloudAuthorityError;
  assert.equal(eligible.status, 403);
  assert.equal(eligible.reason, "not_eligible");
  assert.equal((domainRpcError("agent_runtime_google_prepare", { code: "P0001", message: "matrix_denied", details: "not_connected" }) as CloudAuthorityError).reason, "not_connected");
});
