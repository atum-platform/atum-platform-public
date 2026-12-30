// @vitest-environment node
import { createClient } from "@supabase/supabase-js";
import { createServer } from "node:http";
import { afterEach, expect, it, vi } from "vitest";

// Next's compile-time server marker throws under Vitest's direct Node loader.
vi.mock("server-only", () => ({}));
const state = vi.hoisted(() => ({
  calls: [] as Array<{ name: string; body: Record<string, unknown>; acceptProfile: string | null; contentProfile: string | null }>,
  responses: new Map<string, { data?: unknown; error?: Record<string, unknown>; status?: number }>(),
  client: vi.fn(),
  fetch: vi.fn(),
  introspect: vi.fn(),
  agentUser: vi.fn(),
  session: vi.fn(),
  userStatus: vi.fn(),
}));

vi.mock("../supabase/service", () => ({ createServiceRoleClient: state.client }));
vi.mock("../matrix-authority", async original => ({
  ...(await original<typeof import("../matrix-authority")>()),
  masAuthority: () => ({ introspect: state.introspect, agentUser: state.agentUser, session: state.session, userStatus: state.userStatus }),
}));

import { handleMatrixBrowserDomain, handleMatrixDomain } from "../matrix-domain-server";

const owner = { issuer: "https://mas.example/", subject: "browser-subject", principal: "15100000-0000-4000-8000-0000000000a1" };
const otherPrincipal = "15100000-0000-4000-8000-0000000000b1";
const wallet = { unit: "micro_proton", checkout_open: false, allowance: null,
  balances: { paid: 7, earned: 0, promo: 5, held: 0, available: 12 } };
const agents = [{ id: "15100000-0000-4000-8000-0000000000c1", display_name: "Atum", roomId: null }];

function claims(clientId: string, active = true) {
  return { active, client_id: clientId, token_type: "access_token", scope: "openid", sub: owner.subject,
    nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 };
}

function configure() {
  for (const [name, value] of Object.entries({
    DOMAIN_ENABLED: "true", ISSUER: owner.issuer, NATIVE_CLIENT_ID: "native", INTROSPECTION_CLIENT_ID: "reader",
    INTROSPECTION_CLIENT_SECRET: "test-reader", OPERATOR_CLIENT_ID: "operator", OPERATOR_CLIENT_SECRET: "test-operator",
    ADMIN_BASE_URL: "https://admin.example/", BROWSER_CLIENT_ID: "browser-domain",
    BROWSER_MATRIX_CLIENT_ID: "browser-matrix", DRIVE_COMPANION_CLIENT_ID: "drive-companion",
    BROWSER_ORIGINS: '["https://web.atum.test"]',
  })) vi.stubEnv(`ATUM_MATRIX_${name}`, value);

  state.responses.set("matrix_resolve_principal", { data: owner });
  state.responses.set("roster_policy_effective", { data: { audience: "internal", entries: [] } });
  state.responses.set("matrix_wallet", { data: wallet });
  state.responses.set("matrix_wallet_history", { data: [] });
  state.responses.set("matrix_agents_projection", { data: agents });
  state.fetch.mockImplementation(async (input: RequestInfo | URL, init?: RequestInit) => {
    const request = new Request(input, init);
    const name = decodeURIComponent(new URL(request.url).pathname.split("/").at(-1)!);
    const body = await request.json() as Record<string, unknown>;
    state.calls.push({ name, body, acceptProfile: request.headers.get("accept-profile"), contentProfile: request.headers.get("content-profile") });
    const result = state.responses.get(name) ?? { error: { message: "matrix_pending" }, status: 503 };
    return result.error
      ? Response.json(result.error, { status: result.status ?? 500 })
      : Response.json(result.data);
  });
  // Exercise the real Supabase RPC request serializer, not a hand-written schema/rpc object.
  state.client.mockReturnValue(createClient("https://rest.atum.test", "test-only-synthetic-service-key", {
    auth: { autoRefreshToken: false, persistSession: false }, global: { fetch: state.fetch },
  }));
  state.introspect.mockImplementation(async (token: string) => claims(token === "native-token" ? "native" : token === "browser-matrix-token" ? "browser-matrix" : "browser-domain"));
  state.userStatus.mockResolvedValue("active");
}

