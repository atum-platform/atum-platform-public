// @vitest-environment node
import { NextRequest } from "next/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

/**
 * The iPhone's sign-in through the real middleware, route modules and environment parsing
 * (spec/mobile-native-api/v1 §4, §6). Unit tests call the handlers directly; this crosses
 * the edge the way a request does, with only MAS and the database stubbed.
 */

const state = vi.hoisted(() => ({ browserSession: vi.fn(), service: vi.fn(), mas: vi.fn(), rpc: vi.fn() }));
vi.mock("server-only", () => ({}));
vi.mock("@supabase/ssr", () => ({ createServerClient: state.browserSession }));
vi.mock("@/lib/supabase/config", () => ({
  getSupabaseConfig: () => ({ url: "https://supabase.example", anonKey: "test-only" }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: state.service }));
vi.mock("@/lib/matrix-authority", async (original) => ({
  ...(await original<typeof import("@/lib/matrix-authority")>()),
  masAuthority: () => ({
    introspect: (...args: unknown[]) => state.mas("introspect", ...args),
    session: (...args: unknown[]) => state.mas("session", ...args),
    userStatus: (...args: unknown[]) => state.mas("userStatus", ...args),
    userMatrixId: (...args: unknown[]) => state.mas("userMatrixId", ...args),
    agentUser: (...args: unknown[]) => state.mas("agentUser", ...args),
  }),
}));

import { middleware } from "./middleware";
import * as association from "./app/.well-known/apple-app-site-association/route";
import * as appLinkCallback from "./app/atum/app-link/[nonce]/route";
import * as callback from "./app/oauth/ios/callback/route";
import * as nativeMe from "./app/api/matrix/v1/me/route";
import * as browserMe from "./app/api/matrix/web/v1/me/route";

const API = "https://api.atum.test";
const NAVIGATE = { accept: "text/html,*/*", "sec-fetch-dest": "document", "sec-fetch-mode": "navigate" };
const ISSUER = "https://auth.atum.test/";
const CLIENTS = {
  mac: "01J00000000000000000000003", iosDomain: "01JPHNDXPQ7R8S9T0V2W3X4Y5Z", iosMatrix: "01JPHNMXPQ7R8S9T0V2W3X4Y5Z",
  browserDomain: "01JWEBCXPQ7R8S9T0V2W3X4Y5Z", browserMatrix: "01JWEBMXPQ7R8S9T0V2W3X4Y5Z", drive: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
};
const WEB_ORIGIN = "https://web.atum.test";
const OWNER = { issuer: ISSUER, subject: "01JZZZZZZZZZZZZZZZZZZZZZZA", principal: "18000000-0000-4000-8000-000000000001" };
const SECRET_QUERY = "code=test-only-code-7f3a&state=test-only-state-9c1e";
const APP_LINK_NONCE = "N".repeat(43);

const env = (values: Record<string, string>) => Object.entries(values).forEach(([name, value]) => vi.stubEnv(name, value));
beforeEach(() => env({
  // Production's hostname split: navigations on the API host normally move to account.
  ATUM_API_HOSTNAME: "api.atum.test", ATUM_ACCOUNT_ORIGIN: "https://account.atum.test",
  ATUM_MATRIX_DOMAIN_ENABLED: "true", ATUM_MATRIX_ISSUER: ISSUER, ATUM_MATRIX_NATIVE_CLIENT_ID: CLIENTS.mac,
  ATUM_MATRIX_INTROSPECTION_CLIENT_ID: "01JREADERXPQ7R8S9T0V2W3X4Y", ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET: "test-only",
  ATUM_MATRIX_OPERATOR_CLIENT_ID: "01JOPERATRPQ7R8S9T0V2W3X4Y", ATUM_MATRIX_OPERATOR_CLIENT_SECRET: "test-only",
  ATUM_MATRIX_ADMIN_BASE_URL: "https://admin.atum.test/",
  ATUM_MATRIX_BROWSER_CLIENT_ID: CLIENTS.browserDomain, ATUM_MATRIX_BROWSER_ORIGINS: JSON.stringify([WEB_ORIGIN]),
  ATUM_MATRIX_BROWSER_MATRIX_CLIENT_ID: CLIENTS.browserMatrix, ATUM_MATRIX_DRIVE_COMPANION_CLIENT_ID: CLIENTS.drive,
  ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID: CLIENTS.iosDomain, ATUM_MATRIX_IOS_MATRIX_CLIENT_ID: CLIENTS.iosMatrix,
}));
afterEach(() => {
  try { expect(state.browserSession).not.toHaveBeenCalled(); }
  finally { vi.unstubAllEnvs(); vi.resetAllMocks(); vi.restoreAllMocks(); }
});

describe("the association file and callback page on the API host", () => {
  it.each([
    ["/.well-known/apple-app-site-association", association.GET],
    [`/oauth/ios/callback?${SECRET_QUERY}`, callback.GET],
    [`/atum/app-link/${APP_LINK_NONCE}?${SECRET_QUERY}`,
      () => appLinkCallback.GET(new Request(`${API}/atum/app-link/${APP_LINK_NONCE}?${SECRET_QUERY}`),
        { params: Promise.resolve({ nonce: APP_LINK_NONCE }) })],
  ] as const)("%s passes the edge unredirected, even as a browser navigation, and answers itself", async (path, handle) => {
    const logs = (["log", "info", "warn", "error", "debug", "trace"] as const).map((level) => vi.spyOn(console, level));
    const edge = await middleware(new NextRequest(`${API}${path}`, { headers: NAVIGATE }));
    expect(edge.headers.get("x-middleware-next")).toBe("1");
    expect(edge.headers.get("location")).toBeNull();
    expect(edge.headers.get("set-cookie")).toBeNull();
    const response = await handle();
    expect(response.status).toBe(200);
    expect(response.headers.get("location")).toBeNull();
    expect(response.headers.get("set-cookie")).toBeNull();
    // Nothing on the way logs the request, so the callback's code and state reach no application log.
    for (const spy of logs) expect(spy).not.toHaveBeenCalled();
    expect(await response.text()).not.toContain("test-only");
  });

  it("serves the association as JSON and the callback as an uncached, unreferred page", async () => {
    const file = await association.GET();
    expect(file.headers.get("content-type")).toBe("application/json");
    expect(await file.json()).toEqual({
      applinks: { details: [{ appIDs: ["7D5FC62RXD.com.atum.mobile"], components: [
        { "/": "/oauth/ios/callback" }, { "/": "/atum/app-link/*" },
      ] }] },
      webcredentials: { apps: ["7D5FC62RXD.com.atum.mobile"] },
    });
    const page = await callback.GET();
    expect(page.headers.get("cache-control")).toBe("no-store");
    expect(page.headers.get("referrer-policy")).toBe("no-referrer");
    expect(page.headers.get("content-type")).toBe("text/html; charset=utf-8");
  });

  it("still moves a person's navigation to a neighbouring path off the API host", async () => {
    const edge = await middleware(new NextRequest(`${API}/oauth/ios/callbacks?${SECRET_QUERY}`, { headers: NAVIGATE }));
    expect(edge.status).toBe(308);
    expect(new URL(edge.headers.get("location")!).host).toBe("account.atum.test");
  });

  it("refuses a malformed app-link nonce without reflecting its query", async () => {
    const response = await appLinkCallback.GET(new Request(`${API}/atum/app-link/short?${SECRET_QUERY}`),
      { params: Promise.resolve({ nonce: "short" }) });
    expect(response.status).toBe(404);
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.text()).not.toContain("test-only");
  });
});

