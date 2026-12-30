import assert from "node:assert/strict";
import { test } from "node:test";
import { MatrixAuthorityError, matrixDomainHandler, type MatrixResource, type Rpc } from "./matrix-authority.ts";

// Public launch G4-09·DA: forged identities and stale sessions can't run tools anywhere in
// the domain's authority. Every route the native domain handler serves (/api/matrix/v1),
// table-driven. The browser claim handoff and the app servers' launch redeem and session
// checks have their own handlers; the session log audits them. Here a forged or stale token never
// reaches the database or a module; a browser origin is refused before MAS; a suspended
// principal stops at resolution; nothing a client sends names the owner; a withdrawn
// executor is refused; and MAS is asked again on every call.
const id = (n: number) => `15300000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const config = { issuer: "https://mas.example/", nativeClientId: "native" };
const owner = { issuer: config.issuer, subject: "MAS-owner", principal: id(1) };
const stranger = id(2), executorId = id(3), agent = id(4), assistant = id(5), app = id(6), version = id(7), invocationId = id(8);
const now = () => Date.now() / 1000;
const live = { active: true, client_id: "native", token_type: "access_token", scope: "openid", sub: owner.subject,
  nbf: now() - 10, exp: now() + 300 };
const claim = { operation: "claim", executorId, roomId: "!room:example", eventId: "$event", requestHash: "a".repeat(64),
  senderDevice: "OWNER-PHONE" };
const recover = { operation: "recover", roomId: "!room:example", eventId: "$event", requestHash: "a".repeat(64) };

// Every route the domain serves, with a request it accepts.
interface Route { name: string; resource: MatrixResource; method: string; body?: unknown }
const agentResource = (action: "definition" | "pet" | "retire") => ({ kind: "agent", id: assistant, action }) as MatrixResource;
const appResource = (action: "connection" | "connect" | "confirm" | "disconnect" | "manifest" | "launch") =>
  ({ kind: "app", slug: "river", action }) as MatrixResource;
const proxy = (action: "executor" | "invocation" | "turn") => ({ kind: "app-proxy", slug: "river", action }) as MatrixResource;
const routes: Route[] = [
  { name: "GET /me", resource: "me", method: "GET" },
  { name: "POST /assistant", resource: "assistant", method: "POST", body: {} },
  { name: "POST /local-hermes", resource: "executor", method: "POST", body: { executorId } },
  { name: "POST /local-hermes (named agent)", resource: "executor", method: "POST", body: { executorId, agentPrincipal: agent } },
  { name: "DELETE /local-hermes", resource: "executor", method: "DELETE", body: { executorId } },
  { name: "POST /local-hermes/identity", resource: "agent-identity", method: "POST", body: { executorId } },
  { name: "POST /local-hermes/lease", resource: "lease", method: "POST", body: { operation: "acquire", executorId } },
  { name: "POST /local-hermes/invocations (claim)", resource: "invocation", method: "POST", body: claim },
  { name: "POST /local-hermes/invocations (recover)", resource: "invocation", method: "POST", body: recover },
  { name: "GET /agents", resource: "agents", method: "GET" },
  { name: "POST /agents", resource: "agents", method: "POST", body: { requestId: id(9), displayName: "Second" } },
  { name: "DELETE /agents/{id}", resource: agentResource("retire"), method: "DELETE" },
  { name: "GET /agents/{id}/definition", resource: agentResource("definition"), method: "GET" },
  { name: "GET /agents/{id}/pet", resource: agentResource("pet"), method: "GET" },
  { name: "GET /work/pet", resource: { kind: "work", action: "pet" }, method: "GET" },
  { name: "PUT /work/pet", resource: { kind: "work", action: "pet" }, method: "PUT",
    body: { expected_revision: 0, pet: { ref: null, enabled: false, scale: 1 } } },
  { name: "GET /work/pets", resource: { kind: "work", action: "pets" }, method: "GET" },
  { name: "POST /work/pets/visit", resource: { kind: "work", action: "pets-visit" }, method: "POST", body: {} },
  { name: "GET /agents/{id}/skills/{sha}", resource: { kind: "agent", id: assistant, action: "skill", sha256: "b".repeat(64) }, method: "GET" },
  { name: "GET /apps", resource: "apps", method: "GET" },
  { name: "GET /apps/{slug}/connection", resource: appResource("connection"), method: "GET" },
  { name: "POST /apps/{slug}/connect", resource: appResource("connect"), method: "POST",
    body: { redirect_uri: `http://127.0.0.1:54321/atum/app-link/${"C".repeat(43)}` } },
  { name: "POST /apps/{slug}/disconnect", resource: appResource("disconnect"), method: "POST", body: {} },
  { name: "GET /apps/{slug}/manifest", resource: appResource("manifest"), method: "GET" },
  { name: "POST /apps/{slug}/proxy", resource: proxy("executor"), method: "POST",
    body: { executorId, appVersionId: version, disclosureAccepted: true } },
  { name: "DELETE /apps/{slug}/proxy", resource: proxy("executor"), method: "DELETE", body: { executorId } },
  { name: "POST /apps/{slug}/proxy/invocations", resource: proxy("invocation"), method: "POST", body: claim },
  { name: "POST /apps/{slug}/proxy/turns", resource: proxy("turn"), method: "POST",
    body: { invocationId, text: "hello", mentionedUserIds: ["@river:example"] } },
];