function browser(path: string, resource: "me" | "agents" | "wallet" | "wallet-history", options: {
  origin?: string; token?: string; cookie?: string;
} = {}) {
  return handleMatrixBrowserDomain(new Request(`https://api.example/api/matrix/web/v1${path}`, {
    headers: { authorization: `Bearer ${options.token ?? "browser-token"}`,
      ...(options.origin === undefined ? {} : { origin: options.origin }), ...(options.cookie ? { cookie: options.cookie } : {}) },
  }), resource);
}

function native(path: string, resource: "me" | "agents" | "wallet", options: { origin?: string; token?: string } = {}) {
  return handleMatrixDomain(new Request(`https://api.example/api/matrix/v1${path}`, {
    headers: { authorization: `Bearer ${options.token ?? "native-token"}`, ...(options.origin ? { origin: options.origin } : {}) },
  }), resource);
}

afterEach(() => {
  vi.unstubAllEnvs();
  vi.clearAllMocks();
  state.calls.length = 0;
  state.responses.clear();
});

it("crosses a real loopback PostgREST request with the resolved owner and server-only schema", async () => {
  configure();
  const received: Array<{ path: string; profile: string | undefined; body: unknown }> = [];
  const server = createServer(async (request, response) => {
    const chunks: Buffer[] = [];
    for await (const chunk of request) chunks.push(Buffer.from(chunk));
    received.push({ path: request.url!, profile: request.headers["content-profile"] as string | undefined,
      body: JSON.parse(Buffer.concat(chunks).toString("utf8")) });
    response.setHeader("content-type", "application/json");
    response.end(JSON.stringify(request.url?.endsWith("matrix_resolve_principal") ? owner : wallet));
  });
  try {
    await new Promise<void>((resolve, reject) => { server.once("error", reject); server.listen(0, "127.0.0.1", resolve); });
    const address = server.address();
    if (!address || typeof address === "string") throw Error("loopback fixture did not bind");
    state.client.mockReturnValue(createClient(`http://127.0.0.1:${address.port}`, "test-only-synthetic-service-key", {
      auth: { autoRefreshToken: false, persistSession: false },
    }));
    const response = await handleMatrixBrowserDomain(new Request("https://api.example/api/matrix/web/v1/wallet", {
      headers: { origin: "https://web.atum.test", authorization: "Bearer browser-token", "x-atum-principal": otherPrincipal },
    }), "wallet");
    expect(response.status).toBe(200); expect((await response.json()).balances.available).toBe(12);
    expect(received).toEqual([
      { path: "/rest/v1/rpc/matrix_resolve_principal", profile: "atum", body: { p_issuer: owner.issuer, p_subject: owner.subject } },
      { path: "/rest/v1/rpc/matrix_wallet", profile: "atum", body: { p_owner: owner.principal } },
    ]);
    expect(response.headers.get("set-cookie")).toBeNull();
  } finally {
    server.closeAllConnections();
    await new Promise<void>(resolve => server.close(() => resolve()));
  }
});

it("answers CORS preflight before providers and refuses missing or foreign origins before MAS or PostgREST", async () => {
  configure();
  const allowed = await handleMatrixBrowserDomain(new Request("https://api.example/api/matrix/web/v1/me", {
    method: "OPTIONS", headers: { origin: "https://web.atum.test" },
  }), "me");
  expect(allowed.status).toBe(204);
  expect(allowed.headers.get("access-control-allow-origin")).toBe("https://web.atum.test");
  expect(allowed.headers.get("access-control-allow-methods")).toBe("GET, POST, DELETE");
  expect(state.introspect).not.toHaveBeenCalled();
  expect(state.fetch).not.toHaveBeenCalled();

  for (const origin of [undefined, "https://evil.atum.test"]) {
    const denied = await browser("/me", "me", origin === undefined ? {} : { origin });
    expect(denied.status).toBe(403);
    expect(await denied.json()).toEqual({ error: "matrix_403" });
    expect(denied.headers.get("access-control-allow-origin")).toBeNull();
    expect(denied.headers.get("vary")).toBe("Origin");
  }
  expect(state.introspect).not.toHaveBeenCalled();
  expect(state.fetch).not.toHaveBeenCalled();
});

