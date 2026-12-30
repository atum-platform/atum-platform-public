import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { MatrixAuthorityError, matrixAuthorityConfig, matrixDomainHandler, nativeDomainClients,
  type MatrixAppLinks, type MatrixAppWorkspace, type MatrixAuthorityConfig, type MatrixResource, type Rpc } from "./matrix-authority.ts";
import { FIRST_PARTY_CLIENT_IDS, type FirstPartyClientKind } from "./first-party-clients.ts";
import type { MatrixAliasDirectory } from "./matrix-alias-directory.ts";
import type { AppBotsUserDomain } from "./app-bots/user.ts";

// The iPhone's admission to the native domain API (spec/mobile-native-api/v1, /1.3 and /1.5), driven
// by the pack's own native.request_facts fixtures and placeholder client IDs.
type Facts = { origin: string | null; cookie: boolean; xAtumPrincipal: boolean; now: number; introspection: Record<string, unknown> };
type Fixture = { file: string; message: string; expect: "accept" | "reject"; violation?: string; value: Facts };
const root = new URL("../../../../spec/mobile-native-api/v1/", import.meta.url);
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  placeholders: Record<"issuer" | "ios_matrix_client_id" | "ios_domain_client_id" | "mac_domain_client_id" | "browser_domain_client_id", string>;
  fixtures: Omit<Fixture, "value">[];
};
const facts: Fixture[] = contract.fixtures.filter((f) => f.message === "native.request_facts")
  .map((f) => ({ ...f, value: JSON.parse(readFileSync(new URL(f.file, root), "utf8")) as Facts }));
const P = contract.placeholders;
const fact = (name: string) => facts.find((f) => f.file.endsWith(name))!.value;
const principal = "18000000-0000-4000-8000-000000000001";
const browser = { clientId: P.browser_domain_client_id, origins: ["https://web.atum.test"] };
const withIos: Pick<MatrixAuthorityConfig, "issuer" | "nativeClientId" | "iosDomainClientId"> =
  { issuer: P.issuer, nativeClientId: P.mac_domain_client_id, iosDomainClientId: P.ios_domain_client_id };
const withoutIos = { issuer: P.issuer, nativeClientId: P.mac_domain_client_id };

/** The fixture's introspection, moved so its times relate to this moment as they relate to its `now`. */
function introspectionNow(value: Facts) {
  const shift = Math.floor(Date.now() / 1000) - value.now;
  const moved: Record<string, unknown> = { ...value.introspection };
  for (const key of ["exp", "nbf", "iat"]) if (typeof moved[key] === "number") moved[key] = (moved[key] as number) + shift;
  return moved;
}

function domain(config: Pick<MatrixAuthorityConfig, "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId" | "macCombinedClientId" | "browserCombinedClientId">, token: Record<string, unknown>, options: { browser?: boolean | { clientId: string; origins: readonly string[]; combinedClientId?: string } } = {}) {
  const calls: Array<{ name: string; args: unknown }> = [];
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "matrix_resolve_principal") return { issuer: args.p_issuer, subject: args.p_subject, principal };
    if (name === "roster_policy_effective") return { audience: "public", entries: [] };
    throw new Error(`unexpected provider ${name}`);
  };
  const mas = {
    async introspect() { calls.push({ name: "introspect", args: null }); return token; },
    async session() { throw new Error("no executor here"); },
    async userStatus() { throw new Error("no executor here"); },
    async agentUser() { throw new Error("no account here"); },
  };
  const aliases: MatrixAliasDirectory = async () => ({ handle: "alice", generation: 1 });
  const browserConfig = options.browser === true ? browser : options.browser || undefined;
  const handle = matrixDomainHandler(config, mas, rpc, undefined, undefined, undefined, undefined, undefined, undefined,
    browserConfig, undefined, undefined, undefined, undefined, aliases);
  return { calls, handle };
}

function request(path: string, value: Pick<Facts, "origin" | "cookie" | "xAtumPrincipal">, base = "/api/matrix/v1") {
  const headers: Record<string, string> = { authorization: "Bearer test-only" };
  if (value.origin !== null) headers.origin = value.origin;
  if (value.cookie) headers.cookie = "sb-access-token=forged";
  if (value.xAtumPrincipal) headers["x-atum-principal"] = principal;
  return new Request(`https://api.atum.test${base}${path}`, { headers });
}
const ALIAS: MatrixResource = { kind: "alias", action: "current" };
const bare = { origin: null, cookie: false, xAtumPrincipal: false };

// Origin is refused everywhere (403); a cookie or x-atum-principal on the routes that check
// them today (403); anything else the introspection rules refuse is unauthenticated (401).
const expected = (f: Fixture) => f.expect === "accept" ? 200
  : f.value.origin !== null || f.value.cookie || f.value.xAtumPrincipal ? 403 : 401;

