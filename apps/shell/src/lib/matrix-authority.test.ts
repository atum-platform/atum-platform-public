import assert from "node:assert/strict";
import { createServer } from "node:http";
import { test } from "node:test";
// Intentional framework-boundary regression against our pinned Next 16.3.3.
// Revisit these internal imports when upgrading Next; stream-only coverage is below.
import { NodeNextRequest } from "next/dist/server/base-http/node.js";
import { NextRequestAdapter } from "next/dist/server/web/spec-extension/adapters/next-request.js";
import { MatrixAuthorityError, introspectedIdentity, masAuthority, matrixAuthorityConfig, matrixDomainHandler, matrixRpcError,
  type MasAuthority, type MatrixAuthorityConfig, type Rpc } from "./matrix-authority.ts";
import { domainRpcError } from "./domain-rpc-error.ts";

const config: MatrixAuthorityConfig = { issuer: "https://mas.example/", nativeClientId: "native",
  introspectionClientId: "reader", introspectionClientSecret: "test-reader",
  operatorClientId: "operator", operatorClientSecret: "test-operator", adminBaseUrl: "https://admin.example/" };
const principal = "13200000-0000-4000-8000-000000000001";
const executorId = "13200000-0000-4000-8000-000000000002";
const operationId = "13200000-0000-4000-8000-000000000003";

test('preserves server configuration errors in generic RPC mapping', () => {
  for (const [code, status] of [['22023', 503], ['42501', 403], ['PT409', 409], ['XX000', 503]] as const) {
    const error = matrixRpcError({ code, message: 'private SQL and parameter detail' });
    assert.equal(error.status, status);
    assert.equal(error.message, `matrix_${status}`);
  }
});
test('maps pinned room-plan SQL reasons to typed 409 authority errors', () => {
  for (const reason of ['stale_plan','witness_incomplete','plan_too_large',
    'participant_digest_mismatch','unsupported_target_kind'] as const) {
    const error=matrixRpcError({code:reason==='plan_too_large'?'PT503':'PT409',message:reason});
    assert.equal(error.status,409);assert.equal(error.reason,reason);
  }
});
const owner = { issuer: config.issuer, subject: "MAS-owner", principal };
const claims = () => ({ active: true, client_id: "native", sub: owner.subject,
  token_type: "access_token", scope: "openid", nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 3600 });
const binding = { issuer: config.issuer, action: "create", operationId, sessionId: null,
  deviceId: "AGENT132", agentPrincipal: "13200000-0000-4000-8000-000000000004", masUser: "MASagent", userId: "@agent:example" };
const request = (method = "GET", body?: unknown, headers: Record<string,string> = {}) => new Request("https://api.example/api/matrix/v1/me", {
  method, headers: { authorization: "Bearer test-human", ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
  ...(body === undefined ? {} : { body: JSON.stringify(body) }),
});
function fixture(options: { claims?: unknown; introspectionError?: boolean; rpc?: Rpc; sessionError?: boolean; session?: MasAuthority["session"]; agentUser?: MasAuthority["agentUser"]; ios?: boolean } = {}) {
  const calls: Array<{ name: string; args: any }> = [];
  const handle = matrixDomainHandler(options.ios ? { ...config, iosDomainClientId: "ios" } : config, {
    async userStatus() { calls.push({ name: "userStatus", args: null }); return "active"; },
    async introspect(token) {
      calls.push({ name: "introspect", args: token });
      if (options.introspectionError) throw Error("provider secret details");
      return options.claims ?? { ...claims(), ...(options.ios ? { client_id: "ios" } : {}) };
    },
    async session(action, args) {
      calls.push({ name: action, args });
      if (options.sessionError) throw Error("secret upstream failure");
      if (options.session) return options.session(action, args);
      return { data: { id: "MASsession132", attributes: { access_token: "test-agent-secret", expires_at: new Date(Date.now() + 3600000).toISOString() } } };
    },
    async agentUser(username) {
      calls.push({ name: "agentUser", args: username });
      if (options.agentUser) return options.agentUser(username);
      return { id: "01MASAGENT", matrixUser: `@${username}:example` };
    },
  }, async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_executor_mas_binding") return { ...binding, agentPrincipal: args.p_agent ?? binding.agentPrincipal, appId: args.p_app ?? null };
    if (options.rpc) return options.rpc(name, args);
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_agent_identity") return { executorId, agentPrincipal: binding.agentPrincipal,
      userId: binding.userId, deviceId: binding.deviceId, initializer: true };
    if (name === "matrix_executor_begin") return binding;
    if (name === "matrix_executor_finish") return true;
    return null;
  });
  return { handle, calls };
}

test("route tables reject inherited names for string and object resources", async () => {
  const { handle } = fixture();
  for (const key of ["constructor", "toString", "__proto__"]) {
    for (const resource of [key, { kind: key }]) {
      const response = await handle(request(), resource as Parameters<typeof handle>[1]);
      assert.equal(response.status, 400);
      assert.deepEqual(await response.json(), { error: "matrix_400" });
    }
  }
});

for (const failure of ["missing token", "failed revoke"] as const) {
  test(`peer acceptance revokes both sessions and preserves the primary failure on ${failure}`, async () => {
    const initiator = "@agent-0123456789abcdef0123:test";
    const revoked: string[] = [];
    let reads = 0;
    const mas = masAuthority(config, { synapseFetch: async input => {
      if (!String(input).endsWith("/members")) return Response.json({});
      reads++;
      // The post-join check must reject the absent peer before cleanup begins.
      return Response.json({ chunk: [{ type: "m.room.member", state_key: initiator, content: { membership: "join" } }] });
    } });
    mas.session = async (action, args) => {
      if (action === "create") return { data: { id: args.masUser, attributes:
        args.masUser === "Peer" && failure === "missing token" ? {} : { access_token: "test" } } };
      revoked.push(args.sessionId!);
      if (failure === "failed revoke") throw new MatrixAuthorityError(503);
      return null;
    };
    await assert.rejects(mas.peerBotRoomAccept!({
      room: "!peer:test", initiatorAgentMasUser: "Init", initiatorAgentMxid: initiator, initiatorMxid: "@alice:test",
      peerAgentPrincipal: principal, peerAgentMasUser: "Peer", peerAgentMxid: "@agent-fedcba9876543210fedc:test", peerMxid: "@bob:test",
    }), failure === "missing token" ? { status: 503, reason: "mas_unavailable" } : { status: 403, reason: "room_audience_invalid" });
    assert.equal(reads, failure === "missing token" ? 1 : 2);
    assert.deepEqual(revoked, ["Peer", "Init"]);
  });
}

test("malformed Synapse message pages preserve the boundary error while room state fails unavailable", async () => {
  const mas = masAuthority({ ...config, roomVerifierAccessToken: "fixture" }, {
    synapseFetch: async () => new Response("bad json"),
  });
  await assert.rejects(mas.synapseFirstOwnerEvent!("!room:test", 1, "@owner:test"), { status: 400 });
  await assert.rejects(mas.synapseRoomPosition!("!room:test"), { status: 400 });
  await assert.rejects(mas.synapseRoomState!("!room:test"), { status: 503, reason: "mas_unavailable" });
});

test("a malformed successful owner join is rejected and its temporary session is revoked", async () => {
  const steps: string[] = [];
  const mas = masAuthority(config, { synapseFetch: async input => {
    const path = new URL(String(input)).pathname;
    if (path.includes("/directory/room/")) return Response.json({ room_id: "!room:test" });
    if (path.includes("/state/m.room.encryption")) return Response.json({}, { status: 404 });
    if (path.endsWith("/joined_members")) return Response.json({ joined: { "@agent:test": {} } });
    if (path.includes("/join/")) { steps.push("join"); return new Response("broken"); }
    return Response.json({});
  } });
  mas.userMatrixId = async () => "@owner:test";
  mas.session = async action => {
    steps.push(action);
    return { data: { id: "Temp", attributes: { access_token: "temp" } } };
  };
  await assert.rejects(mas.ownerDirectRoom!({ owner, agent: "@agent:test", token: "agent", deviceId: "device" }), { status: 400 });
  assert.deepEqual(steps, ["create", "join", "revoke"]);
});