describe("phone tokens on the domain routes, configured from the environment", () => {
  function introspects(clientId: string) {
    const now = Math.floor(Date.now() / 1000);
    state.mas.mockImplementation(async (kind: string) => {
      if (kind !== "introspect") throw new Error(`unexpected MAS ${kind}`);
      return { active: true, client_id: clientId, token_type: "access_token", scope: "openid", sub: OWNER.subject, exp: now + 300, nbf: now - 1 };
    });
    state.service.mockReturnValue({ schema: () => ({ rpc: async (name: string) => {
      state.rpc(name);
      if (name === "roster_policy_effective") return { data: { audience: "public", entries: [] }, error: null };
      return name === "matrix_resolve_principal" ? { data: OWNER, error: null } : { data: null, error: { code: "P0001", message: "test-only" } };
    } }) });
  }
  const native = () => nativeMe.GET(new Request(`${API}/api/matrix/v1/me`, { headers: { authorization: "Bearer test-only" } }));
  const browser = () => browserMe.GET(new Request(`${API}/api/matrix/web/v1/me`,
    { headers: { authorization: "Bearer test-only", origin: WEB_ORIGIN } }));

  it("admits the iOS domain client natively, and the browser adapter refuses it", async () => {
    introspects(CLIENTS.iosDomain);
    const me = await native();
    expect(me.status).toBe(200);
    expect(await me.json()).toEqual({ ...OWNER, betaFeatures: false });
    expect((await browser()).status).toBe(401);
  });

  it.each([CLIENTS.iosMatrix, CLIENTS.browserDomain, CLIENTS.browserMatrix, CLIENTS.drive])("refuses %s natively", async (client) => {
    introspects(client);
    expect((await native()).status).toBe(401);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("refuses every phone token once the iOS domain client is unset, and the Mac carries on", async () => {
    vi.stubEnv("ATUM_MATRIX_IOS_DOMAIN_CLIENT_ID", "");
    introspects(CLIENTS.iosDomain);
    expect((await native()).status).toBe(401);
    introspects(CLIENTS.mac);
    expect((await native()).status).toBe(200);
  });

  it("answers 503 to everyone, the Mac included, when two configured clients share an ID", async () => {
    vi.stubEnv("ATUM_MATRIX_IOS_MATRIX_CLIENT_ID", CLIENTS.drive);
    introspects(CLIENTS.mac);
    const response = await native();
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "matrix_503" });
    expect(state.mas).not.toHaveBeenCalled();
  });
});