test("the pack's request fixtures are admitted or refused as it says, and a refusal resolves no one", async () => {
  assert.ok(facts.some((f) => f.expect === "accept") && facts.some((f) => f.expect === "reject"));
  for (const f of facts) {
    const routes: Array<[string, MatrixResource]> = [["/aliases/current", ALIAS]];
    // A cookie is checked only on company and alias routes; /me reads the bearer alone.
    if (!f.value.cookie && !f.value.xAtumPrincipal) routes.push(["/me", "me"]);
    for (const [path, resource] of routes) {
      const d = domain(withIos, introspectionNow(f.value));
      const response = await d.handle(request(path, f.value), resource);
      assert.equal(response.status, expected(f), `${f.file} on ${path}`);
      if (f.expect === "reject") {
        assert.deepEqual(await response.json(), { error: `matrix_${response.status}` }, f.file);
        assert.ok(!d.calls.some((call) => call.name === "matrix_resolve_principal"), f.file);
        if (response.status === 403) assert.deepEqual(d.calls, [], `${f.file} refused before introspection`);
      }
    }
  }
});

test("both domain clients resolve the same person by issuer and subject alone", async () => {
  for (const name of ["native-ios-domain-token.facts.json", "native-mac-domain-token.facts.json"]) {
    const token = introspectionNow(fact(name));
    const d = domain(withIos, token);
    const response = await d.handle(request("/me", bare), "me");
    assert.equal(response.status, 200, name);
    assert.deepEqual(await response.json(), { issuer: P.issuer, subject: token.sub, principal, betaFeatures: false });
    assert.deepEqual(d.calls.map((call) => call.name), ["introspect", "matrix_resolve_principal", "roster_policy_effective"]);
    assert.deepEqual(d.calls[1]!.args, { p_issuer: P.issuer, p_subject: token.sub });
    assert.deepEqual(d.calls[2]!.args, { p_owner: principal });
  }
});

test("the configured iOS domain and combined clients reach every onboarding and slice-1 management operation with server-derived ios transport", async () => {
  const iosCombined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  const baseToken = introspectionNow(fact("native-ios-domain-token.facts.json"));
  const combinedToken = {
    ...baseToken,
    client_id: iosCombined,
    scope: "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:IOSCOMBINED1",
  };
  const cfg = { ...withIos, iosCombinedClientId: iosCombined };
  const cases: Array<{ path: string; resource: MatrixResource; method: "GET" | "POST" | "DELETE"; body?: unknown }> = [
    { path: "/apps/moon/bot", resource: { kind: "app-bot", slug: "moon", action: "status" }, method: "GET" },
    { path: "/apps/acme/bot/start", resource: { kind: "app-bot", slug: "acme", action: "start" }, method: "POST",
      body: { requestId: "18000000-0000-4000-8000-000000000009" } },
    { path: "/apps/moon/bot/consent", resource: { kind: "app-bot", slug: "moon", action: "consent" }, method: "POST",
      body: { disclosure_version: 2, locale: "vi" } },
    { path: "/apps/moon/bot/consent", resource: { kind: "app-bot", slug: "moon", action: "consent" }, method: "DELETE" },
    { path: "/apps/moon/bot/intake", resource: { kind: "app-bot", slug: "moon", action: "intake" }, method: "GET" },
    { path: "/apps/moon/connection", resource: { kind: "app", slug: "moon", action: "connection" }, method: "GET" },
    { path: "/apps/moon/connect", resource: { kind: "app", slug: "moon", action: "connect" }, method: "POST",
      body: { redirect_uri: `https://api.atumplatform.com/atum/app-link/${"A".repeat(43)}` } },
    { path: "/apps/moon/connect/confirm", resource: { kind: "app", slug: "moon", action: "confirm" }, method: "POST",
      body: { initiation_id: "18000000-0000-4000-8000-000000000002", return_code: "B".repeat(43), confirmation: true,
        consent_provenance: { chat: { state: "accepted", disclosure_version: 2 },
          exact_pair: { state: "accepted", source: "provider_page" } } } },
    { path: "/apps/moon/disconnect", resource: { kind: "app", slug: "moon", action: "disconnect" }, method: "POST",
      body: {} },
    { path: "/apps/moon/launch", resource: { kind: "app", slug: "moon", action: "launch" }, method: "POST",
      body: { route_id: "readings" } },
  ];
  for (const [label, token] of [["ios_domain", baseToken], ["ios_combined", combinedToken]] as const) {
    const calls: Array<{ name: string; args: unknown }> = [];
    const rpc: Rpc = async (name, args) => {
      calls.push({ name, args });
      if (name === "matrix_resolve_principal") return { issuer: args.p_issuer, subject: args.p_subject, principal };
      if (name === "matrix_app_proxy_revocations") return { executors: [], knownPending: 0, unknownPending: 0 };
      throw new Error(`unexpected provider ${name}`);
    };
    const mas = {
      async introspect() { calls.push({ name: "introspect", args: null }); return token; },
      async session() { throw new Error("no executor here"); },
      async userStatus() { throw new Error("no executor here"); },
      async agentUser() { throw new Error("no account here"); },
    };
    const appLinks: MatrixAppLinks = async (_owner, resource, input, transport) => {
      calls.push({ name: `app:${resource.action}`, args: { input, transport } });
      return resource.action === "connection" ? { connection: {}, initiation: {}, app: { slug: resource.slug } }
        : resource.action === "connect" ? { authorize_url: "https://moon.test/connect", initiation_id: "18000000-0000-4000-8000-000000000002" }
        : resource.action === "disconnect" ? { state: "unlinked" }
        : { status: "confirmed" };
    };
    const appWorkspace: MatrixAppWorkspace = async (_owner, resource, input) => {
      calls.push({ name: `workspace:${typeof resource === "string" ? resource : resource.action}`, args: input });
      return { launch_url: "https://moon.test/atum/launch?code=fixture" };
    };
    const appProxies = {
      enabled: () => false,
      knownAppId: (slug: string) => slug === "moon" ? "00000000-0000-4000-8000-000000000002" : null,
      resolveVersion: async () => null,
      turn: async () => { throw new Error("no turn here"); },
    };
    const appBots: AppBotsUserDomain = async (_owner, req, resource, transport) => {
      calls.push({ name: `bot:${resource.action}:${req.method}`, args: { transport } });
      return new Response(JSON.stringify({ profile: "atum.app-bot-status/1", room_id: null }), {
        status: 200, headers: { "content-type": "application/json" },
      });
    };
    const handle = matrixDomainHandler(cfg, mas, rpc, appLinks, appWorkspace, appProxies,
      undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, appBots);
    for (const item of cases) {
      const headers: Record<string, string> = { authorization: "Bearer test-only" };
      if (item.body !== undefined) headers["content-type"] = "application/json";
      const response = await handle(new Request(`https://api.atum.test/api/matrix/v1${item.path}`, {
        method: item.method, headers, ...(item.body === undefined ? {} : { body: JSON.stringify(item.body) }),
      }), item.resource);
      assert.equal(response.status, 200, `${label} ${item.method} ${item.path}`);
      if (item.path === "/apps/moon/disconnect") {
        assert.deepEqual(await response.json(), { state: "unlinked", proxyCleanup: "complete" }, label);
      }
    }
    const transports = calls.filter(call => call.name.startsWith("app:") || call.name.startsWith("bot:"))
      .map(call => (call.args as { transport: string }).transport);
    assert.deepEqual(transports, Array(9).fill("ios"), label);
    assert.equal(calls.filter(call => call.name === "workspace:launch").length, 1, label);
  }
});