test("agent identity initialization is bound only to the introspected owner and exact executor", async () => {
  const f = fixture();
  assert.equal((await f.handle(request("POST", { executorId }), "agent-identity")).status, 200);
  assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal", "matrix_executor_mas_binding", "userStatus", "matrix_agent_identity"]);
  assert.deepEqual(f.calls.at(-1)?.args, { p_owner: principal, p_executor: executorId });
  for (const body of [{}, { executorId: "invalid" }, { executorId, owner: principal }, { executorId, key: "no" }, []]) {
    const bad = fixture();
    assert.equal((await bad.handle(request("POST", body), "agent-identity")).status, 400);
    assert.ok(!bad.calls.some(c => c.name === "matrix_agent_identity"));
  }
  assert.equal((await fixture().handle(request("DELETE", { executorId }), "agent-identity")).status, 400);
  assert.equal((await fixture({ claims: { ...claims(), active: false } }).handle(request("POST", { executorId }), "agent-identity")).status, 401);
});

test("recovery uses only the introspected owner and read-only result RPC, without an executor", async () => {
  const input = { operation: "recover", roomId: "!room:example", eventId: "$event", requestHash: "a".repeat(64) };
  const f = fixture();
  assert.equal((await f.handle(request("POST", input), "invocation")).status, 200);
  assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal", "matrix_invocation_result"]);
  assert.deepEqual(f.calls.at(-1)?.args, { p_owner: principal, p_room: input.roomId, p_event: input.eventId, p_request_hash: input.requestHash });
  for (const patch of [{ owner: principal }, { executorId }, { invocationId: operationId }, { publishedEvent: "$reply" },
    { senderDevice: "new-device" }, { roomId: "bad" }, { eventId: "$" }, { requestHash: "invalid" }]) {
    const denied = fixture();
    assert.equal((await denied.handle(request("POST", { ...input, ...patch }), "invocation")).status, 400);
    assert.ok(!denied.calls.some(c => c.name === "matrix_invocation_result"));
  }
  const revoked = fixture({ claims: { ...claims(), active: false } });
  assert.equal((await revoked.handle(request("POST", input), "invocation")).status, 401);
  assert.deepEqual(revoked.calls.map(c => c.name), ["introspect"]);
});

test("the answering-executor lease uses only the introspected owner and exactly an operation and executor", async () => {
  for (const operation of ["acquire", "release"]) {
    const f = fixture({ rpc: async name => name === "matrix_resolve_principal" ? owner : { held: operation === "acquire" } });
    const response = await f.handle(request("POST", { operation, executorId }), "lease");
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), { held: operation === "acquire" });
    assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal",
      ...(operation === "acquire" ? ["matrix_executor_mas_binding", "userStatus"] : []), "matrix_executor_lease"]);
    assert.deepEqual(f.calls.at(-1)?.args, { p_owner: principal, p_input: { operation, executorId } });
  }
  for (const body of [{ operation: "renew", executorId }, { operation: "acquire" }, { operation: "acquire", executorId: "not-a-uuid" },
    { operation: "acquire", executorId, owner: principal }, { operation: "acquire", executorId, roomId: "!room:example" }, []]) {
    const denied = fixture();
    assert.equal((await denied.handle(request("POST", body), "lease")).status, 400);
    assert.ok(!denied.calls.some(c => c.name === "matrix_executor_lease"));
  }
  const wrongMethod = fixture();
  assert.equal((await wrongMethod.handle(request("DELETE", { operation: "release", executorId }), "lease")).status, 400);
  const revoked = fixture({ claims: { ...claims(), active: false } });
  assert.equal((await revoked.handle(request("POST", { operation: "acquire", executorId }), "lease")).status, 401);
  assert.deepEqual(revoked.calls.map(c => c.name), ["introspect"]);
});

test("v2 lease and automatic invocation fencing are passed through only with their exact typed inputs", async () => {
  const leaseToken = "13200000-0000-4000-8000-000000000005";
  const lease = { operation: "acquire", executorId, protocol: 2, leaseToken };
  const leased = fixture({ rpc: async name => name === "matrix_resolve_principal" ? owner : { held: true, leaseToken } });
  assert.equal((await leased.handle(request("POST", lease), "lease")).status, 200);
  assert.deepEqual(leased.calls.at(-1), { name: "matrix_executor_lease", args: { p_owner: principal, p_input: lease } });
  for (const invalid of [{ ...lease, protocol: 1 }, { ...lease, protocol: 3 }, { operation: "acquire", executorId, leaseToken },
    { ...lease, leaseToken: "not-a-uuid" }, { ...lease, boundary: 1 }]) {
    const denied = fixture();
    assert.equal((await denied.handle(request("POST", invalid), "lease")).status, 400);
    assert.ok(!denied.calls.some(c => c.name === "matrix_executor_lease"));
  }

  const automatic = { operation: "claim", executorId, roomId: "!room:example", eventId: "$event", requestHash: "a".repeat(64),
    senderDevice: "OWNER", protocol: 2, admission: "automatic", leaseToken };
  const invoked = fixture();
  assert.equal((await invoked.handle(request("POST", automatic), "invocation")).status, 200);
  assert.deepEqual(invoked.calls.at(-1), { name: "matrix_invocation", args: { p_owner: principal, p_input: automatic } });
  for (const invalid of [{ ...automatic, leaseToken: undefined }, { ...automatic, protocol: undefined },
    { ...automatic, admission: "interactive", leaseToken }, { ...automatic, protocol: 3 }, { ...automatic, owner: principal }]) {
    const denied = fixture();
    assert.equal((await denied.handle(request("POST", invalid), "invocation")).status, 400);
    assert.ok(!denied.calls.some(c => c.name === "matrix_invocation"));
  }
  const interactive = { ...automatic, admission: "interactive" as const };
  delete (interactive as { leaseToken?: string }).leaseToken;
  const interactiveCall = fixture();
  assert.equal((await interactiveCall.handle(request("POST", interactive), "invocation")).status, 200);
  assert.deepEqual(interactiveCall.calls.at(-1), { name: "matrix_invocation", args: { p_owner: principal, p_input: interactive } });
});

test("a claim heartbeat is optional, exact, and does not repeat the executor pre-check", async () => {
  const leaseToken = "13200000-0000-4000-8000-000000000005";
  const heartbeat = { operation: "heartbeat", executorId, roomId: "!room:example", eventId: "$event",
    requestHash: "a".repeat(64), senderDevice: "OWNER", invocationId: operationId,
    protocol: 2, admission: "automatic", leaseToken };
  const accepted = fixture();
  assert.equal((await accepted.handle(request("POST", heartbeat), "invocation")).status, 200);
  assert.deepEqual(accepted.calls.at(-1), { name: "matrix_invocation", args: { p_owner: principal, p_input: heartbeat } });
  assert.equal(accepted.calls.filter(call => call.name === "matrix_executor_mas_binding").length, 0);

  for (const invalid of [{ ...heartbeat, invocationId: undefined }, { ...heartbeat, invocationId: "not-a-uuid" },
    { ...heartbeat, leaseToken: undefined }, { ...heartbeat, claimMs: 120_000 },
    { ...heartbeat, admission: "interactive", leaseToken }]) {
    const denied = fixture();
    assert.equal((await denied.handle(request("POST", invalid), "invocation")).status, 400, JSON.stringify(invalid));
    assert.ok(!denied.calls.some(call => call.name === "matrix_invocation"));
  }
});