it("fails closed before providers for disabled, partial, colliding, and malformed browser configuration", async () => {
  const cases = [
    { ATUM_MATRIX_DOMAIN_ENABLED: "false" },
    { ATUM_MATRIX_BROWSER_CLIENT_ID: "", ATUM_MATRIX_BROWSER_ORIGINS: "[]" },
    { ATUM_MATRIX_BROWSER_CLIENT_ID: "" },
    { ATUM_MATRIX_BROWSER_ORIGINS: "[]" },
    { ATUM_MATRIX_BROWSER_CLIENT_ID: "native" },
    { ATUM_MATRIX_BROWSER_ORIGINS: '["https://web.atum.test/"]' },
  ];
  for (const patch of cases) {
    vi.unstubAllEnvs(); vi.clearAllMocks(); state.calls.length = 0; state.responses.clear(); configure();
    for (const [key, value] of Object.entries(patch)) vi.stubEnv(key, value);
    const response = await browser("/me", "me", { origin: "https://web.atum.test" });
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "matrix_503" });
    expect(state.introspect).not.toHaveBeenCalled();
    expect(state.fetch).not.toHaveBeenCalled();
  }
});

it("uses the browser-domain client for the same owner, wallet, and agents as native, through real schema RPC calls", async () => {
  configure();
  const browserMe = await browser("/me", "me", { origin: "https://web.atum.test", cookie: "legacy=no" });
  const browserWallet = await browser("/wallet", "wallet", { origin: "https://web.atum.test", cookie: "legacy=no" });
  const browserAgents = await browser("/agents", "agents", { origin: "https://web.atum.test" });
  const nativeMe = await native("/me", "me");
  const nativeWallet = await native("/wallet", "wallet");
  const nativeAgents = await native("/agents", "agents");

  expect([browserMe, browserWallet, browserAgents, nativeMe, nativeWallet, nativeAgents].map(response => response.status)).toEqual([200, 200, 200, 200, 200, 200]);
  expect(await browserMe.json()).toEqual(owner);
  expect(await nativeMe.json()).toEqual({ ...owner, betaFeatures: true });
  expect(await browserWallet.json()).toEqual(await nativeWallet.json());
  expect(await browserAgents.json()).toEqual(await nativeAgents.json());
  expect(browserMe.headers.get("access-control-allow-origin")).toBe("https://web.atum.test");
  expect(browserMe.headers.get("set-cookie")).toBeNull();
  // RPC calls are POSTs, so PostgREST selects its schema through Content-Profile.
  expect(state.calls.every(call => call.acceptProfile === null && call.contentProfile === "atum")).toBe(true);
  expect(state.calls.filter(call => call.name === "roster_policy_effective").map(call => call.body))
    .toEqual([{ p_owner: owner.principal }]);
  expect(state.calls.filter(call => call.name === "matrix_wallet").every(call => call.body.p_owner === owner.principal)).toBe(true);
  expect(JSON.stringify([owner, wallet, agents])).not.toContain(otherPrincipal);
});

it("keeps client and origin separation: browser Matrix tokens and native origins are refused", async () => {
  configure();
  const matrixToken = await browser("/me", "me", { origin: "https://web.atum.test", token: "browser-matrix-token" });
  expect(matrixToken.status).toBe(401);
  expect(state.fetch).not.toHaveBeenCalled();

  vi.clearAllMocks();
  const nativeOrigin = await native("/me", "me", { origin: "https://web.atum.test" });
  expect(nativeOrigin.status).toBe(403);
  expect(state.introspect).not.toHaveBeenCalled(); expect(state.fetch).not.toHaveBeenCalled();

  const browserTokenOnNative = await native("/me", "me", { token: "browser-token" });
  expect(browserTokenOnNative.status).toBe(401);
  expect(state.fetch).not.toHaveBeenCalled();
});

it("does fresh token introspection for every read and refuses principal injection", async () => {
  configure();
  state.introspect.mockReset()
    .mockResolvedValueOnce(claims("browser-domain"))
    .mockResolvedValueOnce(claims("browser-domain", false));
  expect((await browser("/wallet", "wallet", { origin: "https://web.atum.test" })).status).toBe(200);
  expect((await browser("/wallet", "wallet", { origin: "https://web.atum.test" })).status).toBe(401);
  expect(state.introspect).toHaveBeenCalledTimes(2);
  expect(state.calls.filter(call => call.name === "matrix_wallet")).toHaveLength(1);

  state.introspect.mockResolvedValue(claims("browser-domain"));
  const headerInjection = await handleMatrixBrowserDomain(new Request("https://api.example/api/matrix/web/v1/wallet", {
    headers: { origin: "https://web.atum.test", authorization: "Bearer browser-token", "x-atum-principal": otherPrincipal },
  }), "wallet");
  expect(headerInjection.status).toBe(200);
  const queryInjection = await handleMatrixBrowserDomain(new Request(`https://api.example/api/matrix/web/v1/wallet?principal=${otherPrincipal}`, {
    headers: { origin: "https://web.atum.test", authorization: "Bearer browser-token" },
  }), "wallet");
  expect(queryInjection.status).toBe(400);
  expect(state.calls.filter(call => call.name === "matrix_wallet").every(call => call.body.p_owner === owner.principal)).toBe(true);
});