const audienceRoutes: Route[] = [
  { name: "GET /audience", resource: { kind: "audience", id: agent, action: "settings" }, method: "GET" },
  { name: "POST /audience", resource: { kind: "audience", id: agent, action: "settings" }, method: "POST" },
  { name: "GET /audience/preview", resource: { kind: "audience", id: agent, action: "preview" }, method: "GET" },
  { name: "POST /audience/preview", resource: { kind: "audience", id: agent, action: "preview" }, method: "POST" },
  { name: "GET /audience/proposals", resource: { kind: "audience", id: agent, action: "proposals" }, method: "GET" },
  { name: "POST /audience/approve", resource: { kind: "audience", id: agent, action: "approve", cardId: id(8) }, method: "POST" },
  { name: "POST /audience/decline", resource: { kind: "audience", id: agent, action: "decline", cardId: id(8) }, method: "POST" },
  { name: "GET /audience/requests", resource: { kind: "audience", id: agent, action: "requests" }, method: "GET" },
  { name: "POST /audience/reply", resource: { kind: "audience", id: agent, action: "reply", cardId: id(8) }, method: "POST" },
];

function fixture(options: { introspection?: unknown; rpc?: Rpc } = {}) {
  const calls: Array<{ name: string; args: any }> = [];
  const owners: Array<{ module: string; owner: unknown }> = [];
  const mas = {
    async userStatus() { calls.push({ name: "mas_status", args: null }); return "active" as const; },
    async introspect() { calls.push({ name: "introspect", args: null }); return options.introspection ?? live; },
    async session(action: string, binding: unknown) {
      calls.push({ name: `mas_${action}`, args: binding });
      return action === "revoke" ? null : { data: { id: "Session153", attributes: { access_token: "test-agent-secret",
        expires_at: new Date(Date.now() + 3_500_000).toISOString() } } };
    },
    async agentUser(username: string) { calls.push({ name: "mas_user", args: username }); return { id: "01MAS", matrixUser: `@${username}:example` }; },
  };
  const binding = { issuer: owner.issuer, action: "create", operationId: id(10), sessionId: null, deviceId: "DEV153",
    agentPrincipal: agent, masUser: "MASagent", userId: "@agent:example" };
  const rpc: Rpc = options.rpc ?? (async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") return owner;
    if (name === "matrix_executor_mas_binding" || name === "matrix_app_provider_mas_binding")
      return { ...binding, appId: args.p_app ?? null };
    if (name === "matrix_agent_identity") return { executorId, agentPrincipal: binding.agentPrincipal,
      userId: binding.userId, deviceId: binding.deviceId, initializer: true };
    if (name === "matrix_executor_begin" || name === "matrix_agent_executor_begin")
      return args.p_action === "revoke" ? { ...binding, action: "done" } : binding;
    if (name === "matrix_app_executor_begin") return args.p_action === "revoke" ? { ...binding, action: "done" }
      : { ...binding, appId: app, installationId: id(11), appVersionId: version, linkEpoch: 1 };
    if (name === "matrix_executor_finish") return true;
    if (name === "matrix_agent_provision_begin" || name === "matrix_app_proxy_provision_begin")
      return { state: "bound", agentPrincipal: agent, matrixUser: "@agent:example" };
    if (name === "matrix_starter_grant") return { state: "granted", amount: 1 };
    if (name === "matrix_agent_create_begin") return { state: "bound", agent: { id: assistant, principal: agent, matrixUser: "@a:example" } };
    if (name === "matrix_agent_retire") return { id: assistant, status: "retired", executors: [], knownPending: 0 };
    if (name === "matrix_app_proxy_revocations") return { executors: [], knownPending: 0, unknownPending: 0 };
    return { state: "claimed" };
  });
  const record = (module: string) => async (who: unknown) => { owners.push({ module, owner: who }); return {}; };
  const handle = matrixDomainHandler(config, mas, rpc,
    async (who, resource) => { owners.push({ module: "appLinks", owner: who }); return resource.action === "disconnect" ? { state: "unlinked" } : {}; },
    record("appWorkspace"),
    { enabled: () => true, knownAppId: slug => slug === "river" ? app : null,
      resolveVersion: async () => ({ appId: app, appVersionId: version, displayName: "River" }),
      // As matrixAppTurn does: the provider grant comes from SQL for this owner's dispatched turn.
      turn: async (who, _slug, approved, input) => {
        owners.push({ module: "appTurn", owner: who });
        await rpc("matrix_app_provider_begin", { p_owner: who.principal, p_app: approved.appId, p_version: approved.appVersionId,
          p_invocation: input.invocationId, p_request_hash: "c".repeat(64) });
        return { text: "ok" };
      } },
    record("agentDefinitions"), () => {}, undefined, undefined, undefined, undefined, undefined, undefined, undefined,
    async (who, request, resource) => {
      if (request.method === "PUT" || request.method === "POST") {
        let body: unknown;
        try { body = JSON.parse(await request.text()); } catch { throw new MatrixAuthorityError(400); }
        if (!body || typeof body !== "object" || Array.isArray(body)) throw new MatrixAuthorityError(400);
        const allowed = resource.action === "work_visit" ? [] : ["expected_revision", "pet"];
        const keys = Object.keys(body);
        if (keys.length !== allowed.length || !allowed.every(k => Object.hasOwn(body, k)))
          throw new MatrixAuthorityError(400);
      }
      owners.push({ module: "pets", owner: who });
      return {};
    });
  return { handle, calls, owners };
}
function send(f: ReturnType<typeof fixture>, route: Route, headers: Record<string, string> = {}, body = route.body) {
  return f.handle(new Request("https://api.example/api/matrix/v1/route", { method: route.method,
    headers: { authorization: "Bearer test-native", ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }) }), route.resource);
}

