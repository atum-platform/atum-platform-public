import assert from "node:assert/strict";
import { test } from "node:test";
import { credentialDigest } from "./cloud-execution-authority.ts";
import { matrixCloudController } from "./matrix-cloud-controller.ts";
import type { MasAuthority, Rpc } from "./matrix-authority.ts";
import type { ChatsAnswer, MatrixChatsDomain } from "./matrix-chats.ts";

const controller = "25700000-0000-4000-8000-000000000001";
const executor = "25700000-0000-4000-8000-000000000002";
const owner = "25700000-0000-4000-8000-000000000003";
const agent = "25700000-0000-4000-8000-000000000004";
const issuer = "https://mas.test/";
const token = "s".repeat(43);

function request(body: unknown = { op: "list" }, options: { headers?: Record<string, string>; query?: string; method?: string; raw?: string } = {}) {
  return new Request(`https://api.test/api/matrix/v1/cloud/controller/executors/${executor}/chats${options.query ?? ""}`, {
    method: options.method ?? "POST",
    headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller, "content-type": "application/json", ...options.headers },
    body: options.method === "GET" ? null : options.raw ?? JSON.stringify(body),
  });
}

function fixture(options: { answer?: ChatsAnswer; revokeAfterCall?: boolean; masAfterCall?: boolean; noChats?: boolean } = {}) {
  const calls: string[] = [];
  const chatCalls: Array<{ owner: unknown; input: unknown; context: unknown }> = [];
  const state = {
    enabled: true, allowed: true,
    binding: { kind: "cloud", issuer, ownerPrincipal: owner, agentPrincipal: agent, masUser: "AGENT", ownerMasUser: "OWNER", deviceId: "CLOUD" } as Record<string, unknown>,
    masStatus: { OWNER: "active", AGENT: "active" } as Record<string, string>,
    discovery: { agents: [{ agentPrincipal: agent, executor: "cloud", readiness: "ready", enrollment: { state: "active", trust: "trusted" } }] } as any,
  };
  const rpc: Rpc = async (name, args) => {
    calls.push(name);
    if (name === "cloud_controller_mas_binding") {
      assert.deepEqual(args, { p_controller: controller, p_executor: executor, p_credential_digest: credentialDigest(token) });
      return state.binding;
    }
    if (name === "cloud_execution_status") return state.discovery;
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas: MasAuthority = {
    introspect: async () => { throw new Error("not used"); }, agentUser: async () => { throw new Error("not used"); },
    session: async () => { throw new Error("not used"); },
    userStatus: async ({ masUser }) => { calls.push(`status:${masUser}`); return (state.masStatus[masUser] ?? "unknown") as "active"; },
  };
  const chats: MatrixChatsDomain = async (who, input, context) => {
    chatCalls.push({ owner: who, input, context });
    if (options.revokeAfterCall) state.discovery.agents[0].enrollment.state = "revoked";
    if (options.masAfterCall) state.masStatus.OWNER = "locked";
    return options.answer ?? { status: 200, body: { rooms: [], truncated: false } };
  };
  const handle = matrixCloudController({ issuer }, mas, rpc, () => state.enabled, () => state.allowed, {}, undefined, undefined, undefined,
    undefined, undefined, options.noChats ? undefined : chats);
  return { state, calls, chatCalls, handle };
}

const path = ["executors", executor, "chats"];

test("the cloud agent's chats call reaches the shaper as its owner, with the agent logged for audit and nothing else named", async () => {
  const f = fixture();
  const response = await f.handle(request({ op: "list", limit: 5 }), path);
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  assert.deepEqual(await response.json(), { rooms: [], truncated: false });
  assert.deepEqual(f.chatCalls, [{ owner: { principal: owner, issuer, masUser: "OWNER" }, input: { op: "list", limit: 5 },
    context: { route: "cloud", agent } }]);
  assert.deepEqual(f.calls, ["cloud_controller_mas_binding", "cloud_execution_status", "status:OWNER", "status:AGENT",
    "cloud_controller_mas_binding", "cloud_execution_status", "status:OWNER", "status:AGENT"], "binding read before and after");
});

test("only a live, active, trusted cloud-agent enrollment may ask; nothing reaches Synapse otherwise", async () => {
  const cases: Array<[string, (f: ReturnType<typeof fixture>) => void, number, string?]> = [
    ["wrong executor", f => { f.state.discovery.agents[0].executor = "mac"; }, 403],
    ["offline", f => { f.state.discovery.agents[0].readiness = "offline"; }, 403],
    ["inactive", f => { f.state.discovery.agents[0].enrollment.state = "awaiting_trust"; }, 403],
    ["untrusted", f => { f.state.discovery.agents[0].enrollment.trust = "pending"; }, 403],
    ["owner reader", f => { f.state.binding = { ...f.state.binding, kind: "owner_reader", agentPrincipal: null }; }, 403],
    ["owner not allowed", f => { f.state.allowed = false; }, 403],
    ["owner locked in MAS", f => { f.state.masStatus.OWNER = "locked"; }, 403],
    ["agent deactivated in MAS", f => { f.state.masStatus.AGENT = "deactivated"; }, 403],
    ["unknown MAS status", f => { f.state.masStatus.AGENT = "unknown"; }, 503, "binding_invalid"],
    ["malformed status source", f => { f.state.discovery = {}; }, 503, "store_unavailable"],
  ];
  for (const [name, arrange, status, reason] of cases) {
    const f = fixture(); arrange(f);
    const response = await f.handle(request(), path);
    assert.equal(response.status, status, name);
    assert.deepEqual(await response.json(), { error: `matrix_${status}`, ...(reason ? { details: { reason } } : {}) }, name);
    assert.deepEqual(f.chatCalls, [], name);
  }
  const busy = fixture();
  busy.state.discovery.agents[0].readiness = "busy";
  assert.equal((await busy.handle(request(), path)).status, 200, "a busy agent is still live");
});

test("a binding or enrollment revoked while Synapse answered discards the answer", async () => {
  for (const options of [{ revokeAfterCall: true }, { masAfterCall: true }]) {
    const f = fixture(options);
    const response = await f.handle(request(), path);
    assert.equal(response.status, 403);
    assert.deepEqual(await response.json(), { error: "matrix_403" });
    assert.equal(f.chatCalls.length, 1);
  }
  const moved = fixture();
  let reads = 0;
  const original = moved.state.binding;
  Object.defineProperty(moved.state, "binding", { get: () => (++reads > 1 ? { ...original, agentPrincipal: "25700000-0000-4000-8000-0000000000ff" } : original) });
  assert.equal((await moved.handle(request(), path)).status, 403, "a different agent after the call is refused");
});

test("the contract's own failures keep their closed body and status, and rate limits keep Retry-After", async () => {
  for (const [answer, status] of [[{ status: 429, body: { error: "rate_limited" }, headers: { "Retry-After": "17" } }, 429],
    [{ status: 503, body: { error: "unavailable" } }, 503], [{ status: 404, body: { error: "not_found" } }, 404],
    [{ status: 400, body: { error: "invalid" } }, 400]] as Array<[ChatsAnswer, number]>) {
    const f = fixture({ answer });
    const response = await f.handle(request(), path);
    assert.equal(response.status, status);
    assert.deepEqual(await response.json(), answer.body);
    assert.equal(response.headers.get("retry-after"), answer.headers?.["Retry-After"] ?? null);
  }
  assert.equal((await fixture({ noChats: true }).handle(request(), path)).status, 503);
});

test("the route is a strict POST of the tool's arguments: no query, ambient browser authority or oversize body gets as far as a binding", async () => {
  for (const [name, req, status, body] of [
    ["query", request({ op: "list" }, { query: "?owner=forged" }), 400, { error: "invalid" }],
    ["not json", request(null, { raw: "{nope" }), 400, { error: "invalid" }],
    ["array", request(null, { raw: "[]" }), 400, { error: "invalid" }],
    ["not json content type", request({ op: "list" }, { headers: { "content-type": "text/plain" } }), 400, { error: "invalid" }],
    ["oversize", request({ op: "search", query: "x".repeat(5000) }), 400, { error: "invalid" }],
    ["origin", request({ op: "list" }, { headers: { origin: "https://evil.test" } }), 401, undefined],
    ["cookie", request({ op: "list" }, { headers: { cookie: "session=forged" } }), 401, undefined],
    ["principal", request({ op: "list" }, { headers: { "x-atum-principal": owner } }), 401, undefined],
    ["bad credential", request({ op: "list" }, { headers: { authorization: "Bearer short" } }), 401, undefined],
  ] as const) {
    const f = fixture();
    const response = await f.handle(req, path);
    assert.equal(response.status, status, name);
    if (body) assert.deepEqual(await response.json(), body, name);
    assert.deepEqual(f.chatCalls, [], name);
    assert.deepEqual(f.calls, [], name);
  }
  const get = fixture();
  const wrongMethod = await get.handle(request(null, { method: "GET" }), path);
  assert.notEqual(wrongMethod.status, 200, "GET is not a chats operation");
  assert.deepEqual(get.chatCalls, []);
  const off = fixture(); off.state.enabled = false;
  assert.equal((await off.handle(request(), path)).status, 503);
  const wrongPath = fixture();
  assert.notEqual((await wrongPath.handle(request(), ["executors", "not-a-uuid", "chats"])).status, 200);
});