it("redacts provider failures with allowed-origin CORS and never reuses a cached handler after config turns invalid", async () => {
  configure();
  for (const [error, expected, retryAfter] of [
    [{ message: "secret upstream detail" }, 503, null],
    [{ message: "matrix_denied" }, 403, null],
    [{ code: "PT429", message: "matrix_rate_limited", details: "42" }, 429, "42"],
  ] as const) {
    state.responses.set("matrix_resolve_principal", { error, status: expected === 429 ? 429 : 500 });
    const response = await browser("/me", "me", { origin: "https://web.atum.test" });
    expect(response.status).toBe(expected);
    expect(await response.json()).toEqual({ error: `matrix_${expected}` });
    expect(response.headers.get("access-control-allow-origin")).toBe("https://web.atum.test");
    expect(response.headers.get("retry-after")).toBe(retryAfter);
  }

  state.responses.set("matrix_resolve_principal", { data: owner });
  expect((await browser("/me", "me", { origin: "https://web.atum.test" })).status).toBe(200);
  const beforeInvalid = state.introspect.mock.calls.length;
  vi.stubEnv("ATUM_MATRIX_BROWSER_ORIGINS", '["https://web.atum.test/"]');
  const invalid = await browser("/me", "me", { origin: "https://web.atum.test" });
  expect(invalid.status).toBe(503);
  expect(invalid.headers.get("access-control-allow-origin")).toBeNull();
  expect(state.introspect).toHaveBeenCalledTimes(beforeInvalid);
});

it("admits browser_combined on browser routes only with urn:atum:account and keeps native/browser separation", async () => {
  configure();
  const browserCombined = "01M9ASSG4EGJ1WAB2RJX6KEJS1";
  const macCombined = "01M9ASSG4DC6M2K0MTMGDT8JPC";
  vi.stubEnv("ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID", browserCombined);
  vi.stubEnv("ATUM_MATRIX_MAC_COMBINED_CLIENT_ID", macCombined);
  const now = Math.floor(Date.now() / 1000);
  const combinedScope = "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:WEBDEVICE123";
  const missingAccountScope = "openid urn:matrix:client:api:* urn:matrix:client:device:WEBDEVICE123";
  state.introspect.mockImplementation(async (token: string) => {
    if (token === "web-combined") return { active: true, client_id: browserCombined, token_type: "access_token", scope: combinedScope, sub: owner.subject, nbf: now - 10, exp: now + 60 };
    if (token === "web-combined-no-account") return { active: true, client_id: browserCombined, token_type: "access_token", scope: missingAccountScope, sub: owner.subject, nbf: now - 10, exp: now + 60 };
    if (token === "mac-combined") return { active: true, client_id: macCombined, token_type: "access_token", scope: combinedScope, sub: owner.subject, nbf: now - 10, exp: now + 60 };
    return claims("browser-domain");
  });

  const ok = await browser("/me", "me", { origin: "https://web.atum.test", token: "web-combined" });
  expect(ok.status).toBe(200);
  expect(await ok.json()).toEqual(owner);
  expect((await browser("/me", "me", { origin: "https://web.atum.test", token: "web-combined-no-account" })).status).toBe(401);
  expect((await browser("/me", "me", { origin: "https://web.atum.test", token: "mac-combined" })).status).toBe(401);
  expect((await native("/me", "me", { token: "web-combined" })).status).toBe(401);
  expect((await native("/me", "me", { token: "mac-combined" })).status).toBe(200);

  // Malformed browser combined ID fails closed with 503.
  vi.stubEnv("ATUM_MATRIX_BROWSER_COMBINED_CLIENT_ID", "not-a-ulid");
  expect((await browser("/me", "me", { origin: "https://web.atum.test", token: "web-combined" })).status).toBe(503);
});