test("every route accepts its request for the introspected owner, and passes every call only that owner", async () => {
  for (const route of routes) {
    const f = fixture();
    // Headers that name someone else are never read.
    const response = await send(f, route, { "x-atum-principal": stranger, "x-atum-owner": stranger, "x-forwarded-user": stranger });
    assert.ok([200, 204].includes(response.status), `${route.name}: ${response.status}`);
    assert.deepEqual(f.calls.slice(0, 2).map(c => c.name), ["introspect", "matrix_resolve_principal"], route.name);
    for (const call of f.calls.filter(c => c.args && typeof c.args === "object" && ("p_owner" in c.args || "target_principal" in c.args)))
      assert.equal(call.args.p_owner ?? call.args.target_principal, owner.principal, `${route.name}: ${call.name}`);
    assert.ok(!JSON.stringify(f.calls).includes(stranger), `${route.name} never passes the named stranger`);
    for (const entry of f.owners) assert.deepEqual(entry.owner, owner, `${route.name}: ${entry.module}`);
  }
});

test("no forged or stale token reaches the database, MAS's operator API or a module, on any route", async () => {
  const tokens: Record<string, unknown> = {
    inactive: { ...live, active: false }, "another client": { ...live, client_id: "browser" },
    "an agent's personal session": { ...live, client_id: undefined, sub: "MAS-agent",
      scope: "urn:matrix:org.matrix.msc2967.client:api:* urn:matrix:org.matrix.msc2967.client:device:ATUM_AGENT_1" },
    "a wider scope": { ...live, scope: "openid urn:mas:admin" }, "a refresh token": { ...live, token_type: "refresh_token" },
    expired: { ...live, exp: now() - 1 }, "not yet valid": { ...live, nbf: now() + 60 },
    "another issuer": { ...live, iss: "https://evil.example/" }, "no subject": { ...live, sub: "" },
  };
  for (const route of [...routes, ...audienceRoutes]) {
    for (const [label, introspection] of Object.entries(tokens)) {
      const f = fixture({ introspection });
      assert.equal((await send(f, route)).status, 401, `${route.name}: ${label}`);
      assert.deepEqual(f.calls.map(c => c.name), ["introspect"], `${route.name}: ${label}`);
      assert.equal(f.owners.length, 0);
    }
    for (const authorization of ["", "Basic dGVzdA==", "Bearer two words", `Bearer ${"x".repeat(16385)}`]) {
      const f = fixture();
      assert.equal((await send(f, route, { authorization, cookie: "sb-access-token=legacy" })).status, 401, route.name);
      assert.equal(f.calls.length, 0, `${route.name}: no bearer, no call`);
    }
  }
});