test("slice-1 disconnect and consent revoke refuse unauthorized clients with 401, Origin with 403, and handler-level bad method or content-type with 400", async () => {
  const iosCombined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  const cfg = { ...withIos, iosCombinedClientId: iosCombined };
  const ios = introspectionNow(fact("native-ios-domain-token.facts.json"));
  const targets: Array<{ path: string; resource: MatrixResource; method: "POST" | "DELETE"; body?: string }> = [
    { path: "/apps/moon/disconnect", resource: { kind: "app", slug: "moon", action: "disconnect" }, method: "POST", body: "{}" },
    { path: "/apps/moon/bot/consent", resource: { kind: "app-bot", slug: "moon", action: "consent" }, method: "DELETE" },
  ];
  const unauthorizedTokens: Array<[string, Record<string, unknown>]> = [
    ["ios_matrix", { ...ios, client_id: P.ios_matrix_client_id }],
    ["browser_domain", { ...ios, client_id: P.browser_domain_client_id }],
    ["dynamic_client", { ...ios, client_id: "01JDYNAM1CREG1STEREDC11ENT" }],
    ["empty_client_id", { ...ios, client_id: "" }],
    ["missing_client_id", (() => { const copy = { ...ios }; delete copy.client_id; return copy; })()],
    ["ios_combined_missing_account_scope", {
      ...ios, client_id: iosCombined, scope: "openid urn:matrix:client:api:* urn:matrix:client:device:IOSCOMBINED1",
    }],
  ];
  for (const [label, token] of unauthorizedTokens) {
    for (const target of targets) {
      const calls: string[] = [];
      const handle = matrixDomainHandler(cfg, {
        async introspect() { calls.push("introspect"); return token; },
        async session() { throw new Error("unused"); },
        async userStatus() { throw new Error("unused"); },
        async agentUser() { throw new Error("unused"); },
      }, async (name) => {
        calls.push(name);
        throw new Error(`unexpected rpc ${name}`);
      }, async () => {
        calls.push("appLinks");
        throw new Error("handler must not be reached");
      }, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, undefined, async () => {
        calls.push("appBots");
        throw new Error("handler must not be reached");
      });
      const headers: Record<string, string> = { authorization: "Bearer test-only" };
      if (target.body !== undefined) headers["content-type"] = "application/json";
      const response = await handle(new Request(`https://api.atum.test/api/matrix/v1${target.path}`, {
        method: target.method, headers, ...(target.body === undefined ? {} : { body: target.body }),
      }), target.resource);
      assert.equal(response.status, 401, `${label} ${target.method} ${target.path}`);
      assert.deepEqual(calls, ["introspect"], `${label} ${target.method} ${target.path}`);
    }
  }

  // Handler-level defense-in-depth (direct matrixDomainHandler invocation with a
  // pre-selected resource): mismatched method and missing JSON content-type are refused
  // 400 before appLinks. At the public HTTP route boundary, Next.js answers unsupported
  // methods with 405 because disconnect/route.ts exports POST only.
  const calls: string[] = [];
  const handle = matrixDomainHandler(cfg, {
    async introspect() { calls.push("introspect"); return ios; },
    async session() { throw new Error("unused"); },
    async userStatus() { throw new Error("unused"); },
    async agentUser() { throw new Error("unused"); },
  }, async (name, args) => {
    calls.push(name);
    if (name === "matrix_resolve_principal") return { issuer: args.p_issuer, subject: args.p_subject, principal };
    throw new Error(`unexpected rpc ${name}`);
  }, async () => {
    calls.push("appLinks");
    throw new Error("handler must not be reached");
  });
  const disconnectResource: MatrixResource = { kind: "app", slug: "moon", action: "disconnect" };
  for (const method of ["GET", "DELETE", "PUT"] as const) {
    const res = await handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/disconnect", {
      method, headers: { authorization: "Bearer test-only" },
    }), disconnectResource);
    assert.equal(res.status, 400, `disconnect ${method}`);
  }
  const missingContentType = await handle(new Request("https://api.atum.test/api/matrix/v1/apps/moon/disconnect", {
    method: "POST", headers: { authorization: "Bearer test-only" }, body: "{}",
  }), disconnectResource);
  assert.equal(missingContentType.status, 400, "disconnect missing content-type");
  assert.ok(!calls.includes("appLinks"));

  // Origin header is refused 403 before introspection.
  const originCalls: string[] = [];
  const originHandle = matrixDomainHandler(cfg, {
    async introspect() { originCalls.push("introspect"); return ios; },
    async session() { throw new Error("unused"); },
    async userStatus() { throw new Error("unused"); },
    async agentUser() { throw new Error("unused"); },
  }, async () => { throw new Error("unused"); });
  for (const target of targets) {
    const res = await originHandle(new Request(`https://api.atum.test/api/matrix/v1${target.path}`, {
      method: target.method,
      headers: { authorization: "Bearer test-only", origin: "https://web.atum.test", ...(target.body !== undefined ? { "content-type": "application/json" } : {}) },
      ...(target.body === undefined ? {} : { body: target.body }),
    }), target.resource);
    assert.equal(res.status, 403, `origin ${target.method} ${target.path}`);
  }
  assert.deepEqual(originCalls, []);
});