test("requeue (0237) passes through only with its exact facts and needs no executor pre-check", async () => {
  const leaseToken = "13200000-0000-4000-8000-000000000005";
  const requeue = { operation: "requeue", executorId, roomId: "!room:example", eventId: "$event", requestHash: "a".repeat(64),
    senderDevice: "OWNER", invocationId: operationId, effect: "side_effect_possible", tools: ["terminal", "mcp.github/create_issue"] };
  const ok = fixture();
  assert.equal((await ok.handle(request("POST", requeue), "invocation")).status, 200);
  assert.deepEqual(ok.calls.at(-1), { name: "matrix_invocation", args: { p_owner: principal, p_input: requeue } });
  // activeExecutor() runs matrix_executor_mas_binding. A claim/dispatch must call it (the control proves the name is
  // the real pre-check, so this assertion fails if requeue ever starts calling it); a requeue is not a mutation of
  // the executor lease and must not.
  const preCheck = (calls: Array<{ name: string }>) => calls.filter(c => c.name === "matrix_executor_mas_binding").length;
  const control = fixture();
  assert.equal((await control.handle(request("POST", { ...requeue, operation: "dispatch", effect: undefined, tools: undefined }), "invocation")).status, 200);
  assert.equal(preCheck(control.calls), 1, "control: dispatch runs the executor pre-check");
  assert.equal(preCheck(ok.calls), 0, "a requeue is not a mutation of the executor lease");
  const task = { v: 1, task_id: "11111111-1111-4111-8111-111111111111", owner: "@owner:test",
    origin_principal: "22222222-2222-4222-8222-222222222222", origin_user: "@origin:test",
    target_principal: "33333333-3333-4333-8333-333333333333", target_user: "@target:test",
    main_principal: "44444444-4444-4444-8444-444444444444", main_user: "@main:test", created_at: 1_000, expires_at: 1_000 + 30 * 60_000 };
  const automatic = { ...requeue, effect: "none", tools: [], protocol: 2, admission: "automatic", leaseToken };
  const withProtocol = fixture();
  assert.equal((await withProtocol.handle(request("POST", automatic), "invocation")).status, 200);
  assert.deepEqual(withProtocol.calls.at(-1), { name: "matrix_invocation", args: { p_owner: principal, p_input: automatic } });
  const noLease = { ...automatic }; delete (noLease as { leaseToken?: string }).leaseToken;
  const withoutLease = fixture();
  assert.equal((await withoutLease.handle(request("POST", noLease), "invocation")).status, 200);
  for (const invalid of [{ ...requeue, effect: undefined }, { ...requeue, effect: "some" }, { ...requeue, tools: undefined },
    { ...requeue, tools: "terminal" }, { ...requeue, tools: Array.from({ length: 13 }, (_, i) => `t${i}`) },
    { ...requeue, tools: ["has space"] }, { ...requeue, tools: [7] }, { ...requeue, tools: ["x".repeat(65)] },
    { ...requeue, invocationId: undefined }, { ...requeue, invocationId: "not-a-uuid" }, { ...requeue, text: "hi" },
    { ...requeue, group: { mode: "meeting" } }, { ...requeue, publishedEvent: "$a" },
    { ...requeue, operation: "dispatch" }, { ...requeue, operation: "complete" }, { ...requeue, operation: "claim", invocationId: undefined },
    // A well-formed task (sender matches its origin) is still refused on a requeue: a requeue re-queues the spent row, it never opens a task.
    { ...requeue, senderDevice: `agent:${task.origin_principal}`, task },
    // protocol / admission / leaseToken stay one closed set on a requeue as on every other operation.
    { ...requeue, protocol: 1 }, { ...requeue, protocol: "2" }, { ...requeue, protocol: 2 },
    { ...requeue, protocol: 2, admission: "bogus" }, { ...requeue, protocol: 2, admission: "interactive", leaseToken },
    { ...requeue, protocol: 2, admission: "automatic", leaseToken: "not-a-uuid" },
    { ...requeue, admission: "automatic" }, { ...requeue, leaseToken }]) {
    const denied = fixture();
    assert.equal((await denied.handle(request("POST", invalid), "invocation")).status, 400, JSON.stringify(invalid));
    assert.ok(!denied.calls.some(c => c.name === "matrix_invocation"));
  }
});

test("v2 named-agent tasks are closed, automatic, and mutually exclusive with Groups", async () => {
  const task = {
    v: 1,
    task_id: "11111111-1111-4111-8111-111111111111",
    owner: "@owner:test",
    origin_principal: "22222222-2222-4222-8222-222222222222",
    origin_user: "@origin:test",
    target_principal: "33333333-3333-4333-8333-333333333333",
    target_user: "@target:test",
    main_principal: "44444444-4444-4444-8444-444444444444",
    main_user: "@main:test",
    created_at: 1_000,
    expires_at: 1_000 + 30 * 60_000,
  };
  const input = {
    operation: "claim",
    executorId,
    roomId: "!task:example",
    eventId: "$start",
    requestHash: "a".repeat(64),
    senderDevice: "agent:22222222-2222-4222-8222-222222222222",
    protocol: 2,
    admission: "automatic",
    leaseToken: "13200000-0000-4000-8000-000000000005",
    task,
  };
  const accepted = fixture();
  assert.equal((await accepted.handle(request("POST", input), "invocation")).status, 200);
  assert.deepEqual(accepted.calls.at(-1), { name: "matrix_invocation", args: { p_owner: principal, p_input: input } });

  for (const bad of [
    { ...task, role: "main" },
    { ...task, target_principal: task.origin_principal },
    { ...task, target_user: task.origin_user },
    { ...task, expires_at: task.created_at + 30 * 60_000 + 1 },
    { ...task, main_user: "not-a-user" },
  ]) {
    const denied = fixture();
    assert.equal((await denied.handle(request("POST", { ...input, task: bad }), "invocation")).status, 400);
    assert.ok(!denied.calls.some(call => call.name === "matrix_invocation"));
  }

  const wrongSender = fixture();
  assert.equal((await wrongSender.handle(request("POST", { ...input, senderDevice: "OWNER" }), "invocation")).status, 400);
  assert.ok(!wrongSender.calls.some(call => call.name === "matrix_invocation"));

  const both = fixture();
  assert.equal((await both.handle(request("POST", { ...input, group: { mode: "meeting" } }), "invocation")).status, 400);
  assert.ok(!both.calls.some(call => call.name === "matrix_invocation"));
});

test("Matrix authority is opt-in, TLS-only and uses distinct clients", () => {
  assert.equal(matrixAuthorityConfig({}), null);
  assert.throws(() => matrixAuthorityConfig({ ATUM_MATRIX_DOMAIN_ENABLED: "true" }));
  const env = { ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_ISSUER: config.issuer,
    ATUM_MATRIX_NATIVE_CLIENT_ID: "native", ATUM_MATRIX_INTROSPECTION_CLIENT_ID: "reader",
    ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET: "test", ATUM_MATRIX_OPERATOR_CLIENT_ID: "operator", ATUM_MATRIX_OPERATOR_CLIENT_SECRET: "test",
    ATUM_MATRIX_ADMIN_BASE_URL: config.adminBaseUrl };
  assert.equal(matrixAuthorityConfig(env)?.issuer, config.issuer);
  for (const issuer of ["http://mas.example/", "https://user:pass@mas.example/", "https://mas.example/?x", "https://mas.example/#x", " https://mas.example/"])
    assert.throws(() => matrixAuthorityConfig({ ...env, ATUM_MATRIX_ISSUER: issuer }));
  for (const client of ["native", "operator"])
    assert.throws(() => matrixAuthorityConfig({ ...env, ATUM_MATRIX_INTROSPECTION_CLIENT_ID: client }));
  for (const base of [undefined, "", "http://admin.example", "https://u:p@admin.example", "https://admin.example/api", "https://admin.example/?q", "https://admin.example/#f", " https://admin.example", "https://admin.exa\nmple"])
    assert.throws(() => matrixAuthorityConfig({ ...env, ATUM_MATRIX_ADMIN_BASE_URL: base }));
  for (const pair of [{ ATUM_MATRIX_ADMIN_ACCESS_CLIENT_ID: "id" }, { ATUM_MATRIX_ADMIN_ACCESS_CLIENT_SECRET: "secret" },
    { ATUM_MATRIX_ADMIN_ACCESS_CLIENT_ID: "id", ATUM_MATRIX_ADMIN_ACCESS_CLIENT_SECRET: "secret\n" }])
    assert.throws(() => matrixAuthorityConfig({ ...env, ...pair }));
  assert.deepEqual(matrixAuthorityConfig({ ...env, ATUM_MATRIX_ADMIN_ACCESS_CLIENT_ID: "id", ATUM_MATRIX_ADMIN_ACCESS_CLIENT_SECRET: "secret" })?.adminAccess,
    { clientId: "id", clientSecret: "secret" });
  assert.equal(matrixAuthorityConfig({ ...env, ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN: "synapse-admin-secret" })?.roomVerifierAccessToken,
    "synapse-admin-secret");
  assert.equal(matrixAuthorityConfig({ ...env, ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN: "" })?.roomVerifierAccessToken, undefined);
  for (const token of [" secret", "secret ", "secret\n", "x".repeat(8193)]) {
    assert.throws(() => matrixAuthorityConfig({ ...env, ATUM_MATRIX_ROOM_VERIFIER_ACCESS_TOKEN: token }));
  }
});

