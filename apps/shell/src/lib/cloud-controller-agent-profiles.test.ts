import assert from "node:assert/strict";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import { MatrixAuthorityError, type MasAuthority, type Rpc } from "./matrix-authority.ts";

const controller = "21900000-0000-4000-8000-000000000001";
const executor = "21900000-0000-4000-8000-000000000002";
const owner = "21900000-0000-4000-8000-000000000003";
const origin = "21900000-0000-4000-8000-000000000004";
const sibling = "21900000-0000-4000-8000-000000000005";
const issuer = "https://mas.test/";
const token = "p".repeat(43);
const PATH = ["executors", executor, "profiles"];

function request(body: unknown, query = "", headers: Record<string, string> = {}) {
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/profiles${query}`, {
    method: "POST", headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller,
      "content-type": "application/json", ...headers }, body: typeof body === "string" ? body : JSON.stringify(body),
  });
}

const entry = (principal = origin, isMain = true) => ({
  principal, displayName: principal === origin ? "Atum" : "Scout", isMain,
  definitionRevision: 3, identityRevision: 2, avatarUrl: null,
  matrixUser: principal === origin ? "@agent-origin:matrix.test" : "@agent-sibling:matrix.test",
});

function fixture() {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const avatarCalls: unknown[][] = [];
  const state = {
    enabled: true, allowed: true, status: "active",
    binding: { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: origin,
      masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" } as Record<string, unknown>,
    result: { executorId: executor, originPrincipal: origin, originIsMain: true, agents: [entry()] } as unknown,
  };
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "cloud_controller_mas_binding") return state.binding;
    if (name === "cloud_controller_agent_profiles") return state.result;
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("unused"); },
    agentUser: async () => { throw new Error("unused"); },
    session: async () => { throw new Error("unused"); },
    userStatus: async ({ issuer: actualIssuer, masUser }) => {
      assert.equal(actualIssuer, issuer);
      calls.push({ name: `status:${masUser}`, args: {} });
      return state.status as "active";
    },
  };
  const avatar = async (...args: [string,string,string,{type:string;base64:string}|null]) => {
    avatarCalls.push(args);
    return { avatarUrl: args[3] === null ? null : "https://cdn.atum.test/agent.png" };
  };
  return { state, calls, avatarCalls, handle: matrixCloudController(
    { issuer }, mas, rpc, () => state.enabled, () => state.allowed, {}, undefined, undefined, avatar as never,
  ) };
}

test("the live controller lists the authenticated origin's current owner roster", async () => {
  const f = fixture();
  const response = await f.handle(request({ operation: "list" }), PATH);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), f.state.result);
  assert.deepEqual(f.calls, [
    { name: "cloud_controller_mas_binding", args: { p_controller: controller, p_executor: executor,
      p_credential_digest: credentialDigest(token) } },
    { name: "status:OWNER", args: {} }, { name: "status:AGENT", args: {} },
    { name: "cloud_controller_agent_profiles", args: { p_controller: controller, p_executor: executor,
      p_credential_digest: credentialDigest(token), p_input: { operation: "list" } } },
  ]);
});

test("profile management keeps an active agent visible when task transport is not provisioned", async () => {
  const f = fixture();
  const { matrixUser: _matrixUser, ...withoutMatrix } = entry(sibling, false);
  f.state.result = { executorId: executor, originPrincipal: origin, originIsMain: true,
    agents: [entry(), withoutMatrix] };
  const response = await f.handle(request({ operation: "list" }), PATH);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), f.state.result);
});

test("a sibling update carries only the exact revision-fenced profile fields", async () => {
  const f = fixture();
  const { matrixUser: _matrixUser, ...profileEntry } = entry(sibling, false);
  f.state.result = { executorId: executor, originPrincipal: origin, originIsMain: true,
    profile: { ...profileEntry, displayName: "Researcher", soul: "# Researcher" } };
  const body = { operation: "update", target: sibling, expectedDefinitionRevision: 3,
    expectedIdentityRevision: 2, displayName: "Researcher", soul: "# Researcher" };
  const response = await f.handle(request(body), PATH);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), f.state.result);
  assert.deepEqual(f.calls.at(-1), { name: "cloud_controller_agent_profiles", args: {
    p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token), p_input: body,
  } });
});

test("an avatar write uses canonical principal-owned storage and returns the refreshed profile", async () => {
  const f = fixture();
  const { matrixUser: _matrixUser, ...profileEntry } = entry(sibling, false);
  f.state.result = { executorId: executor, originPrincipal: origin, originIsMain: true,
    profile: { ...profileEntry, avatarUrl: "https://cdn.atum.test/agent.png", soul: "# Scout" } };
  const png = Buffer.from([137,80,78,71,13,10,26,10]).toString("base64");
  const response = await f.handle(request({ operation: "avatar", target: sibling,
    avatar: { type: "image/png", base64: png } }), PATH);
  assert.equal(response.status,200);
  assert.deepEqual(await response.json(),f.state.result);
  assert.deepEqual(f.avatarCalls,[[owner,origin,sibling,{type:"image/png",base64:png}]]);
  assert.deepEqual(f.calls.at(-1),{name:"cloud_controller_agent_profiles",args:{
    p_controller:controller,p_executor:executor,p_credential_digest:credentialDigest(token),
    p_input:{operation:"read",target:sibling},
  }});
});

test("a superseded avatar write is returned as a revision conflict, not a permission denial", async () => {
  const f = fixture();
  const avatarConflict = async () => { throw new MatrixAuthorityError(409); };
  const conflictHandle = matrixCloudController(
    { issuer },
    {
      introspect: async () => { throw new Error("unused"); },
      agentUser: async () => { throw new Error("unused"); },
      session: async () => { throw new Error("unused"); },
      userStatus: async () => "active",
    },
    async (name, args) => {
      if (name === "cloud_controller_mas_binding") return f.state.binding;
      if (name === "cloud_controller_agent_profiles") return f.state.result;
      throw new Error(`unexpected RPC ${name} ${JSON.stringify(args)}`);
    },
    () => true,
    () => true,
    {},
    undefined,
    undefined,
    avatarConflict,
  );
  const png = Buffer.from([137,80,78,71,13,10,26,10]).toString("base64");

  const response = await conflictHandle(request({
    operation: "avatar",
    target: sibling,
    avatar: { type: "image/png", base64: png },
  }), PATH);

  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { error: "conflict" });
});

test("malformed, authority-bearing, and image-bearing bodies fail before authority or SQL", async () => {
  const invalid: unknown[] = [
    {}, { operation: "list", owner }, { operation: "read", target: "not-a-principal" },
    { operation: "read", role: "main" },
    { operation: "update", expectedDefinitionRevision: 3, expectedIdentityRevision: 2 },
    { operation: "update", expectedDefinitionRevision: -1, expectedIdentityRevision: 2, soul: "x" },
    { operation: "update", expectedDefinitionRevision: 3, expectedIdentityRevision: 0, soul: "x" },
    { operation: "update", expectedDefinitionRevision: 3, expectedIdentityRevision: 2, soul: "é".repeat(32_769) },
    { operation: "avatar", target: sibling, avatar: { type: "image/png", base64: "bytes" } },
    [], "not-json",
  ];
  for (const body of invalid) {
    const f = fixture();
    const response = await f.handle(request(body), PATH);
    assert.equal(response.status, 400, JSON.stringify(body)?.slice(0, 100));
    assert.deepEqual(await response.json(), { error: "matrix_400", details: { reason: "invalid" } });
    assert.deepEqual(f.calls, []);
  }
  const query = fixture();
  assert.equal((await query.handle(request({ operation: "list" }, "?owner=forged"), PATH)).status, 400);
  assert.deepEqual(query.calls, []);
});

test("successful SQL output is exact and bound to the executor and authenticated origin", async () => {
  const cases: unknown[] = [
    { executorId: executor, originPrincipal: sibling, originIsMain: true, agents: [entry()] },
    { executorId: sibling, originPrincipal: origin, originIsMain: true, agents: [entry()] },
    { executorId: executor, originPrincipal: origin, originIsMain: true, agents: [entry()], owner },
    { executorId: executor, originPrincipal: origin, originIsMain: true, agents: [{ ...entry(), role: "main" }] },
    { executorId: executor, originPrincipal: origin, originIsMain: true, profile: { ...entry(), soul: "x" } },
    { executorId: executor, originPrincipal: origin, originIsMain: true, profile: { ...entry(), soul: "x", model: "secret" } },
    { error: "provider detail" },
  ];
  for (const result of cases) {
    const f = fixture();
    f.state.result = result;
    const response = await f.handle(request({ operation: "list" }), PATH);
    assert.equal(response.status, 503, JSON.stringify(result));
    // A result that fails its contract is the store's failure, named so (R6).
    assert.deepEqual(await response.json(), { error: "matrix_503", details: { reason: "store_unavailable" } });
  }
});

test("closed semantic refusals remain data while controller and participant authority fail closed", async () => {
  for (const error of ["conflict", "denied", "duplicate", "invalid", "locked", "missing", "offline", "reserved", "unavailable"]) {
    const f = fixture();
    f.state.result = { error };
    const response = await f.handle(request({ operation: "read" }), PATH);
    assert.equal(response.status, 200, error);
    assert.deepEqual(await response.json(), { error });
  }
  const cases: Array<[(f: ReturnType<typeof fixture>) => void, number]> = [
    [f => { f.state.binding = { ...f.state.binding, kind: "owner_reader", agentPrincipal: null }; }, 403],
    [f => { f.state.allowed = false; }, 403],
    [f => { f.state.status = "locked"; }, 403],
    [f => { f.state.status = "unknown"; }, 503],
    [f => { f.state.enabled = false; }, 503],
  ];
  for (const [arrange, status] of cases) {
    const f = fixture(); arrange(f);
    const response = await f.handle(request({ operation: "list" }), PATH);
    assert.equal(response.status, status);
  }
});