test("the iOS Matrix client, the browser clients and a dynamically registered client are refused", async () => {
  const ios = introspectionNow(fact("native-ios-domain-token.facts.json"));
  for (const client of [P.ios_matrix_client_id, P.browser_domain_client_id, "01JDYNAM1CREG1STEREDC11ENT", ""]) {
    const d = domain(withIos, { ...ios, client_id: client });
    assert.equal((await d.handle(request("/me", bare), "me")).status, 401, client);
    assert.deepEqual(d.calls.map((call) => call.name), ["introspect"]);
  }
  const missing = { ...ios }; delete missing.client_id;
  assert.equal((await domain(withIos, missing).handle(request("/me", bare), "me")).status, 401);
});

test("with no iOS domain client configured every phone token is refused and the Mac is unaffected", async () => {
  const ios = introspectionNow(fact("native-ios-domain-token.facts.json"));
  const mac = introspectionNow(fact("native-mac-domain-token.facts.json"));
  assert.equal((await domain(withoutIos, ios).handle(request("/me", bare), "me")).status, 401);
  assert.equal((await domain(withoutIos, mac).handle(request("/me", bare), "me")).status, 200);
  assert.deepEqual([...nativeDomainClients(withoutIos)], [P.mac_domain_client_id]);
  assert.deepEqual([...nativeDomainClients(withIos)].sort(), [P.mac_domain_client_id, P.ios_domain_client_id].sort());
});