test("MAS's pinned domain-token contract rejects other client/scope/token types and invalid time", () => {
  const admission = { issuer: config.issuer, clientIds: new Set([config.nativeClientId]) };
  assert.deepEqual(introspectedIdentity(claims(), admission), {
    issuer: config.issuer, subject: owner.subject, clientId: config.nativeClientId,
  });
  for (const patch of [{ active: false }, { client_id: "chat-client" }, { token_type: "refresh_token" },
    { scope: "openid urn:matrix:org.matrix.msc2967.client:api:*" }, { sub: "" }, { sub: 1 },
    { exp: 0 }, { exp: "9999999999" }, { nbf: undefined }, { nbf: Date.now() / 1000 + 60 }, { iss: "https://other.example/" }])
    assert.throws(() => introspectedIdentity({ ...claims(), ...patch }, admission), MatrixAuthorityError);

  const iosCombined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  const macCombined = "01M9ASSG4DC6M2K0MTMGDT8JPC";
  const multiAdmission = {
    issuer: config.issuer,
    clientIds: new Set([config.nativeClientId]),
    combinedClientIds: new Set([iosCombined, macCombined]),
  };
  const now = Math.floor(Date.now() / 1000);
  const combinedScope = "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:DESKTOPDEV01";
  for (const cid of [iosCombined, macCombined]) {
    const id = introspectedIdentity({ ...claims(), client_id: cid, scope: combinedScope, nbf: now - 10, exp: now + 60 }, multiAdmission, now * 1000);
    assert.equal(id.clientId, cid);
    assert.equal(id.combinedProof?.deviceId, "DESKTOPDEV01");
    assert.throws(() => introspectedIdentity({ ...claims(), client_id: cid, scope: "openid urn:matrix:client:api:* urn:matrix:client:device:DESKTOPDEV01", nbf: now - 10, exp: now + 60 }, multiAdmission, now * 1000), MatrixAuthorityError);
    assert.throws(() => introspectedIdentity({ ...claims(), client_id: cid, scope: "openid", nbf: now - 10, exp: now + 60 }, multiAdmission, now * 1000), MatrixAuthorityError);
  }
  assert.throws(() => introspectedIdentity({ ...claims(), client_id: "01M9ASSG4ZZZZZZZZZZZZZZZZZ", scope: combinedScope, nbf: now - 10, exp: now + 60 }, multiAdmission, now * 1000), MatrixAuthorityError);
});

test("cookie/origin/missing token cannot reach the database; provider errors fail closed", async () => {
  for (const [headers, status] of [[{ authorization: "", cookie: "legacy-session=yes" }, 401],
    [{ authorization: "Basic wrong" }, 401], [{ origin: "https://api.example" }, 403]] as const) {
    const f = fixture(); const res = await f.handle(request("GET", undefined, headers), "me");
    assert.equal(res.status, status); assert.equal(f.calls.length, 0);
  }
  for (const options of [{ claims: { ...claims(), active: false } }, { introspectionError: true }]) {
    const f = fixture(options); const res = await f.handle(request(), "me");
    assert.equal(res.status, options.introspectionError ? 503 : 401);
    assert.equal(f.calls.length, 1); assert.doesNotMatch(await res.text(), /secret|token/);
  }
});

test("me resolves the signed-in principal and reads its current audience on every call", async () => {
  let audience = "public";
  const f = fixture({ rpc: async (name) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "roster_policy_effective") return { audience, entries: [] };
    throw new Error(`unexpected RPC ${name}`);
  } });
  for (const [assignment, betaFeatures] of [["public", false], ["internal", true], ["public", false]] as const) {
    audience = assignment;
    const res = await f.handle(request("GET", undefined, { "x-atum-principal": executorId }), "me");
    assert.equal(res.status, 200); assert.equal(res.headers.get("cache-control"), "no-store");
    assert.deepEqual(await res.json(), { ...owner, betaFeatures });
  }
  assert.deepEqual(f.calls, Array.from({ length: 3 }, () => [
    { name: "introspect", args: "test-human" },
    { name: "matrix_resolve_principal", args: { p_issuer: config.issuer, p_subject: owner.subject } },
    { name: "roster_policy_effective", args: { p_owner: principal } },
  ]).flat());
});

test("me collapses matrix_identity_handle + roster_policy_effective into 1 matrix_me_read RPC with exact wire parity", async () => {
  let audience: "public" | "internal" = "internal";
  const calls: Array<{ name: string; args: unknown }> = [];
  const mas: MasAuthority = {
    async introspect(token) {
      calls.push({ name: "introspect", args: token });
      return claims();
    },
    async session() { throw new Error("unused"); },
    async userStatus() { return "active"; },
    async agentUser() { throw new Error("unused"); },
    async userMatrixId() { return "@owner:example"; },
    async userProfile() { return { displayName: "Owner" }; },
  };
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_me_read") {
      return { ...owner, handle: { handle: "owner_handle", generation: 1 }, audience };
    }
    throw new Error(`unexpected RPC ${name}`);
  };
  const handle = matrixDomainHandler(
    { ...config, workPhoneEnabled: true, workPhoneAudience: "internal", workPhoneCapabilitiesRevision: "cap-rev-1" },
    mas,
    rpc,
  );
  const resInternal = await handle(request("GET", undefined, { "x-atum-capabilities": "1" }), "me");
  assert.equal(resInternal.status, 200);
  const bodyInternal = await resInternal.json();
  assert.deepEqual(Object.keys(bodyInternal).sort(), ["betaFeatures", "capabilities", "issuer", "principal", "subject"]);
  assert.equal(bodyInternal.betaFeatures, true);
  assert.equal(bodyInternal.capabilities.account.work_relay.entitled, true);

  audience = "public";
  const resPublic = await handle(request("GET", undefined, { "x-atum-capabilities": "1" }), "me");
  assert.equal(resPublic.status, 200);
  const bodyPublic = await resPublic.json();
  assert.deepEqual(Object.keys(bodyPublic).sort(), ["betaFeatures", "capabilities", "issuer", "principal", "subject"]);
  assert.equal(bodyPublic.betaFeatures, false);
  assert.equal(bodyPublic.capabilities.account.work_relay.entitled, false);

  assert.deepEqual(calls, [
    { name: "introspect", args: "test-human" },
    { name: "matrix_me_read", args: { p_issuer: config.issuer, p_subject: owner.subject } },
    { name: "introspect", args: "test-human" },
    { name: "matrix_me_read", args: { p_issuer: config.issuer, p_subject: owner.subject } },
  ]);
});

test("database outage and suspension never fall back to an empty or replacement identity", async () => {
  for (const error of [Error("database password details"), new MatrixAuthorityError(403)]) {
    const f = fixture({ rpc: async () => { throw error; } });
    const res = await f.handle(request(), "me");
    assert.equal(res.status, error instanceof MatrixAuthorityError ? 403 : 503);
    assert.match(await res.text(), /^\{"error":"matrix_(503|403)"\}$/);
  }
});

test("enrollment commits only MAS session metadata before returning the candidate's main-only credential", async () => {
  const f = fixture(); const res = await f.handle(request("POST", { executorId }), "executor");
  assert.equal(res.status, 200); const result = await res.json();
  assert.deepEqual({ ...result, expiresAt: 0 }, { ...owner, executorId, agentPrincipal: binding.agentPrincipal,
    userId: binding.userId, deviceId: binding.deviceId, accessToken: "test-agent-secret", expiresAt: 0 });
  assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal", "matrix_executor_mas_binding", "userStatus", "matrix_executor_begin", "create", "matrix_executor_finish"]);
  assert.equal(f.calls.at(-1)?.args.p_owner, principal);
  assert.doesNotMatch(JSON.stringify(f.calls.filter(c => c.name.startsWith("matrix_"))), /test-agent-secret|test-human/);
});

test("cancelled/failed finish revokes the received credential and never returns it", async () => {
  for (const fail of [false, true]) {
    const f = fixture({ rpc: async (name) => {
      if (name === "matrix_resolve_principal") return owner;
      if (name === "matrix_agent_identity") return { executorId, agentPrincipal: binding.agentPrincipal,
      userId: binding.userId, deviceId: binding.deviceId, initializer: true };
    if (name === "matrix_executor_begin") return binding;
      if (name === "matrix_executor_finish") { if (fail) throw Error("lost response"); return false; }
    } });
    const res = await f.handle(request("POST", { executorId }), "executor");
    // The Mac's executor routes name the closed reason: the store, not MAS, failed to commit.
    assert.equal(res.status, 503); assert.equal(await res.text(), '{"error":"matrix_503","details":{"reason":"store_unavailable"}}');
    assert.deepEqual(f.calls.slice(-2).map(c => c.name), ["revoke", "matrix_executor_revoked"]);
  }
});

