import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError, matrixDomainHandler, type MasAuthority, type MatrixResource } from "./matrix-authority.ts";
import { publishesUnavailableReason } from "./matrix-503-log.ts";

const id = (n: number) => `15600000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const owner = { issuer: "https://mas.example/", subject: "MAShuman", principal: id(1) };
const executorId = id(2), agent = id(3), app = id(4), version = id(5), invocationId = id(6);
const canonical = { issuer: owner.issuer, masUser: "MASagent", agentPrincipal: agent, appId: null };
const invocation = { executorId, roomId: "!room:example", eventId: "$event", requestHash: "a".repeat(64), senderDevice: "OWNER" };
const proxy = (action: "executor" | "invocation" | "turn"): MatrixResource => ({ kind: "app-proxy", slug: "river", action });
const request = (body?: unknown, method = "POST") => new Request("https://api.example/api/matrix/v1/test", {
  method, headers: { authorization: "Bearer fixture-human", ...(body === undefined ? {} : { "content-type": "application/json" }) },
  ...(body === undefined ? {} : { body: JSON.stringify(body) }),
});
function fixture(options: { status?: MasAuthority["userStatus"]; canonical?: Record<string, unknown>;
  begin?: Record<string, unknown>; lookupDenied?: boolean; suspension?: unknown } = {}) {
  const calls: Array<{ name: string; args: any }> = [];
  const executors = new Set<string>();
  const handle = matrixDomainHandler({ issuer: owner.issuer, nativeClientId: "native" }, {
    async introspect() { return { active: true, client_id: "native", token_type: "access_token", scope: "openid",
      sub: owner.subject, nbf: Date.now() / 1000 - 1, exp: Date.now() / 1000 + 60 }; },
    async userStatus(binding) {
      calls.push({ name: "status", args: binding });
      return options.status ? options.status(binding) : "active";
    },
    async session(action, binding) {
      calls.push({ name: `session:${action}`, args: binding });
      return { data: { id: "Session156", attributes: { access_token: "fixture-secret",
        expires_at: new Date(Date.now() + 3500000).toISOString() } } };
    },
    async agentUser() { throw new Error("unexpected provisioning"); },
  }, async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_executor_mas_binding" || name === "matrix_app_provider_mas_binding") {
      if (options.lookupDenied) throw new MatrixAuthorityError(403);
      return { ...canonical, appId: args.p_app ?? null, ...options.canonical };
    }
    if (name === "matrix_suspend_mas_participant") return options.suspension ?? true;
    if (["matrix_executor_begin", "matrix_agent_executor_begin", "matrix_app_executor_begin"].includes(name)) {
      executors.add(args.p_executor as string);
      return { ...canonical, action: args.p_action === "revoke" ? "revoke" : "create", operationId: id(7),
        sessionId: "Session156", deviceId: "DEVICE", userId: "@agent:example",
        ...(args.p_app ? { appId: app, appVersionId: version, installationId: id(8), linkEpoch: 1 } : {}), ...options.begin };
    }
    if (name === "matrix_executor_finish") return true;
    if (name === "matrix_app_proxy_provision_begin") return { state: "bound", agentPrincipal: agent, matrixUser: "@agent:example" };
    if (name === "matrix_agent_retire") return { status: "retired", executors: [], knownPending: 0 };
    if (name === "matrix_app_proxy_revocations") return { executors: [], knownPending: 0, unknownPending: 0 };
    return { state: "completed" };
  }, async () => ({ state: "unlinked" }), undefined, {
    enabled: () => true, knownAppId: () => app, resolveVersion: async () => ({ appId: app, appVersionId: version }),
    async turn() { calls.push({ name: "provider", args: null }); return { text: "answer" }; },
  }, async () => [], () => {});
  return { handle, calls, executors };
}
const admissions: Array<{ name: string; resource: MatrixResource; body: unknown; authority: string }> = [
  { name: "enroll", resource: "executor", body: { executorId }, authority: "matrix_executor_begin" },
  { name: "initialize", resource: "agent-identity", body: { executorId }, authority: "matrix_agent_identity" },
  { name: "acquire/renew", resource: "lease", body: { executorId, operation: "acquire", protocol: 2, leaseToken: id(9) }, authority: "matrix_executor_lease" },
  ...["claim", "dispatch"].map(operation => ({ name: operation, resource: "invocation" as const,
    body: { ...invocation, operation, invocationId }, authority: "matrix_invocation" })),
  { name: "proxy enroll", resource: proxy("executor"), body: { executorId, appVersionId: version, disclosureAccepted: true }, authority: "matrix_app_executor_begin" },
  ...["claim", "dispatch"].map(operation => ({ name: `proxy ${operation}`, resource: proxy("invocation"),
    body: { ...invocation, operation, invocationId }, authority: "matrix_app_invocation" })),
  { name: "provider send", resource: proxy("turn"), body: { invocationId, text: "hello", mentionedUserIds: ["@agent:example"] }, authority: "provider" },
];
test("locked/deactivated MAS agents and proxies are canonically suspended before every positive authority point", async () => {
  for (const status of ["locked", "deactivated"] as const) for (const route of admissions) {
    const f = fixture({ status: async () => status });
    const response = await f.handle(request(route.body), route.resource);
    assert.equal(response.status, 403, `${route.name} ${status}`);
    assert.deepEqual(await response.json(), { error: "matrix_403" });
    assert.deepEqual(f.calls.find(c => c.name === "status")?.args, { issuer: owner.issuer, masUser: canonical.masUser });
    assert.deepEqual(f.calls.at(-1), { name: "matrix_suspend_mas_participant", args: {
      p_owner: owner.principal, p_agent: agent, p_issuer: owner.issuer, p_mas_user: canonical.masUser,
    } });
    assert.ok(!f.calls.some(c => c.name === route.authority || c.name.startsWith("session:")), route.name);
  }
});
test("MAS outages and malformed status fail closed without suspending or mutating admission", async () => {
  for (const [status, reason] of [[async () => { throw new Error("private upstream detail"); }, "mas_unavailable"],
    [async () => "unknown" as any, "binding_invalid"]] as const) {
    for (const route of admissions) {
      const f = fixture({ status });
      const response = await f.handle(request(route.body), route.resource);
      assert.equal(response.status, 503, route.name);
      // The Mac's executor routes name the closed reason (R6); the app proxies keep the bare 503.
      assert.equal(await response.text(), publishesUnavailableReason(route.resource)
        ? `{"error":"matrix_503","details":{"reason":"${reason}"}}` : '{"error":"matrix_503"}', route.name);
      assert.ok(!f.calls.some(c => c.name === route.authority || c.name === "matrix_suspend_mas_participant" || c.name.startsWith("session:")), route.name);
      assert.equal(f.executors.size, 0);
    }
  }
});
test("an enrollment status outage leaves the same UUID retryable; status is not cached", async () => {
  let reads = 0;
  const f = fixture({ status: async () => { if (++reads === 1) throw new Error("unavailable"); return "active"; } });
  assert.equal((await f.handle(request({ executorId }), "executor")).status, 503);
  assert.equal(f.executors.size, 0);
  assert.equal((await f.handle(request({ executorId }), "executor")).status, 200);
  assert.deepEqual([...f.executors], [executorId]);
  assert.equal(reads, 2);
  assert.equal(f.calls.filter(c => c.name === "session:create").length, 1);
  const names = f.calls.map(c => c.name);
  assert.ok(names.lastIndexOf("status") < names.indexOf("matrix_executor_begin"));
});
test("an already-issued executor is checked freshly each time, and unlock never auto-restores", async () => {
  let checks = 0;
  const f = fixture({ status: async () => ++checks === 1 ? "active" : "locked" });
  assert.equal((await f.handle(request(admissions[2]!.body), "lease")).status, 200);
  assert.equal((await f.handle(request(admissions[2]!.body), "lease")).status, 403);
  assert.equal(checks, 2);
  assert.equal(f.calls.filter(c => c.name === "matrix_executor_lease").length, 1);
  assert.ok(!f.calls.some(c => /restore|unlock|resume/.test(c.name)));
});
test("canonical lookup refusal and identity/begin mismatches never issue a session or suspend a human", async () => {
  const denied = fixture({ lookupDenied: true });
  assert.equal((await denied.handle(request({ executorId }), "executor")).status, 403);
  assert.ok(!denied.calls.some(c => c.name === "status"));
  for (const patch of [{ issuer: "https://foreign.example/" }, { masUser: "../human" }, { agentPrincipal: owner.subject }, { appId: undefined }]) {
    const f = fixture({ canonical: patch });
    assert.equal((await f.handle(request({ executorId }), "executor")).status, 503);
    assert.ok(!f.calls.some(c => c.name === "status" || c.name === "matrix_suspend_mas_participant" || c.name.startsWith("session:")));
  }
  for (const patch of [{ masUser: "MASother" }, { agentPrincipal: id(99) }, { appId: app }]) {
    const f = fixture({ begin: patch });
    assert.equal((await f.handle(request({ executorId }), "executor")).status, 503);
    assert.ok(!f.calls.some(c => c.name.startsWith("session:") || c.name === "matrix_executor_finish"));
  }
  const unconfirmed = fixture({ status: async () => "locked", suspension: false });
  assert.equal((await unconfirmed.handle(request({ executorId }), "executor")).status, 503);
});
test("provider read uses only the existing owner/app/fence tuple, not a client executor or MAS identity", async () => {
  const f = fixture();
  assert.equal((await f.handle(request(admissions.at(-1)!.body), proxy("turn"))).status, 200);
  assert.deepEqual(f.calls.find(c => c.name === "matrix_app_provider_mas_binding")?.args,
    { p_owner: owner.principal, p_app: app, p_invocation: invocationId });
  assert.ok(f.calls.findIndex(c => c.name === "status") < f.calls.findIndex(c => c.name === "provider"));
});
test("cleanup, completion, publication, recovery and status reads never need the new operator status read", async () => {
  const routes: Array<{ resource: MatrixResource; body?: unknown; method?: string }> = [
    { resource: "executor", body: { executorId }, method: "DELETE" },
    { resource: "lease", body: { operation: "release", executorId } },
    ...["complete", "published"].map(operation => ({ resource: "invocation" as const,
      body: { ...invocation, operation, invocationId, ...(operation === "published" ? { publishedEvent: "$reply" } : {}) } })),
    { resource: "invocation", body: { operation: "recover", roomId: invocation.roomId, eventId: invocation.eventId, requestHash: invocation.requestHash } },
    { resource: proxy("executor"), body: { executorId }, method: "DELETE" },
    ...["complete", "published"].map(operation => ({ resource: proxy("invocation"),
      body: { ...invocation, operation, invocationId, ...(operation === "published" ? { publishedEvent: "$reply" } : {}) } })),
    { resource: proxy("invocation"), body: { operation: "recover", roomId: invocation.roomId, eventId: invocation.eventId, requestHash: invocation.requestHash } },
    { resource: { kind: "agent", id: id(10), action: "retire" }, method: "DELETE" },
    { resource: { kind: "app", slug: "river", action: "disconnect" }, body: {} },
    { resource: "me", method: "GET" }, { resource: "agents", method: "GET" },
  ];
  for (const route of routes) {
    const f = fixture({ status: async () => { throw new Error("status read must be unused"); } });
    const response = await f.handle(request(route.body, route.method), route.resource);
    assert.ok([200, 204].includes(response.status), JSON.stringify(route));
    assert.ok(!f.calls.some(c => c.name === "status" || c.name.endsWith("mas_binding") || c.name === "matrix_suspend_mas_participant"));
  }
});