test("the browser adapter refuses every iPhone token and still admits its own client", async () => {
  const origin = { ...bare, origin: browser.origins[0]! };
  const ios = introspectionNow(fact("native-ios-domain-token.facts.json"));
  for (const client of [P.ios_domain_client_id, P.ios_matrix_client_id, P.mac_domain_client_id]) {
    const d = domain(withIos, { ...ios, client_id: client }, { browser: true });
    const response = await d.handle(request("/me", origin, "/api/matrix/web/v1"), "me");
    assert.equal(response.status, 401, client);
    assert.equal(response.headers.get("access-control-allow-origin"), browser.origins[0]);
    assert.ok(!d.calls.some((call) => call.name === "matrix_resolve_principal"));
  }
  const web = introspectionNow(fact("native-browser-domain-token.facts.json"));
  assert.equal((await domain(withIos, web, { browser: true }).handle(request("/me", origin, "/api/matrix/web/v1"), "me")).status, 200);
});

// Configuration (§6): two new public settings and one distinctness rule.
const base = {
  ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_ISSUER: P.issuer, ATUM_MATRIX_NATIVE_CLIENT_ID: P.mac_domain_client_id,
  ATUM_MATRIX_INTROSPECTION_CLIENT_ID: "01JREADERXPQ7R8S9T0V2W3X4Y", ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET: "test-only",
  ATUM_MATRIX_OPERATOR_CLIENT_ID: "01JOPERATRPQ7R8S9T0V2W3X4Y", ATUM_MATRIX_OPERATOR_CLIENT_SECRET: "test-only",
  ATUM_MATRIX_ADMIN_BASE_URL: "https://admin.atum.test/",
} as Record<string, string | undefined>;
const ios = { ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: P.ios_domain_client_id, ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: P.ios_matrix_client_id };
const browserEnv = { ATUM_MATRIX_BROWSER_CLIENT_ID: P.browser_domain_client_id, ATUM_MATRIX_BROWSER_ORIGINS: '["https://web.atum.test"]',
  ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: "01JWEBMXPQ7R8S9T0V2W3X4Y5Z", ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID: "01JDRVCMPNXQ7R8S9T0V2W3X4Y" };
const unavailable = (error: unknown) => error instanceof MatrixAuthorityError && error.status === 503;

test("the iOS domain client is admitted only beside a distinct iOS Matrix client", () => {
  assert.equal(matrixAuthorityConfig({ ...base, ...ios })?.iosDomainClientId, P.ios_domain_client_id);
  assert.equal(matrixAuthorityConfig({ ...base, ...browserEnv, ...ios })?.iosDomainClientId, P.ios_domain_client_id);
  // Unset or empty is off, and leaves the Mac's configuration exactly as it was.
  const mac = matrixAuthorityConfig(base);
  for (const off of [{}, { ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: "", ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: "" }]) {
    assert.deepEqual(matrixAuthorityConfig({ ...base, ...off }), mac);
  }
  // The kill switch: the domain client removed, the Matrix client left behind.
  for (const domainOff of [undefined, ""]) {
    const killed = matrixAuthorityConfig({ ...base, ...ios, ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: domainOff });
    assert.ok(killed);
    assert.equal(killed.iosDomainClientId, undefined);
    assert.deepEqual([...nativeDomainClients(killed)], [P.mac_domain_client_id]);
  }
  // A domain client without its Matrix client cannot be proven distinct from it.
  for (const matrixOff of [undefined, ""])
    assert.throws(() => matrixAuthorityConfig({ ...base, ...ios, ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: matrixOff }), unavailable);
  for (const key of Object.keys(ios)) for (const bad of [" 01JX", "01JX ", "01J\nX", "01J\rX", "01J\0X", "x".repeat(1025)])
    assert.throws(() => matrixAuthorityConfig({ ...base, ...ios, [key]: bad }), unavailable, `${key} ${JSON.stringify(bad)}`);
  // The new settings never turn the Matrix domain on by themselves.
  assert.equal(matrixAuthorityConfig({ ...ios }), null);
});

test("every configured client ID differs from every other, or the routes are unavailable", () => {
  const all: Record<string, string | undefined> = { ...base, ...browserEnv, ...ios };
  const keys = ["ATUM_MATRIX_NATIVE_CLIENT_ID", "ATUM_MATRIX_INTROSPECTION_CLIENT_ID", "ATUM_MATRIX_OPERATOR_CLIENT_ID",
    "ATUM_MATRIX_BROWSER_CLIENT_ID", "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID", "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID",
    "ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", "ATUM_MATRIX_IOS_MATRIX_CLIENT_ID"];
  assert.equal(new Set(keys.map((key) => all[key])).size, keys.length);
  assert.ok(matrixAuthorityConfig(all));
  for (const left of keys) for (const right of keys) {
    if (left === right) continue;
    assert.throws(() => matrixAuthorityConfig({ ...all, [right]: all[left] }), unavailable, `${left} = ${right}`);
  }
  // The browser adapter off: the IDs still named for it must differ from the iPhone's too.
  const noBrowser = { ...all, ATUM_MATRIX_BROWSER_CLIENT_ID: "", ATUM_MATRIX_BROWSER_ORIGINS: "" };
  assert.equal(matrixAuthorityConfig(noBrowser)?.browser, undefined);
  for (const key of ["ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID", "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID"])
    for (const iosKey of Object.keys(ios))
      assert.throws(() => matrixAuthorityConfig({ ...noBrowser, [key]: all[iosKey] }), unavailable, `${key} = ${iosKey}`);
  // The kill switch leaves the remaining iOS client under the same rule.
  assert.throws(() => matrixAuthorityConfig({ ...all, ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: "",
    ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: all.ATUM_MATRIX_NATIVE_CLIENT_ID }), unavailable);
});