test("unknown provider create does not get a second create or an active DB finish", async () => {
  const f = fixture({ sessionError: true });
  assert.equal((await f.handle(request("POST", { executorId }), "executor")).status, 503);
  assert.equal(f.calls.filter(c => c.name === "create").length, 1);
  assert.equal(f.calls.filter(c => c.name === "matrix_executor_finish").length, 0);
});

test("a lost DB finish preserves the received session after fencing revocation, before terminal cleanup", async () => {
  let revoking = false, recorded = false;
  const f = fixture({ rpc: async (name, args) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_executor_begin") {
      revoking = args.p_action === "revoke";
      return binding;
    }
    if (name === "matrix_executor_finish") {
      if (!revoking) throw Error("DB unavailable before finish committed");
      assert.equal(args.p_operation, operationId);
      assert.equal(args.p_session, "MASsession132");
      recorded = true;
      return false;
    }
    if (name === "matrix_executor_revoked") assert.equal(recorded, true);
  } });
  const res = await f.handle(request("POST", { executorId }), "executor");
  assert.equal(res.status, 503);
  assert.equal(await res.text(), '{"error":"matrix_503","details":{"reason":"store_unavailable"}}');
  assert.deepEqual(f.calls.slice(-4).map(c => c.name),
    ["matrix_executor_begin", "matrix_executor_finish", "revoke", "matrix_executor_revoked"]);
  assert.equal(recorded, true);
});

test("compensation never retries finish if the revocation fence itself failed", async () => {
  const f = fixture({ rpc: async (name, args) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_executor_begin") {
      if (args.p_action === "revoke") throw Error("DB still unavailable for revocation fence");
      return binding;
    }
    if (name === "matrix_executor_finish") throw Error("DB unavailable before finish committed");
  } });
  const res = await f.handle(request("POST", { executorId }), "executor");
  assert.equal(res.status, 503);
  assert.equal(await res.text(), '{"error":"matrix_503","details":{"reason":"store_unavailable"}}');
  assert.equal(f.calls.filter(c => c.name === "matrix_executor_finish").length, 1);
  assert.deepEqual(f.calls.slice(-3).map(c => c.name),
    ["matrix_executor_begin", "revoke", "matrix_executor_revoked"]);
});

test("a lost rotation response revokes its known session without retrying rotation or returning a credential", async () => {
  const f = fixture({ rpc: async (name) => name === "matrix_resolve_principal" ? owner :
    name === "matrix_executor_begin" ? { ...binding, action: "rotate", sessionId: "MASsession132" } : null,
    session: async (action, args) => {
      if (action === "rotate") throw Error("provider response lost after rotation");
      assert.equal(action, "revoke");
      assert.equal(args.sessionId, "MASsession132");
      return null;
    },
  });
  const res = await f.handle(request("POST", { executorId }), "executor");
  assert.equal(res.status, 503);
  assert.equal(await res.text(), '{"error":"matrix_503","details":{"reason":"mas_unavailable"}}');
  assert.deepEqual(f.calls.slice(-4).map(c => c.name),
    ["rotate", "matrix_executor_begin", "revoke", "matrix_executor_revoked"]);
  assert.equal(f.calls.at(-3)?.args.p_action, "revoke");
});

test("revocation closes DB authority before MAS; pending outcomes never pretend success", async () => {
  for (const action of ["revoke", "pending", "done"]) {
    const f = fixture({ rpc: async (name) => name === "matrix_resolve_principal" ? owner :
      name === "matrix_executor_begin" ? { ...binding, action, sessionId: "MASsession132" } : null });
    const res = await f.handle(request("DELETE", { executorId }), "executor");
    assert.equal(res.status, action === "pending" ? 503 : 204);
    assert.equal(f.calls.filter(c => c.name === "revoke").length, action === "revoke" ? 1 : 0);
    if (action === "revoke") assert.deepEqual(f.calls.slice(-3).map(c => c.name), ["matrix_executor_begin", "revoke", "matrix_executor_revoked"]);
  }
});

test("strict bounded input rejects caller-supplied ownership, extra fields and invalid fences", async () => {
  const valid = { operation: "claim", executorId, roomId: "!room:example", eventId: "$event", requestHash: "a".repeat(64), senderDevice: "OWNER" };
  for (const input of [{ ...valid, owner: principal }, { ...valid, payer: principal }, { ...valid, operation: "dispatch" },
    { ...valid, operation: "published", invocationId: operationId, publishedEvent: "not-event" }, { ...valid, senderDevice: "x".repeat(5000) }, null, []]) {
    const f = fixture();
    assert.equal((await f.handle(request("POST", input), "invocation")).status, 400);
    assert.equal(f.calls.filter(c => c.name === "matrix_invocation").length, 0);
  }
  const f = fixture(); assert.equal((await f.handle(request("POST", valid), "invocation")).status, 200);
  assert.deepEqual(f.calls.at(-1), { name: "matrix_invocation", args: { p_owner: principal, p_input: valid } });
  assert.equal((await f.handle(request("POST", { executorId, principal }), "executor")).status, 400);
});

const agentPrincipal = "14400000-0000-4000-8000-000000000001";
function firstSignIn(state: { bound?: boolean; starter?: unknown; ios?: boolean; timeZoneStored?: boolean } = {}) {
  return fixture({ ...(state.ios ? { ios: true } : {}), rpc: async (name, args) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "owner_time_zone_report") return state.timeZoneStored ?? true;
    if (name === "matrix_agent_provision_begin") return state.bound
      ? { state: "bound", agentPrincipal, matrixUser: "@agent-0123456789abcdef0123:example" }
      : { state: "create", username: "agent-0123456789abcdef0123" };
    if (name === "matrix_agent_provision_finish") return { state: "bound", agentPrincipal, matrixUser: args.p_matrix_user };
    if (name === "matrix_starter_grant") return state.starter ?? { state: "granted", amount: 10000000000 };
    return null;
  } });
}

test("first sign-in creates only the reserved agent account for the introspected owner, then the starter grant", async () => {
  const f = firstSignIn();
  const response = await f.handle(request("POST", {}), "assistant");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { agentPrincipal, matrixUser: "@agent-0123456789abcdef0123:example",
    starter: { state: "granted", amount: 10000000000 } });
  assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal", "matrix_agent_provision_begin",
    "agentUser", "matrix_agent_provision_finish", "matrix_starter_grant"]);
  assert.equal(f.calls[3]?.args, "agent-0123456789abcdef0123");
  assert.deepEqual(f.calls[4]?.args, { p_owner: principal, p_issuer: config.issuer, p_mas_user: "01MASAGENT",
    p_matrix_user: "@agent-0123456789abcdef0123:example" });
  assert.deepEqual(f.calls[5]?.args, { p_owner: principal });
});

test("desktop and iOS persist an accepted owner time zone before Main creation", async () => {
  for (const ios of [false, true]) {
    const f = firstSignIn({ ios });
    const response = await f.handle(request("POST", {}, { "Atum-Time-Zone": "America/Los_Angeles" }), "assistant");
    assert.equal(response.status, 200);
    assert.equal(response.headers.get("Atum-Time-Zone-Ack"), null, "the existing ack remains roster-only");
    assert.deepEqual(f.calls.filter(call => call.name === "owner_time_zone_report"), [{
      name: "owner_time_zone_report", args: { p_owner: principal, p_zone: "America/Los_Angeles" },
    }]);
    assert.ok(f.calls.findIndex(call => call.name === "owner_time_zone_report")
      < f.calls.findIndex(call => call.name === "matrix_agent_provision_begin"));
  }
});

test("missing or unknown provisioning zones never invent a value or block idempotent assistant creation", async () => {
  const missing = firstSignIn();
  assert.equal((await missing.handle(request("POST", {}), "assistant")).status, 200);
  assert.ok(!missing.calls.some(call => call.name === "owner_time_zone_report"));

  const unknown = firstSignIn({ timeZoneStored: false });
  assert.equal((await unknown.handle(request("POST", {}, { "Atum-Time-Zone": "Mars/Olympus" }), "assistant")).status, 200);
  assert.ok(unknown.calls.findIndex(call => call.name === "owner_time_zone_report")
    < unknown.calls.findIndex(call => call.name === "matrix_agent_provision_begin"));
  assert.ok(!unknown.calls.some(call => call.name === "owner_time_zone_ready"), "no invented fallback lookup exists");
});

test("a repeat call creates nothing and reports a capped starter grant as deferred", async () => {
  const f = firstSignIn({ bound: true, starter: { state: "deferred" } });
  const response = await f.handle(request("POST", {}), "assistant");
  assert.equal(response.status, 200);
  assert.deepEqual((await response.json()).starter, { state: "deferred" });
  assert.ok(!f.calls.some(c => c.name === "agentUser" || c.name === "matrix_agent_provision_finish"));
});