test("a browser origin is refused before MAS on every route", async () => {
  for (const route of [...routes, ...audienceRoutes]) {
    const f = fixture();
    assert.equal((await send(f, route, { origin: "https://atum.example" })).status, 403, route.name);
    assert.equal(f.calls.length, 0, route.name);
  }
});

test("a suspended or unknown principal stops at resolution on every route", async () => {
  for (const route of [...routes, ...audienceRoutes]) {
    const calls: string[] = [];
    const f = fixture({ rpc: async name => { calls.push(name); throw new MatrixAuthorityError(403); } });
    assert.equal((await send(f, route)).status, 403, route.name);
    assert.deepEqual(calls, ["matrix_resolve_principal"], route.name);
    assert.ok(!f.calls.some(c => c.name.startsWith("mas_")), `${route.name}: no MAS session or account`);
    assert.equal(f.owners.length, 0, `${route.name}: no module`);
  }
});

// App-link bodies (connect, confirm, disconnect) are validated as strictly by their module,
// matrix-app-links.ts, whose own tests cover it; the handler hands it only the resolved owner.
test("a body that names an owner, principal or payer is refused before any database call", async () => {
  for (const route of routes.filter(r => r.body !== undefined && r.resource !== "assistant"
    && !(typeof r.resource === "object" && r.resource.kind === "app"))) {
    for (const field of ["owner", "principal", "p_owner", "payer"]) {
      const f = fixture();
      const response = await send(f, route, {}, { ...(route.body as object), [field]: stranger });
      assert.equal(response.status, 400, `${route.name} + ${field}`);
      assert.deepEqual(f.calls.map(c => c.name), ["introspect", "matrix_resolve_principal"], `${route.name} + ${field}`);
    }
  }
  const f = fixture();
  assert.equal((await send(f, routes.find(r => r.resource === "assistant")!, {}, { owner: stranger })).status, 400,
    "first sign-in takes an empty body only");
});

test("a withdrawn executor, retired agent or withdrawn link refused by SQL is 403, with no MAS session", async () => {
  const denied = ["matrix_executor_mas_binding", "matrix_app_provider_mas_binding", "matrix_executor_begin", "matrix_agent_executor_begin", "matrix_app_executor_begin", "matrix_agent_identity",
    "matrix_executor_lease", "matrix_invocation", "matrix_app_invocation", "matrix_app_provider_begin"];
  for (const route of routes.filter(r => ["executor", "agent-identity", "lease", "invocation"].includes(String(r.resource))
    || (typeof r.resource === "object" && r.resource.kind === "app-proxy"))) {
    if (route.method === "DELETE" || (route.body as { operation?: string })?.operation === "recover") continue;
    const calls: string[] = [];
    const f = fixture({ rpc: async (name, args) => {
      calls.push(name);
      if (name === "matrix_resolve_principal") return owner;
      if (name === "matrix_app_proxy_provision_begin") return { state: "bound", agentPrincipal: agent, matrixUser: "@agent:example" };
      if (denied.includes(name)) throw new MatrixAuthorityError(403);
      throw new Error(`unexpected ${name} ${JSON.stringify(args)}`);
    } });
    const response = await send(f, route);
    assert.equal(response.status, 403, route.name);
    assert.deepEqual(await response.json(), { error: "matrix_403" }, `${route.name}: nothing but the status`);
    assert.ok(!f.calls.some(c => c.name.startsWith("mas_")), `${route.name}: no MAS session for a refused executor`);
  }
});

test("MAS is asked on every call: a session revoked between two calls stops the second, on every route", async () => {
  for (const route of routes) {
    let active = true, asked = 0;
    const database: string[] = [];
    const handle = matrixDomainHandler(config, { async introspect() { asked += 1; return { ...live, active }; },
      async session() { throw new Error("unused"); }, async agentUser() { throw new Error("unused"); }, async userStatus() { throw new Error("unused"); } },
    async name => { database.push(name); if (name === "matrix_resolve_principal") return owner; throw new MatrixAuthorityError(403); });
    const request = () => new Request("https://api.example/api/matrix/v1/route", { method: route.method,
      headers: { authorization: "Bearer test-native", ...(route.body === undefined ? {} : { "content-type": "application/json" }) },
      ...(route.body === undefined ? {} : { body: JSON.stringify(route.body) }) });
    assert.notEqual((await handle(request(), route.resource)).status, 401, route.name);
    active = false;
    const before = database.length;
    assert.equal((await handle(request(), route.resource)).status, 401, `${route.name}: the revoked session stops at once`);
    assert.equal(asked, 2, `${route.name}: MAS was asked both times`);
    assert.equal(database.length, before, `${route.name}: the second call reached no database function`);
  }
});