test("the combined grant resolves the same principal and refusals reach no RPC", async () => {
  const fixture = JSON.parse(readFileSync(new URL("../../../../spec/native-auth-http/v1/combined-grant-facts.json", import.meta.url), "utf8"));
  const now = Math.floor(Date.now() / 1000);
  const sub = "fixture-person-one";
  const active = { active: true, client_id: fixture.clientId, sub, token_type: "access_token",
    scope: fixture.scopes.join(" "), exp: now + 120, nbf: now - 10 };
  const enabled = { ...withIos, iosCombinedClientId: fixture.clientId };
  const req = () => request("/me", bare);
  const accepted = domain(enabled, active);
  const response = await accepted.handle(req(), "me");
  assert.equal(response.status, 200);
  const account = domain(enabled, { ...active, client_id: P.ios_domain_client_id, scope: "openid" });
  assert.deepEqual(await response.json(), await (await account.handle(req(), "me")).json());
  assert.deepEqual(accepted.calls[1]?.args, { p_issuer: P.issuer, p_subject: sub });
  assert.equal((await domain(withIos, active).handle(req(), "me")).status, 401);

  const refusals = {
    ...Object.fromEntries(Object.entries(fixture.scopeRefusals).map(([label, scope]) => [label, { scope }])),
    "wrong client": { client_id: P.ios_domain_client_id },
    "legacy Matrix client": { client_id: P.ios_matrix_client_id },
    "expired": { exp: now - 1 },
    "revoked": { active: false },
    "refresh credential": { token_type: "refresh_token" },
    "wrong issuer": { iss: "https://elsewhere.test/" },
  };
  for (const [name, claims] of Object.entries(refusals)) {
    const refused = domain(enabled, { ...active, ...claims });
    assert.equal((await refused.handle(req(), "me")).status, 401, name);
    assert.deepEqual(refused.calls.map(call => call.name), ["introspect"], name);
  }
});

test("combined bearer supplies the caller device to end-device-session without a second grant", async () => {
  const device = "COMBINEDDEVICE";
  const combined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  const now = Math.floor(Date.now() / 1000);
  const sub = "fixture-person-one";
  const calls: unknown[] = [];
  const mas = {
    async introspect(token: string) {
      calls.push(token);
      return { active: true, client_id: combined, sub, token_type: "access_token",
        scope: `openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:${device}`,
        exp: now + 120, nbf: now - 10 };
    },
    async session() { throw new Error("unexpected session operation"); },
    async agentUser() { throw new Error("unexpected agent operation"); },
    async userStatus(): Promise<"active"> { return "active"; },
    async endDeviceSession(binding: { masUser: string; deviceId: string; currentDeviceId: string }) { calls.push(binding); },
  };
  const handle = matrixDomainHandler({ ...withoutIos, iosCombinedClientId: combined }, mas, async (name, args) => {
    assert.equal(name, "matrix_resolve_principal");
    return { principal, issuer: args.p_issuer, subject: args.p_subject };
  });
  const end = (deviceId: string) => handle(new Request("https://api.atum.test/api/matrix/v1/device-sessions/end", {
    method: "POST", headers: { authorization: "Bearer single", "content-type": "application/json" },
    body: JSON.stringify({ deviceId }),
  }), "end-device-session");
  assert.equal((await end(device)).status, 409);
  assert.equal((await end("OTHERDEVICE")).status, 200);
  assert.deepEqual(calls, ["single", "single", { masUser: sub, deviceId: "OTHERDEVICE", currentDeviceId: device }]);
});