test("first sign-in accepts no client-chosen identity and no other method", async () => {
  for (const [method, body] of [["POST", { matrixUser: "@someone:example" }], ["POST", { username: "agent-ffffffffffffffffffff" }],
    ["POST", []], ["GET", undefined], ["DELETE", {}]] as const) {
    const f = firstSignIn();
    assert.equal((await f.handle(request(method, body), "assistant")).status, 400);
    assert.ok(!f.calls.some(c => c.name.startsWith("matrix_agent") || c.name === "agentUser"));
  }
  const noJson = firstSignIn();
  assert.equal((await noJson.handle(request("POST", undefined, { "content-type": "text/plain" }), "assistant")).status, 400);
});

test("a failed MAS create or an unexpected ledger answer is a bare 503", async () => {
  const mas = fixture({ rpc: async name => name === "matrix_resolve_principal" ? owner
    : name === "matrix_agent_provision_begin" ? { state: "create", username: "agent-0123456789abcdef0123" } : null,
    agentUser: async () => { throw new MatrixAuthorityError(503); } });
  const failed = await mas.handle(request("POST", {}), "assistant");
  assert.equal(failed.status, 503);
  assert.deepEqual(await failed.json(), { error: "matrix_503" });
  assert.ok(!mas.calls.some(c => c.name === "matrix_agent_provision_finish"));
  const odd = firstSignIn({ starter: { state: "granted-twice" } });
  assert.equal((await odd.handle(request("POST", {}), "assistant")).status, 503);
});

// Many agents per person (0146).
const alfred = "14600000-0000-4000-8000-0000000000a1";
const alfredAssistant = "14600000-0000-4000-8000-0000000000a2";
const requestId = "14600000-0000-4000-8000-0000000000f1";
const alfredEntry = { id: alfredAssistant, principal: alfred, display_name: "Alfred", is_default: false,
  matrixUser: "@agent-00112233445566778899:example" };
function manyAgents(state: { bound?: boolean; retired?: unknown } = {}) {
  return fixture({ rpc: async (name, args) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_agent_create_begin") return state.bound ? { state: "bound", agent: alfredEntry }
      : { state: "create", username: "agent-00112233445566778899", displayName: "Alfred" };
    if (name === "matrix_agent_create_finish") return { state: "bound", agent: { ...alfredEntry, matrixUser: args.p_matrix_user } };
    if (name === "matrix_agent_retire") return state.retired ?? { id: alfredAssistant, status: "retired", executors: [executorId], knownPending: 1 };
    if (name === "matrix_executor_begin" || name === "matrix_agent_executor_begin")
      return args.p_action === "revoke" ? { ...binding, action: "revoke", sessionId: "MASsession146" } : { ...binding, agentPrincipal: args.p_agent ?? binding.agentPrincipal };
    if (name === "matrix_executor_finish") return true;
    if (name === "matrix_invocation_result" || name === "matrix_agent_invocation_result") return { state: "unknown" };
    return null;
  } });
}

test("creating an agent reserves its account per request, names it in MAS, and binds only that account", async () => {
  const f = manyAgents();
  const response = await f.handle(request("POST", { requestId, displayName: "Alfred" }), "agents");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ...alfredEntry, matrixUser: "@agent-00112233445566778899:example" });
  assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal", "matrix_agent_create_begin",
    "agentUser", "matrix_agent_create_finish"]);
  assert.deepEqual(f.calls[2]?.args, { p_owner: principal, p_request: requestId, p_name: "Alfred", p_hire_confirmed: false });
  assert.equal(f.calls[3]?.args, "agent-00112233445566778899");
  assert.deepEqual(f.calls[4]?.args, { p_owner: principal, p_request: requestId, p_issuer: config.issuer,
    p_mas_user: "01MASAGENT", p_matrix_user: "@agent-00112233445566778899:example" });
  const replay = manyAgents({ bound: true });
  assert.equal((await replay.handle(request("POST", { requestId, displayName: "Alfred" }), "agents")).status, 200);
  assert.ok(!replay.calls.some(c => c.name === "agentUser" || c.name === "matrix_agent_create_finish"),
    "a retried request creates nothing");
});

test("creation accepts exactly a request and a name, and a failed MAS create binds nothing", async () => {
  for (const body of [{ requestId }, { displayName: "Alfred" }, { requestId: "not-a-uuid", displayName: "Alfred" },
    { requestId, displayName: 7 },
    { requestId, displayName: "Alfred", owner: principal },
    { requestId, displayName: "Alfred", matrixUser: "@someone:example" }, []]) {
    const f = manyAgents();
    assert.equal((await f.handle(request("POST", body), "agents")).status, 400);
    assert.ok(!f.calls.some(c => c.name.startsWith("matrix_agent")));
  }
  const noJson = manyAgents();
  assert.equal((await noJson.handle(request("POST", undefined, { "content-type": "text/plain" }), "agents")).status, 400);
  const mas = fixture({ rpc: async name => name === "matrix_resolve_principal" ? owner
    : name === "matrix_agent_create_begin" ? { state: "create", username: "agent-00112233445566778899", displayName: "Alfred" } : null,
    agentUser: async () => { throw new MatrixAuthorityError(503); } });
  assert.equal((await mas.handle(request("POST", { requestId, displayName: "Alfred" }), "agents")).status, 503);
  assert.ok(!mas.calls.some(c => c.name === "matrix_agent_create_finish"));
});

test("the third agent is refused with the hire price, and a confirmation plumbs the flag through", async () => {
  const hire = fixture({ rpc: async (name, args) => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_agent_create_begin") throw matrixRpcError({ code: "PT409", message: "hire_required",
      details: JSON.stringify({ price_protons: 60000, price_micro_protons: 60000000000 }) });
    return null;
  } });
  const refused = await hire.handle(request("POST", { requestId, displayName: "Third" }), "agents");
  assert.equal(refused.status, 409);
  assert.deepEqual(await refused.json(), { error: "matrix_409",
    details: { reason: "hire_required", hire: { price_protons: 60000, price_micro_protons: 60000000000 } } });
  assert.ok(!hire.calls.some(c => c.name === "agentUser" || c.name === "matrix_agent_create_finish"));

  const insufficient = fixture({ rpc: async name => {
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_agent_create_begin") throw domainRpcError(name, {
      code: "P0001", message: "ledger_insufficient_protons",
      details: JSON.stringify({ price_protons: 60000, price_micro_protons: 60000000000 }),
    });
    return null;
  } });
  const short = await insufficient.handle(request("POST", {
    requestId, displayName: "Third", hireConfirmed: true,
  }), "agents");
  assert.equal(short.status, 409);
  assert.deepEqual(await short.json(), { error: "matrix_409",
    details: { reason: "hire_insufficient_protons",
      hire: { price_protons: 60000, price_micro_protons: 60000000000 } } });
  assert.ok(!insufficient.calls.some(c => c.name === "agentUser" || c.name === "matrix_agent_create_finish"));

  const confirmed = manyAgents();
  const ok = await confirmed.handle(request("POST", { requestId, displayName: "Third", hireConfirmed: true }), "agents");
  assert.equal(ok.status, 200);
  assert.deepEqual(confirmed.calls.find(c => c.name === "matrix_agent_create_begin")?.args,
    { p_owner: principal, p_request: requestId, p_name: "Third", p_hire_confirmed: true });
});

test("a refused name answers 422 with the rule's code, and creates nothing", async () => {
  const cases: Array<[Parameters<typeof matrixRpcError>[0], string]> = [
    [{ code: "22023", message: "assistant_name_invalid" }, "assistant_name_invalid"],
    [{ code: "22023", message: "assistant_name_reserved" }, "assistant_name_reserved"],
    [{ code: "23505", message: "assistant_name_taken" }, "assistant_name_taken"],
    [{ code: "23514", message: 'new row for relation "assistants" violates check constraint "assistants_display_name_valid"' },
      "assistant_name_invalid"],
  ];
  for (const displayName of ["x".repeat(41), "   ", "Moon 2", "lan anh"]) {
    for (const [sqlError, code] of cases) {
      const f = fixture({ rpc: async name => {
        if (name === "matrix_resolve_principal") return owner;
        if (name === "matrix_agent_create_begin") throw matrixRpcError(sqlError);
        return null;
      } });
      const response = await f.handle(request("POST", { requestId, displayName }), "agents");
      assert.equal(response.status, 422);
      assert.deepEqual(await response.json(), { error: code });
      assert.ok(!f.calls.some(c => c.name === "agentUser" || c.name === "matrix_agent_create_finish"));
    }
  }
  // Length is the database's to judge, in code points after normalizing: "Lan" and 37 emoji
  // are 40 code points but 77 UTF-16 code units.
  const long = `Lan${"🐱".repeat(37)}`;
  const emoji = manyAgents();
  assert.equal((await emoji.handle(request("POST", { requestId, displayName: long }), "agents")).status, 200);
  assert.equal(emoji.calls[2]?.args.p_name, long);
});

test("retiring an agent stops it in the database first, then revokes its executors' MAS sessions", async () => {
  const f = manyAgents();
  const response = await f.handle(request("DELETE"), { kind: "agent", id: alfredAssistant, action: "retire" });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { id: alfredAssistant, status: "retired", sessionCleanup: "complete" });
  assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal", "matrix_agent_retire",
    "matrix_executor_begin", "revoke", "matrix_executor_revoked"]);
  assert.deepEqual(f.calls[2]?.args, { p_owner: principal, p_assistant: alfredAssistant });
  assert.deepEqual(f.calls.at(-1)?.args, { p_owner: principal, p_executor: executorId, p_session: "MASsession146" });
  const failing = fixture({ sessionError: true, rpc: async (name, args) => name === "matrix_resolve_principal" ? owner
    : name === "matrix_agent_retire" ? { id: alfredAssistant, status: "retired", executors: [executorId], knownPending: 1 }
    : name === "matrix_executor_begin" ? { ...binding, action: "revoke", sessionId: "MASsession146", p: args } : null });
  const unconfirmed = await failing.handle(request("DELETE"), { kind: "agent", id: alfredAssistant, action: "retire" });
  assert.equal(unconfirmed.status, 200, "the committed retirement stands");
  assert.equal((await unconfirmed.json()).sessionCleanup, "unconfirmed");
  for (const [method, body, id] of [["POST", undefined, alfredAssistant], ["DELETE", {}, alfredAssistant],
    ["DELETE", undefined, "not-a-uuid"]] as const) {
    const denied = manyAgents();
    assert.equal((await denied.handle(request(method, body), { kind: "agent", id, action: "retire" })).status, 400);
    assert.ok(!denied.calls.some(c => c.name === "matrix_agent_retire"));
  }
  const more = manyAgents({ retired: { id: alfredAssistant, status: "retired", executors: [executorId], knownPending: 9 } });
  const partial = await more.handle(request("DELETE"), { kind: "agent", id: alfredAssistant, action: "retire" });
  assert.equal((await partial.json()).sessionCleanup, "pending", "a repeated DELETE continues the rest");
  for (const retired of [{ id: alfredAssistant, status: "active", executors: [], knownPending: 0 },
    { id: alfredAssistant, status: "retired", executors: Array(9).fill(executorId), knownPending: 9 },
    { id: alfredAssistant, status: "retired", executors: [executorId], knownPending: 0 }]) {
    const odd = manyAgents({ retired });
    assert.equal((await odd.handle(request("DELETE"), { kind: "agent", id: alfredAssistant, action: "retire" })).status, 503);
  }
});

test("retirement accepts an actually empty HTTP DELETE through Next's Node adapter", async t => {
  const f = manyAgents();
  const server = createServer(async (incoming, outgoing) => {
    try {
      const adapted = NextRequestAdapter.fromNodeNextRequest(new NodeNextRequest(incoming), new AbortController().signal);
      assert.notEqual(adapted.body, null, "Next represents an empty DELETE with a body stream");
      const response = await f.handle(adapted, { kind: "agent", id: alfredAssistant, action: "retire" });
      outgoing.writeHead(response.status, Object.fromEntries(response.headers));
      outgoing.end(await response.text());
    } catch (error) { outgoing.destroy(error as Error); }
  });
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise<void>((resolve, reject) => {
    server.close(error => error ? reject(error) : resolve());
    server.closeAllConnections();
  }));
  const address = server.address();
  assert.ok(address && typeof address !== "string");
  const response = await fetch(`http://127.0.0.1:${address.port}/api/matrix/v1/agents/${alfredAssistant}`, {
    method: "DELETE", headers: { authorization: "Bearer test-human" }, signal: AbortSignal.timeout(5000),
  });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { id: alfredAssistant, status: "retired", sessionCleanup: "complete" });
});

test("renewal validates the assistant resource UUID before charging", async () => {
  const invalid = manyAgents();
  const response = await invalid.handle(
    request("POST", { requestId }),
    { kind: "agent", id: "not-a-uuid", action: "renew" },
  );
  assert.equal(response.status, 400);
  assert.ok(!invalid.calls.some(call => call.name === "agent_hire_renew"));
});

test("retirement refuses non-empty or unreadable bodies before mutating the agent", async () => {
  for (const body of [" ", "{}", "x".repeat(65536), new ReadableStream({
    start(controller) { controller.error(new Error("broken request")); },
  })]) {
    const f = manyAgents();
    const input = new Request("https://api.example/api/matrix/v1/agents/test", {
      method: "DELETE", headers: { authorization: "Bearer test-human" }, body,
      ...(typeof body === "string" ? {} : { duplex: "half" }),
    });
    assert.equal((await f.handle(input, { kind: "agent", id: alfredAssistant, action: "retire" })).status, 400);
    assert.ok(!f.calls.some(c => c.name === "matrix_agent_retire"));
  }
});

test("retirement authenticates before inspecting an invalid body", async () => {
  const f = manyAgents();
  const input = new Request("https://api.example/api/matrix/v1/agents/test", {
    method: "DELETE", body: "not empty",
  });
  assert.equal((await f.handle(input, { kind: "agent", id: alfredAssistant, action: "retire" })).status, 401);
  assert.deepEqual(f.calls, []);
  assert.equal(input.bodyUsed, false);
  await input.body?.cancel();
});

test("retirement accepts zero-byte chunks but cancels at the first actual byte", async () => {
  for (const nonempty of [false, true]) {
    let cancelled = false;
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(new Uint8Array(0));
        if (nonempty) controller.enqueue(new Uint8Array([1]));
        else controller.close();
      },
      cancel() { cancelled = true; },
    });
    const input = new Request("https://api.example/api/matrix/v1/agents/test", {
      method: "DELETE", headers: { authorization: "Bearer test-human" }, body,
      ...{ duplex: "half" },
    });
    const f = manyAgents();
    assert.equal((await f.handle(input, { kind: "agent", id: alfredAssistant, action: "retire" })).status,
      nonempty ? 400 : 200);
    assert.equal(f.calls.some(c => c.name === "matrix_agent_retire"), !nonempty);
    if (nonempty) assert.ok(cancelled, "reject without waiting for an unbounded payload to finish");
  }
});

test("enrollment and recovery may name the agent; without one they mean the default agent as before", async () => {
  const named = manyAgents();
  const enrolled = await named.handle(request("POST", { executorId, agentPrincipal: alfred }), "executor");
  assert.equal(enrolled.status, 200);
  assert.equal((await enrolled.json()).agentPrincipal, alfred);
  assert.deepEqual(named.calls.find(c => c.name === "matrix_agent_executor_begin")?.args,
    { p_owner: principal, p_executor: executorId, p_action: "enroll", p_agent: alfred });
  const plain = manyAgents();
  assert.equal((await plain.handle(request("POST", { executorId }), "executor")).status, 200);
  assert.ok(plain.calls.some(c => c.name === "matrix_executor_begin") && !plain.calls.some(c => c.name === "matrix_agent_executor_begin"));
  for (const body of [{ executorId, agentPrincipal: "not-a-uuid" }, { executorId, agentPrincipal: alfred, extra: 1 }]) {
    const denied = manyAgents();
    assert.equal((await denied.handle(request("POST", body), "executor")).status, 400);
  }
  const deleteNamed = manyAgents();
  assert.equal((await deleteNamed.handle(request("DELETE", { executorId, agentPrincipal: alfred }), "executor")).status, 400,
    "revocation takes the agent from the executor");

  const recovery = { operation: "recover", roomId: "!room:example", eventId: "$event", requestHash: "a".repeat(64) };
  const recovered = manyAgents();
  assert.equal((await recovered.handle(request("POST", { ...recovery, agentPrincipal: alfred }), "invocation")).status, 200);
  assert.deepEqual(recovered.calls.at(-1), { name: "matrix_agent_invocation_result", args: { p_owner: principal, p_agent: alfred,
    p_room: recovery.roomId, p_event: recovery.eventId, p_request_hash: recovery.requestHash } });
  const badAgent = manyAgents();
  assert.equal((await badAgent.handle(request("POST", { ...recovery, agentPrincipal: "x" }), "invocation")).status, 400);
});