test("mac_combined and browser_combined env config enforce ULID, distinctness, and fail-closed empty strings", () => {
  const iosCombined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  const macCombined = "01M9ASSG4DC6M2K0MTMGDT8JPC";
  const browserCombined = "01M9ASSG4EGJ1WAB2RJX6KEJS1";
  const allCombined = {
    ATUM_MATRIX_IOS_COMBINED_CLIENT_ID: iosCombined,
    ATUM_MATRIX_MAC_COMBINED_CLIENT_ID: macCombined,
    ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID: browserCombined,
  };
  const parsed = matrixAuthorityConfig({ ...base, ...browserEnv, ...ios, ...allCombined });
  assert.ok(parsed);
  assert.equal(parsed.iosCombinedClientId, iosCombined);
  assert.equal(parsed.macCombinedClientId, macCombined);
  assert.equal(parsed.browserCombinedClientId, browserCombined);
  assert.equal(parsed.browser?.combinedClientId, browserCombined);

  // Empty strings disable each combined client fail-closed without breaking startup.
  const baseline = matrixAuthorityConfig({ ...base, ...browserEnv });
  assert.deepEqual(matrixAuthorityConfig({
    ...base, ...browserEnv,
    ATUM_MATRIX_IOS_COMBINED_CLIENT_ID: "",
    ATUM_MATRIX_MAC_COMBINED_CLIENT_ID: "",
    ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID: "",
  }), baseline);

  // Whitespace, malformed ULIDs, and collisions fail closed with 503.
  for (const key of Object.keys(allCombined)) {
    for (const bad of [" ", " " + macCombined, macCombined + " ", "not-a-ulid", "81M9ASSG4DC6M2K0MTMGDT8JPC"]) {
      assert.throws(() => matrixAuthorityConfig({ ...base, ...browserEnv, [key]: bad }), unavailable, `${key}=${bad}`);
    }
    assert.throws(() => matrixAuthorityConfig({ ...base, ...browserEnv, [key]: P.mac_domain_client_id }), unavailable, `${key} collides native`);
    assert.throws(() => matrixAuthorityConfig({ ...base, ...browserEnv, [key]: P.browser_domain_client_id }), unavailable, `${key} collides browser`);
  }
  assert.throws(() => matrixAuthorityConfig({ ...base, ...allCombined, ATUM_MATRIX_MAC_COMBINED_CLIENT_ID: iosCombined }), unavailable);
  assert.throws(() => matrixAuthorityConfig({ ...base, ...browserEnv, ...allCombined, ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID: macCombined }), unavailable);
});

test("mac_combined and browser_combined enforce urn:atum:account, native/browser separation, and desktop transport", async () => {
  const macCombined = "01M9ASSG4DC6M2K0MTMGDT8JPC";
  const browserCombined = "01M9ASSG4EGJ1WAB2RJX6KEJS1";
  const iosCombined = "01MDQW96M08CJ0D1ZS9C69PAMX";
  const now = Math.floor(Date.now() / 1000);
  const sub = "fixture-person-mac";
  const combinedScope = "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:MACDEVICE123";
  const matrixOnlyScope = "openid urn:matrix:client:api:* urn:matrix:client:device:MACDEVICE123";
  const token = (client_id: string, scope = combinedScope) => ({
    active: true, client_id, sub, token_type: "access_token", scope, exp: now + 120, nbf: now - 10,
  });
  const cfg = { ...withIos, iosCombinedClientId: iosCombined, macCombinedClientId: macCombined, browserCombinedClientId: browserCombined };
  const origin = { ...bare, origin: browser.origins[0]! };

  // mac_combined admitted on native with urn:atum:account; refused without urn:atum:account or on browser routes.
  assert.equal((await domain(cfg, token(macCombined)).handle(request("/me", bare), "me")).status, 200);
  assert.equal((await domain(cfg, token(macCombined, matrixOnlyScope)).handle(request("/me", bare), "me")).status, 401);
  assert.equal((await domain(cfg, token(macCombined, "openid")).handle(request("/me", bare), "me")).status, 401);
  assert.equal((await domain(cfg, token("01M9ASSG4ZZZZZZZZZZZZZZZZZ")).handle(request("/me", bare), "me")).status, 401);
  assert.equal((await domain(cfg, token(macCombined), { browser: { ...browser, combinedClientId: browserCombined } }).handle(request("/me", origin, "/api/matrix/web/v1"), "me")).status, 401);

  // browser_combined admitted on browser with urn:atum:account; refused without urn:atum:account or on native routes.
  const webBrowser = { ...browser, combinedClientId: browserCombined };
  assert.equal((await domain(cfg, token(browserCombined), { browser: webBrowser }).handle(request("/me", origin, "/api/matrix/web/v1"), "me")).status, 200);
  assert.equal((await domain(cfg, token(browserCombined, matrixOnlyScope), { browser: webBrowser }).handle(request("/me", origin, "/api/matrix/web/v1"), "me")).status, 401);
  assert.equal((await domain(cfg, token(browserCombined, "openid"), { browser: webBrowser }).handle(request("/me", origin, "/api/matrix/web/v1"), "me")).status, 401);
  assert.equal((await domain(cfg, token(browserCombined)).handle(request("/me", bare), "me")).status, 401);

  // mac_combined receives "desktop" transport, while ios_combined receives "ios" transport.
  const seenTransports: string[] = [];
  for (const [clientId, expectedTransport] of [[macCombined, "desktop"], [iosCombined, "ios"]] as const) {
    const appLinks: MatrixAppLinks = async (_owner, _resource, _input, transport) => {
      seenTransports.push(transport);
      return { connection: {}, initiation: {}, app: { slug: "moon" } };
    };
    const handle = matrixDomainHandler(cfg, {
      async introspect() { return token(clientId); },
      async session() { throw new Error("unused"); },
      async userStatus() { return "active"; },
      async agentUser() { throw new Error("unused"); },
    }, async (name, args) => {
      if (name === "matrix_resolve_principal") return { issuer: args.p_issuer, subject: args.p_subject, principal };
      throw new Error(`unexpected ${name}`);
    }, appLinks);
    const res = await handle(request("/apps/moon/connection", bare), { kind: "app", slug: "moon", action: "connection" });
    assert.equal(res.status, 200);
    assert.equal(seenTransports.at(-1), expectedTransport);
  }
});