test("native capability probe is exact, authenticated and has no enrollment side effect", async () => {
  const f = fixture({ rpc: async name => name === "matrix_resolve_principal" ? owner : { protocol: 2, hostDevice: true } });
  const response = await f.handle(request(), "local-executor-capabilities");
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { protocol: 2, hostDevice: true });
  assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal", "matrix_local_executor_capabilities"]);
  for (const req of [request("POST", {}), request("GET", undefined, { cookie: "session=x" }),
    request("GET", undefined, { "x-atum-principal": principal }),
    new Request("https://api.example/api/matrix/v1/local-hermes/capabilities?executor=x", { headers: { authorization: "Bearer test-human" } })]) {
    const bad = fixture();
    assert.equal((await bad.handle(req, "local-executor-capabilities")).status, 400);
    assert.ok(!bad.calls.some(c => c.name === "matrix_local_executor_capabilities"));
  }
  assert.equal((await fixture().handle(request("GET", undefined, { origin: "https://browser.example" }), "local-executor-capabilities")).status, 403);
  for (const result of [null, { protocol: 2 }, { protocol: 2, hostDevice: false }, { protocol: 2, hostDevice: true, enabled: true }]) {
    const bad = fixture({ rpc: async name => name === "matrix_resolve_principal" ? owner : result });
    assert.equal((await bad.handle(request(), "local-executor-capabilities")).status, 503);
  }
});

test("only native POST enrollment gains the printable creation-bound hostDevice field", async () => {
  for (const agentPrincipal of [undefined, binding.agentPrincipal]) {
    const f = fixture({ rpc: async name => name === "matrix_resolve_principal" ? owner
      : name === "matrix_local_executor_begin" ? binding : name === "matrix_executor_finish" ? true : null });
    const body = { executorId, hostDevice: "HUMAN-MAC", ...(agentPrincipal ? { agentPrincipal } : {}) };
    assert.equal((await f.handle(request("POST", body), "executor")).status, 200);
    assert.deepEqual(f.calls.find(c => c.name === "matrix_local_executor_begin")?.args,
      { p_owner: principal, p_executor: executorId, p_action: "enroll", p_agent: agentPrincipal ?? null, p_host_device: "HUMAN-MAC" });
  }
  for (const hostDevice of ["", "device with space", "\n", "x".repeat(256), 42, null]) {
    const f = fixture();
    assert.equal((await f.handle(request("POST", { executorId, hostDevice }), "executor")).status, 400);
    assert.ok(!f.calls.some(c => c.name.endsWith("executor_begin")));
  }
  assert.equal((await fixture().handle(request("DELETE", { executorId, hostDevice: "HUMAN-MAC" }), "executor")).status, 400);
});


test("native Groups input uses the existing applied-budget handshake and exact owner RPC", async () => {
  const group = {mode:'meeting',dailyTurns:30,chain:{origin:'$origin',parent:'$parent',depth:1}};
  const input = {operation:'claim',executorId,roomId:'!room:example',eventId:'$event',requestHash:'a'.repeat(64),senderDevice:'OWNER',group};
  const rpc: Rpc = async name => name === 'matrix_resolve_principal' ? owner :
    name === 'matrix_group_budget_capabilities' ? {version:1} : {state:'claimed'};
  const f = fixture({rpc});
  assert.equal((await f.handle(request('POST', input), 'invocation')).status, 200);
  assert.deepEqual(f.calls.at(-1), {name:'matrix_invocation',args:{p_owner:principal,p_input:input}});
  for (const invalid of [null,[],{...group,mode:'private'},{...group,dailyTurns:201},{...group,dailyTurns:0},
    {...group,dailyTurns:'30'},{...group,owner:principal},{...group,mode:'shared'},
    {...group,chain:{...group.chain,depth:4}}, {...group,chain:{...group.chain,verified:true}},
    {...group,chain:{...group.chain,parent:'$'}}]) {
    const denied = fixture({rpc});
    assert.equal((await denied.handle(request('POST',{...input,group:invalid}),'invocation')).status,400);
    assert.ok(!denied.calls.some(call => call.name === 'matrix_invocation'));
  }
});

test("unapplied budget refuses Groups without changing private routes or requiring new SQL", async () => {
  const input = {operation:'claim',executorId,roomId:'!room:example',eventId:'$event',requestHash:'a'.repeat(64),senderDevice:'OWNER'};
  const f = fixture({rpc: async name => name === 'matrix_resolve_principal' ? owner :
    name === 'matrix_group_budget_capabilities' ? undefined : {state:'claimed'}});
  const refused = await f.handle(request('POST',{...input,group:{mode:'meeting'}}),'invocation');
  assert.equal(refused.status,503);
  assert.deepEqual(await refused.json(),{error:'matrix_503',details:{reason:'group_budget_unavailable'}});
  assert.ok(!f.calls.some(call => call.name === 'matrix_invocation'));
  assert.equal((await f.handle(request('POST',input),'invocation')).status,200);
  assert.equal(f.calls.filter(call => call.name === 'matrix_group_budget_capabilities').length,1);
});

test("room cap is a closed refusal without guessed retry timing or SQL detail", async () => {
  const cap = matrixRpcError({code:'PT429',message:'room_cap',details:'room_cap'});
  assert.equal(cap.status,429); assert.equal(cap.reason,'room_cap'); assert.equal(cap.retryAfterSeconds,undefined);
  for (const error of [{code:'PT429',message:'room_cap',details:'private SQL text'},
    {code:'PT429',message:'other',details:'room_cap'}, {code:'P0001',message:'room_cap',details:'room_cap'}])
    assert.notEqual(matrixRpcError(error).reason,'room_cap');
  const f = fixture({rpc: async name => {
    if (name === 'matrix_resolve_principal') return owner;
    if (name === 'matrix_invocation') throw cap;
    return {version:1};
  }});
  const response = await f.handle(request('POST',{operation:'claim',executorId,roomId:'!room:example',eventId:'$event',
    requestHash:'a'.repeat(64),senderDevice:'OWNER',group:{mode:'meeting'}}),'invocation');
  assert.equal(response.status,429); assert.equal(response.headers.get('retry-after'),null);
  assert.deepEqual(await response.json(),{error:'matrix_429',details:{reason:'room_cap'}});
});

test('pet roaming reads only the authenticated MAS owner and never writes or seeds', async () => {
  const f = fixture({ rpc: async (name,args) => name === 'matrix_resolve_principal' ? owner
    : name === 'matrix_pet_roaming_read' ? { owner: args.p_owner, revision: 3, petRoaming: false } : null });
  const response = await f.handle(request(), 'pet-roaming');
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { owner: principal, revision: 3, petRoaming: false });
  assert.deepEqual(f.calls.map(c => c.name), ['introspect','matrix_resolve_principal','matrix_pet_roaming_read']);
  assert.deepEqual(f.calls.at(-1)?.args, { p_owner: principal });
});
test('pet roaming rejects caller targets, cookies, writes and inactive credentials', async () => {
  for (const req of [request('POST',{}), request('GET',undefined,{ cookie: 'synthetic' }),
    request('GET',undefined,{ 'x-atum-principal': principal }),
    new Request('https://api.example/api/matrix/v1/preferences/pet-roaming?owner=foreign',{headers:{authorization:'Bearer test-human'}})]) {
    const f = fixture();
    assert.equal((await f.handle(req,'pet-roaming')).status,400);
    assert.ok(!f.calls.some(c=>c.name==='matrix_pet_roaming_read'));
  }
  assert.equal((await fixture({claims:{...claims(),active:false}}).handle(request(),'pet-roaming')).status,401);
});
test('pet roaming rejects malformed or foreign owner server projections', async () => {
  for (const value of [{owner:'foreign',revision:3,petRoaming:false},{owner:principal,revision:-1,petRoaming:false},
    {owner:principal,revision:3,petRoaming:'false'},{owner:principal,revision:3,petRoaming:false,extra:true}]) {
    const f = fixture({rpc:async name=>name==='matrix_resolve_principal'?owner:value});
    assert.equal((await f.handle(request(),'pet-roaming')).status,503);
  }
});