test("first-party client registry stays in lockstep with deploy/chat/first-party-clients.json and rejects every cross-role partial-rollout assignment", () => {
  const registry = JSON.parse(readFileSync(new URL("../../../../deploy/chat/first-party-clients.json", import.meta.url), "utf8")) as {
    clients: Array<{ client_id: string; kind: string }>;
  };
  const canonical = Object.fromEntries(registry.clients.map((entry) => [entry.kind, entry.client_id]));
  assert.deepEqual(FIRST_PARTY_CLIENT_IDS, canonical);

  // Partial-rollout env with sibling combined/browser/iOS env vars unset:
  // putting any registered first-party ID into a wrong role must fail closed with 503.
  const roleCases: Array<{
    envKey: string;
    expectedKind: FirstPartyClientKind | null;
    extra?: Record<string, string>;
  }> = [
    { envKey: "ATUM_MATRIX_NATIVE_CLIENT_ID", expectedKind: "mac_domain" },
    { envKey: "ATUM_MATRIX_INTROSPECTION_CLIENT_ID", expectedKind: null },
    { envKey: "ATUM_MATRIX_OPERATOR_CLIENT_ID", expectedKind: null },
    { envKey: "ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", expectedKind: "ios_domain", extra: { ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: P.ios_matrix_client_id } },
    { envKey: "ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", expectedKind: "ios_matrix" },
    { envKey: "ATUM_MATRIX_IOS_COMBINED_CLIENT_ID", expectedKind: "ios_combined" },
    { envKey: "ATUM_MATRIX_MAC_COMBINED_CLIENT_ID", expectedKind: "mac_combined" },
    { envKey: "ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID", expectedKind: "browser_combined" },
    { envKey: "ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID", expectedKind: "browser_combined", extra: browserEnv },
    { envKey: "ATUM_MATRIX_BROWSER_CLIENT_ID", expectedKind: "browser_domain", extra: browserEnv },
    { envKey: "ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID", expectedKind: "browser_matrix", extra: browserEnv },
    { envKey: "ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID", expectedKind: "drive_engine", extra: browserEnv },
  ];

  for (const { envKey, expectedKind, extra } of roleCases) {
    for (const { kind, client_id } of registry.clients) {
      const candidate = { ...base, ...extra, [envKey]: client_id };
      if (kind === expectedKind) {
        assert.ok(matrixAuthorityConfig(candidate), `${envKey} should accept own registered ${kind}`);
      } else {
        assert.throws(
          () => matrixAuthorityConfig(candidate),
          unavailable,
          `${envKey} must reject ${kind} (${client_id}) even when sibling env vars are unset`,
        );
      }
    }
  }

  // Lowercase copy-paste of a wrong-role first-party ID is also rejected.
  assert.throws(
    () => matrixAuthorityConfig({ ...base, ATUM_MATRIX_NATIVE_CLIENT_ID: canonical.browser_domain!.toLowerCase() }),
    unavailable,
  );

  // Unregistered synthetic ULIDs remain accepted for partial-rollout tests.
  const syntheticMac = "01J00000000000000000000MAC";
  const syntheticIos = "01J0000000000000000000010S";
  const syntheticWeb = "01J00000000000000000000WEB";
  assert.equal(matrixAuthorityConfig({ ...base, ATUM_MATRIX_MAC_COMBINED_CLIENT_ID: syntheticMac })?.macCombinedClientId, syntheticMac);
  assert.equal(matrixAuthorityConfig({ ...base, ATUM_MATRIX_IOS_COMBINED_CLIENT_ID: syntheticIos })?.iosCombinedClientId, syntheticIos);
  assert.equal(matrixAuthorityConfig({ ...base, ...browserEnv, ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID: syntheticWeb })?.browser?.combinedClientId, syntheticWeb);
});
