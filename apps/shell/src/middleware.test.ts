import { NextRequest } from "next/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const desktopRouteModules = import.meta.glob("./app/api/desktop/v1/**/route.ts");

const state = vi.hoisted(() => ({
  user: { id: "49000000-0000-4000-8000-000000000001" } as { id: string } | null,
  rpcResult: { data: true, error: null } as { data: unknown; error: unknown },
  rpc: vi.fn(),
  getUser: vi.fn(),
  cookieRotations: [] as Array<{ name: string; value: string; options?: Record<string, unknown> }>,
}));

vi.mock("@supabase/ssr", () => ({
  createServerClient: vi.fn((_url: string, _key: string, options: {
    cookies: { setAll: (cookies: typeof state.cookieRotations) => void };
  }) => ({
    auth: { getUser: state.getUser.mockImplementation(async () => {
      if (state.cookieRotations.length > 0) options.cookies.setAll(state.cookieRotations);
      return { data: { user: state.user } };
    }) },
    schema: vi.fn(() => ({
      rpc: state.rpc.mockImplementation(async () => state.rpcResult),
    })),
  })),
}));

vi.mock("@/lib/supabase/config", () => ({
  getSupabaseConfig: vi.fn(() => ({ url: "http://127.0.0.1:55321", anonKey: "local-anon" })),
}));

import {
  bypassesBrowserSession,
  isClaimRedemptionEntryPoint,
  isMasAdminRoute,
  middleware,
  requiresActiveBrowserMembership,
} from "./middleware";
import { getSupabaseConfig } from "@/lib/supabase/config";

const originalMembershipFlag = process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED;

beforeEach(() => {
  state.user = { id: "49000000-0000-4000-8000-000000000001" };
  state.rpcResult = { data: true, error: null };
  state.cookieRotations = [];
  state.rpc.mockClear();
  state.getUser.mockClear();
  process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED = "true";
});

afterEach(() => {
  if (originalMembershipFlag === undefined) delete process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED;
  else process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED = originalMembershipFlag;
});

describe("browser-session middleware boundary", () => {
  it("bypasses browser sessions only for the exact MCP paths", async () => {
    expect(bypassesBrowserSession("/api/mcp/owner-chats")).toBe(true);
    expect(bypassesBrowserSession("/api/mcp/owner-chats/other")).toBe(false);
    expect(bypassesBrowserSession("/api/mcp/google")).toBe(true);
    expect(bypassesBrowserSession("/api/mcp/google/other")).toBe(false);
    expect(bypassesBrowserSession("/api/mcp/agent-learning")).toBe(true);
    expect(bypassesBrowserSession("/api/mcp/agent-learning/other")).toBe(false);
    expect(bypassesBrowserSession("/api/mcp/other")).toBe(false);
    state.user = null;
    const response = await middleware(new NextRequest("http://atum.test/api/mcp/agent-learning", { method: "POST" }));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
    expect(state.getUser).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it.each(["phone", "desktop-peer"])("allows cookie-free GET /api/work/%s/jwks without redirecting to /login, while refusing non-GET and subpaths", async (purpose) => {
    state.user = null;
    const ok = await middleware(new NextRequest(`http://atum.test/api/work/${purpose}/jwks`, { method: "GET" }));
    expect(ok.status).toBe(200);
    expect(ok.headers.get("x-middleware-next")).toBe("1");
    expect(ok.headers.get("location")).toBeNull();
    expect(state.getUser).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();

    for (const [method, url] of [
      ["POST", `http://atum.test/api/work/${purpose}/jwks`],
      ["DELETE", `http://atum.test/api/work/${purpose}/jwks`],
      ["PUT", `http://atum.test/api/work/${purpose}/jwks`],
      ["GET", `http://atum.test/api/work/${purpose}/jwks/extra`],
    ] as const) {
      state.getUser.mockClear();
      const res = await middleware(new NextRequest(url, { method }));
      expect(res.status, `${method} ${url}`).toBe(307);
      expect(res.headers.get("location"), `${method} ${url}`).toContain("/login");
      expect(state.getUser, `${method} ${url}`).toHaveBeenCalledOnce();
    }
  });
  it("ships no retired desktop Store, commerce, or monthly-hiring route", () => {
    const retired = Object.keys(desktopRouteModules).filter((path) =>
      path.startsWith("./app/api/desktop/v1/store/")
      || path.startsWith("./app/api/desktop/v1/agents/hiring/")
      || path === "./app/api/desktop/v1/protons/purchases/route.ts"
      || path === "./app/api/desktop/v1/protons/entitlements/route.ts",
    );
    expect(retired).toEqual([]);
  });

  it("refreshes the legacy claim session but skips irrelevant browser auth for a Matrix return", async () => {
    state.cookieRotations=[{ name:"rotated-session",value:"new" }];
    const legacy=await middleware(new NextRequest("http://atum.test/link/claim"));
    expect(state.getUser).toHaveBeenCalledOnce();
    expect(legacy.cookies.get("rotated-session")?.value).toBe("new");
    state.getUser.mockClear();
    vi.stubEnv("ATUM_MATRIX_DOMAIN_ENABLED","true");
    vi.stubEnv("ATUM_MATRIX_APP_LINKS_ENABLED","true");
    try {
      const response=await middleware(new NextRequest("http://atum.test/link/claim",{headers:{cookie:"atum_matrix_link_hint=1"}}));
      expect(state.getUser).not.toHaveBeenCalled();
      expect(response.headers.get("cache-control")).toBe("private, no-store");
      expect(response.headers.get("referrer-policy")).toBe("no-referrer");
    } finally { vi.unstubAllEnvs(); }
  });
  it.each([
    "/api/desktop/v1/apps",
    "/api/desktop/v1/apps/moon/connect/status",
    "/api/managed-model/access",
    "/api/managed-model/reservations",
    "/api/managed-model/chat/completions",
    "/api/provider-connections/opencode-go/v1/chat/completions",
    "/botatum_ABCDEFGHIJKL_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/sendMessage",
    "/file/botatum_ABCDEFGHIJKL_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/media/opaque",
    "/file/media/opaque/photo.final.jpg",
    "/api/bot-api/atum_ABCDEFGHIJKL_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/getMe",
    "/api/bot-api-file/atum_ABCDEFGHIJKL_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/media/opaque",
    "/api/bot-api-capability/media/opaque/photo.final.jpg",
    "/api/payments/payos/webhook",
    "/api/mail-feedback/ses",
    "/payments/return",
    "/payments/protons",
    "/api/apps/moon/advisory-context",
    "/api/apps/andy/advisory-context",
    "/api/apps/v1/submissions",
    "/api/apps/v1/submissions/11111111-1111-4111-8111-111111111111",
    "/api/apps/v1/submissions/11111111-1111-4111-8111-111111111111/complete",
    "/api/apps/v1/submissions/11111111-1111-4111-8111-111111111111/verify-domain",
    "/api/apps/v1/submissions/11111111-1111-4111-8111-111111111111/withdraw",
    "/api/apps/v1/submissions/11111111-1111-4111-8111-111111111111/files/0000000000000000000000000000000000000000000000000000000000000000",
    "/api/matrix/v1/me",
    "/api/matrix/v1/local-hermes",
    "/api/matrix/v1/local-hermes/invocations",
    "/api/matrix/v1/aliases/check",
    "/api/matrix/v1/aliases/lookup",
    "/api/matrix/v1/aliases/claim",
    "/api/matrix/v1/preferences/pet-roaming",
    "/api/matrix/v1/companies",
    "/api/matrix/v1/companies/7c9e6679-7425-40de-944b-e07fc1f90ae7",
    "/api/matrix/v1/companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/invite",
    "/api/matrix/v1/companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/accept",
    "/api/matrix/v1/companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/remove-member",
    "/api/matrix/v1/companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/create-project",
    "/api/matrix/v1/companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/project-member",
    "/api/matrix/v1/aliases/current",
    "/api/matrix/v1/aliases/rename",
  ])("allows independently authenticated route %s to reach its bearer validation", (pathname) => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
  });

  it.each([
    "/api/devices",
    "/api/devices/pairing/request",
    "/api/devices/11111111-1111-4111-8111-111111111111/revoke",
    "/api/actions/completions",
    "/api/device-jobs",
    "/api/device-jobsx/claim",
    "/api/matrix",
    "/api/matrixfoo",
    "/api/matrix-other/v1/me",
    "/api/matrix/../dashboard",
    "/api/matrix/v1/../../api/conversations",
    "/api/apps/moon",
    "/api/apps/moon/advisory-context/other",
    "/api/apps/moon/other/advisory-context",
    "/api/apps/moon/advisory-context-extra",
    "/api/apps/v1/submissions/",
    "/api/apps/v1/submissions/not-a-uuid",
    "/api/apps/v1/submissions/11111111-1111-4111-8111-111111111111/review",
    "/api/apps/v1/submissions/11111111-1111-4111-8111-111111111111/files/../../dashboard",
    "/api/apps/v1/other",
    "/api/payments/payos/webhook/other",
    "/api/mail-feedback/ses/other",
    "/api/mail-feedback",
    "/payments/return/other",
    "/payments/protons/other",
  ])("keeps owner route %s behind the browser session", (pathname) => {
    expect(bypassesBrowserSession(pathname)).toBe(false);
  });

  it.each([
    "/sw.js",
    "/api/cron/app-lifecycle",
    "/api/platform/messages",
  ])("preserves the existing non-browser bypass for %s", (pathname) => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
  });

  it.each([
    "/api/conversations",
    "/api/invites/redeem",
    "/invite/opaque-token",
    "/qr",
  ])("requires active membership on protected browser path %s", (pathname) => {
    expect(requiresActiveBrowserMembership(pathname)).toBe(true);
  });

  it.each([
    "/",
    "/login",
    "/auth/callback",
    "/api/identity/ensure",
    "/api/platform/messages",
    "/api/desktop/v1/apps",
    "/api/managed-model/chat/completions",
    "/api/provider-connections/opencode-go/v1/chat/completions",
    "/j/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
    "/j",
    "/j/lookup",
    "/admin",
    "/admin/sign-in",
    "/admin/auth/callback",
    "/admin/mission-control",
    "/admin/mission-control/api/snapshot",
    "/admin/mission-control/api/people",
    "/admin/mission-control/api/activity",
    "/admin/dashboard",
    "/admin/releases",
    "/admin/money",
    "/admin/system",
    "/admin/reports",
    "/admin/people",
    "/admin/people/43500000-0000-4000-8000-000000000002",
  ])("keeps bootstrap or independent authority path %s outside membership middleware", (pathname) => {
    expect(requiresActiveBrowserMembership(pathname)).toBe(false);
  });

  it("admits only the exact MAS admin routes to their route-owned guards", async () => {
    state.user = null;
    for (const pathname of ["/admin", "/admin/sign-in", "/admin/auth/callback", "/admin/dashboard", "/admin/people",
      "/admin/releases", "/admin/money", "/admin/system", "/admin/reports",
      "/admin/people/43500000-0000-4000-8000-000000000002",
      "/admin/mission-control",
      "/admin/mission-control/api/snapshot", "/admin/mission-control/api/people", "/admin/mission-control/api/activity"]) {
      expect(isMasAdminRoute(pathname)).toBe(true);
      const response = await middleware(new NextRequest(`http://atum.test${pathname}`));
      expect(response.headers.get("x-middleware-next")).toBe("1");
      expect(response.headers.get("location")).toBeNull();
      if (pathname === "/admin/reports" || pathname === "/admin/people") {
        expect(response.headers.get("cache-control")).toBe("private, no-store");
      }
    }
    for (const pathname of ["/admin/mission-control/other", "/admin/sign-in/other", "/admin/auth/callback/other", "/admin/dashboard/other", "/api/admin/dashboard",
      "/admin/reports/other", "/admin/system/other",
      "/admin/people/not-a-uuid", "/admin/people/43500000-0000-4000-8000-000000000002/events",
      "/admin/people/43500000-0000-4000-8000-00000000000G", "/api/admin/people",
      "/admin/mission-control/api/other", "/admin/mission-control/api/activity/other"]) {
      expect(isMasAdminRoute(pathname)).toBe(false);
      expect(requiresActiveBrowserMembership(pathname)).toBe(true);
      const response = await middleware(new NextRequest(`http://atum.test${pathname}`));
      expect(response.status).toBe(307);
      expect(new URL(response.headers.get("location")!).pathname).toBe("/login");
    }
  });

  it("serves the invite-link landing page to a signed-out visitor without a login redirect", async () => {
    state.user = null;
    for (const path of ["/j/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", "/j", "/j/lookup"]) {
      const response = await middleware(new NextRequest(`http://atum.test${path}`));
      expect(response.headers.get("location")).toBeNull();
      expect(response.status).toBe(200);
    }
    // Only the join page itself: a lookalike prefix still needs a session.
    expect(requiresActiveBrowserMembership("/join")).toBe(true);
    expect(requiresActiveBrowserMembership("/jx/lookup")).toBe(true);
  });

  it("permits a protected browser request only after the self-bound RPC returns true", async () => {
    const response = await middleware(new NextRequest("http://atum.test/api/conversations"));
    expect(response.status).toBe(200);
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(state.rpc).toHaveBeenCalledWith("has_active_account_membership");
  });

  it.each(["me", "local-hermes", "local-hermes/invocations", "apps/moon/connection", "apps/moon/connect", "apps/moon/connect/confirm", "apps/moon/disconnect", "apps/moon/bot/intake", "apps/acme/bot/start",
    "apps", "apps/river/manifest", "apps/river/launch", "apps/river_notes/connection",
    "apps/river/proxy", "apps/river/proxy/invocations", "apps/river/proxy/turns", "assistant", "agents", "local-hermes/lease", "local-hermes/identity", "local-hermes/capabilities",
    "agents/7c9e6679-7425-40de-944b-e07fc1f90ae7", "agents/7c9e6679-7425-40de-944b-e07fc1f90ae7/definition",
    "agents/7c9e6679-7425-40de-944b-e07fc1f90ae7/pet", "wallet", "wallet/history",
    "companies", "companies/7c9e6679-7425-40de-944b-e07fc1f90ae7",
    "companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/invite",
    "companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/accept",
    "companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/remove-member",
    "companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/create-project",
    "companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/project-member", "preferences/pet-roaming",
    `agents/7c9e6679-7425-40de-944b-e07fc1f90ae7/skills/${"ab".repeat(32)}`])("leaves Matrix %s authentication to the route even without a cookie", async (path) => {
    state.user = null;
    const response = await middleware(new NextRequest(`http://atum.test/api/matrix/v1/${path}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
    expect(state.getUser).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it.each([
    "/api/matrix",
    "/api/matrixfoo",
    "/api/matrix-v1/me",
    "/api/matrix/../dashboard",
    "/api/matrix/v1/../../api/conversations",
  ])("does not broaden /api/matrix/ prefix bypass to lookalike or escaping traversal path %s", async (pathname) => {
    expect(bypassesBrowserSession(pathname)).toBe(false);
    state.user = null;
    const response = await middleware(new NextRequest(`http://atum.test${pathname}`));
    expect(response.status).toBe(307);
    expect(new URL(response.headers.get("location")!).pathname).toBe("/login");
  });

  it("rejects raw dot-segment traversal paths in bypassesBrowserSession", () => {
    expect(bypassesBrowserSession("/api/matrix/v1/apps/../manifest")).toBe(false);
  });

  // ST2: after a purchase the app reads the pet library, the agent's pets, the
  // company wallet and its cloud files with its MAS bearer. A login redirect here
  // left a buyer unable to see, adopt or hatch what they paid for.
  it.each(["pets", "pets/personal", `pets/content/${"ab".repeat(32)}`,
    "agents/7c9e6679-7425-40de-944b-e07fc1f90ae7/pets", "agents/7c9e6679-7425-40de-944b-e07fc1f90ae7/pets/visit",
    "companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/wallet", "companies/7c9e6679-7425-40de-944b-e07fc1f90ae7/funding",
    "cloud/file-status", "cloud/file-grants"])("lets the app's Store route %s reach its own bearer check", async (path) => {
    state.user = null;
    expect(bypassesBrowserSession(`/api/matrix/v1/${path}`)).toBe(true);
    const response = await middleware(new NextRequest(`http://atum.test/api/matrix/v1/${path}`));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
    expect(state.getUser).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  // Cloud task files: drive-ingress posts every file operation here with the controller
  // credential (spec/cloud-task-files/v1). A login redirect would fail each one.
  it("lets the controller's task-file route reach its own credential check", async () => {
    state.user = null;
    const path = "/api/matrix/v1/cloud/controller/executors/7c9e6679-7425-40de-944b-e07fc1f90ae7/files";
    expect(bypassesBrowserSession(path)).toBe(true);
    const response = await middleware(new NextRequest(`http://atum.test${path}`, { method: "POST" }));
    expect(response.headers.get("x-middleware-next")).toBe("1");
    expect(response.headers.get("location")).toBeNull();
    expect(state.getUser).not.toHaveBeenCalled();
  });

  // The iPhone's sign-in (spec/mobile-native-api/v1 §4): Apple reads the association file
  // and a browser may land on the callback page. Both answered 307 to /login before.
  it.each(["/.well-known/apple-app-site-association", "/oauth/ios/callback", `/atum/app-link/${"A".repeat(43)}`])(
    "serves the iPhone's public sign-in document %s without a browser session or cookie", async (pathname) => {
      state.user = null;
      state.cookieRotations = [{ name: "rotated-session", value: "new" }];
      expect(bypassesBrowserSession(pathname)).toBe(true);
      expect(requiresActiveBrowserMembership(pathname)).toBe(false);
      const response = await middleware(new NextRequest(`http://atum.test${pathname}?code=test-only&state=test-only`, {
        headers: { accept: "text/html", "sec-fetch-dest": "document", "sec-fetch-mode": "navigate" },
      }));
      expect(response.headers.get("x-middleware-next")).toBe("1");
      expect(response.headers.get("location")).toBeNull();
      expect(response.headers.get("set-cookie")).toBeNull();
      expect(state.getUser).not.toHaveBeenCalled();
      expect(state.rpc).not.toHaveBeenCalled();
    });

  it.each(["/.well-known/apple-app-site-association/", "/.well-known/apple-app-site-association.json",
    "/.well-known/apple-app-site-associationx", "/.well-known/assetlinks.json", "/.well-known", "/apple-app-site-association",
    "/oauth/ios/callback/", "/oauth/ios/callbacks", "/oauth/ios/callback/extra", "/oauth/ios", "/oauth/android/callback",
    "/oauth/ios/CALLBACK", "/api/oauth/ios/callback", "/atum/app-link/", `/atum/app-link/${"A".repeat(42)}`,
    `/atum/app-link/${"A".repeat(44)}`, `/atum/app-link/${"A".repeat(42)}%2F`])("keeps the iPhone's sign-in admission exact: %s", async (pathname) => {
    expect(bypassesBrowserSession(pathname)).toBe(false);
    state.user = null;
    const response = await middleware(new NextRequest(`http://atum.test${pathname}`));
    expect(response.status).toBe(307);
    // NextURL keeps a trailing slash on the redirect it builds from the request.
    expect(new URL(response.headers.get("location")!).pathname).toMatch(/^\/login\/?$/);
  });

  it.each(["moon", "andy"])("lets cookie-free %s recall reach route-owned app authentication", async (app) => {
    state.user = null;
    for (const authorization of [undefined, "Basic invalid", "Bearer app-refresh-token"]) {
      const response = await middleware(new NextRequest(`http://atum.test/api/apps/${app}/advisory-context`, {
        method: "POST",
        headers: authorization ? { authorization } : {},
        body: "{}",
      }));
      expect(response.headers.get("x-middleware-next")).toBe("1");
      expect(response.headers.get("location")).toBeNull();
    }
    expect(state.getUser).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it.each(["Bearer official-token", "Basic malformed", ""])(
    "lets only a header-qualified identity-apps GET reach route-owned desktop validation: %j",
    async (authorization) => {
      const response = await middleware(new NextRequest("http://atum.test/api/identity/apps", {
        headers: { authorization },
      }));
      expect(response.status).toBe(200);
      expect(response.headers.get("x-middleware-next")).toBe("1");
      expect(response.headers.get("location")).toBeNull();
      expect(state.getUser).not.toHaveBeenCalled();
      expect(state.rpc).not.toHaveBeenCalled();
    },
  );

  it.each(["moon", "andy"])("lets header-qualified %s withdrawal reach route-owned authentication", async (app) => {
    state.user = null;
    for (const authorization of ["Bearer official-token", "Basic malformed", ""]) {
      const response = await middleware(new NextRequest(`http://atum.test/api/identity/apps/${app}/disconnect`, {
        method: "POST", headers: { authorization },
      }));
      expect(response.headers.get("x-middleware-next")).toBe("1");
      expect(response.headers.get("location")).toBeNull();
    }
    expect(state.getUser).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it.each([
    ["GET", "/api/identity/apps/moon/disconnect"],
    ["POST", "/api/identity/apps"],
    ["POST", "/api/identity/apps/moon/disconnect/other"],
    ["POST", "/api/identity/apps/moon/other"],
  ])("keeps other identity methods and paths behind browser authentication: %s %s", async (method, path) => {
    state.user = null;
    const response = await middleware(new NextRequest(`http://atum.test${path}`, {
      method,
      headers: { authorization: "Bearer official-token" },
    }));
    expect(response.status).toBe(307);
    expect(new URL(response.headers.get("location")!).pathname).toBe("/login");
  });

  it.each([
    ["GET", "/api/identity/apps"],
    ["POST", "/api/identity/apps/moon/disconnect"],
  ])("preserves browser authentication when Authorization is absent: %s %s", async (method, path) => {
    state.user = null;
    const response = await middleware(new NextRequest(`http://atum.test${path}`, { method }));
    expect(response.status).toBe(307);
    expect(new URL(response.headers.get("location")!).pathname).toBe("/login");
    expect(state.getUser).toHaveBeenCalledOnce();
  });

  it("returns stable fail-closed API errors for inactive and unavailable membership", async () => {
    state.rpcResult = { data: false, error: null };
    const inactive = await middleware(new NextRequest("http://atum.test/api/conversations"));
    expect(inactive.status).toBe(403);
    await expect(inactive.json()).resolves.toEqual({ error: "membership_inactive" });

    state.rpcResult = { data: null, error: { message: "database unavailable" } };
    const unavailable = await middleware(new NextRequest("http://atum.test/api/conversations"));
    expect(unavailable.status).toBe(503);
    await expect(unavailable.json()).resolves.toEqual({ error: "membership_check_failed" });
  });

  it("preserves rotated auth cookies on a retryable membership failure", async () => {
    state.cookieRotations = [{
      name: "sb-auth-token",
      value: "rotated-token",
      options: { httpOnly: true, path: "/" },
    }];
    state.rpcResult = { data: null, error: { message: "database unavailable" } };
    const response = await middleware(new NextRequest("http://atum.test/api/conversations"));
    expect(response.status).toBe(503);
    expect(response.headers.get("set-cookie")).toContain("sb-auth-token=rotated-token");
  });

  it("preserves a protected page target while root performs identity bootstrap", async () => {
    state.rpcResult = { data: false, error: null };
    const response = await middleware(new NextRequest("http://atum.test/invite/opaque-token?source=email"));
    expect(response.status).toBe(307);
    const location = new URL(response.headers.get("location")!);
    expect(location.pathname).toBe("/");
    expect(location.searchParams.get("next")).toBe("/invite/opaque-token?source=email");
    expect(location.searchParams.has("membership_check")).toBe(false);
  });

  it("turns an unavailable protected page check into a retryable stop without losing cookies", async () => {
    state.cookieRotations = [{
      name: "sb-auth-token",
      value: "rotated-page-token",
      options: { httpOnly: true, path: "/" },
    }];
    state.rpcResult = { data: null, error: { message: "database unavailable" } };
    const response = await middleware(new NextRequest("http://atum.test/invite/opaque-token?source=email"));
    expect(response.status).toBe(307);
    const location = new URL(response.headers.get("location")!);
    expect(location.pathname).toBe("/");
    expect(location.searchParams.get("membership_check")).toBe("unavailable");
    expect(location.searchParams.get("next")).toBe("/invite/opaque-token?source=email");
    expect(response.headers.get("set-cookie")).toContain("sb-auth-token=rotated-page-token");
  });

  it("preserves existing browser behavior while the membership flag is off", async () => {
    process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED = "false";
    state.rpcResult = { data: false, error: null };
    const response = await middleware(new NextRequest("http://atum.test/api/conversations"));
    expect(response.status).toBe(200);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("lets a signed-out visitor reach the claim redemption entry point", async () => {
    state.user = null;
    for (const path of ["/link/claim", "/api/identity/claims/inspect"]) {
      const response = await middleware(new NextRequest(`http://atum.test${path}`));
      expect(response.status).toBe(200);
      expect(response.headers.get("location")).toBeNull();
      if (path === "/link/claim") {
        expect(response.headers.get("cache-control")).toBe("private, no-store");
        expect(response.headers.get("referrer-policy")).toBe("no-referrer");
        expect(response.headers.get("content-security-policy")).toBe("frame-ancestors 'none'");
        expect(response.headers.get("x-frame-options")).toBe("DENY");
      }
    }
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("preserves the fixed apps destination through signed-out login and signed-in bounce", async () => {
    state.user = null;
    const signedOut = await middleware(new NextRequest("http://atum.test/link/apps"));
    expect(signedOut.status).toBe(307);
    expect(signedOut.headers.get("location")).toBe("http://atum.test/login?next=%2Flink%2Fapps");

    state.user = { id: "49000000-0000-4000-8000-000000000001" };
    const signedIn = await middleware(new NextRequest(signedOut.headers.get("location")!));
    expect(signedIn.status).toBe(307);
    expect(signedIn.headers.get("location")).toBe("http://atum.test/link/apps");
  });

  it("protects the claim document even when Supabase configuration is absent", async () => {
    vi.mocked(getSupabaseConfig).mockReturnValueOnce(null);
    const response = await middleware(new NextRequest("http://atum.test/link/claim"));
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(response.headers.get("referrer-policy")).toBe("no-referrer");
    expect(response.headers.get("content-security-policy")).toBe("frame-ancestors 'none'");
    expect(response.headers.get("x-frame-options")).toBe("DENY");
  });

  it("does not gate inspection or completion on membership, but still gates redemption", async () => {
    state.rpcResult = { data: false, error: null };
    expect(isClaimRedemptionEntryPoint("/link/claim")).toBe(true);
    expect(isClaimRedemptionEntryPoint("/api/identity/claims/inspect")).toBe(true);
    expect(isClaimRedemptionEntryPoint("/api/identity/claims/complete")).toBe(true);
    expect(isClaimRedemptionEntryPoint("/api/identity/claims/redeem")).toBe(false);
    expect(requiresActiveBrowserMembership("/link/claim")).toBe(false);
    expect(requiresActiveBrowserMembership("/api/identity/claims/inspect")).toBe(false);
    expect(requiresActiveBrowserMembership("/api/identity/claims/complete")).toBe(false);
    expect(requiresActiveBrowserMembership("/api/identity/claims/redeem")).toBe(true);
    state.user = null;
    const complete = await middleware(new NextRequest("http://atum.test/api/identity/claims/complete", {
      method: "POST",
    }));
    expect(complete.status).toBe(200);
    state.user = { id: "49000000-0000-4000-8000-000000000001" };
    const redeem = await middleware(new NextRequest("http://atum.test/api/identity/claims/redeem"));
    expect(redeem.status).toBe(403);
  });

  it("keeps root identity bootstrap reachable without consulting membership state", async () => {
    const response = await middleware(new NextRequest("http://atum.test/"));
    expect(response.status).toBe(200);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("excludes machine-only bypass prefixes and only the 4 exact MCP literal paths from config.matcher", async () => {
    const { config } = await import("./middleware");
    const { createRequire } = await import("node:module");
    const require = createRequire(import.meta.url);
    const { getMiddlewareMatchers } = require("next/dist/build/analysis/get-page-static-info") as {
      getMiddlewareMatchers: (matchers: string[], config: { nextConfig: Record<string, unknown> }) => Array<{ regexp: string; originalSource: string }>;
    };
    const { getMiddlewareRouteMatcher } = await import("next/dist/shared/lib/router/utils/middleware-route-matcher");
    expect(config.matcher).toHaveLength(1);
    const pattern = new RegExp(`^${config.matcher[0]}$`);
    const compiled = getMiddlewareRouteMatcher(getMiddlewareMatchers([...config.matcher], { nextConfig: {} }));
    const matchesNext = (pathname: string) => compiled(pathname, {} as never, {} as never);
    for (const skipped of [
      "/api/matrix/v1/me",
      "/api/matrix/v1/cloud/controller/executors/74de24da-31ef-44e9-a24e-a44dbafae88d/sweeps",
      "/api/matrix/web/v1/me",
      "/api/bot-api/atum_tok/getUpdates",
      "/api/bot-api-file/atum_tok/x",
      "/api/bot-api-capability/x",
      "/api/cron/app-lifecycle",
      "/api/desktop/v1/apps",
      "/api/desktop/v1/apps/moon/connect/status",
      "/api/managed-model/chat",
      "/api/provider-connections/openai/status",
      "/api/platform/health",
      "/api/mcp/owner-chats",
      "/api/mcp/google",
      "/api/mcp/audience",
      "/api/mcp/agent-learning",
      "/botatum_tok/getUpdates",
      "/file/botatum_tok/doc.pdf",
      "/file/media/abc",
    ]) {
      expect(pattern.test(skipped), `expected regex matcher to skip ${skipped}`).toBe(false);
      expect(matchesNext(skipped), `expected compiled Next matcher to skip ${skipped}`).toBe(false);
    }
    for (const matched of [
      "/",
      "/login",
      "/link/claim",
      "/link/apps",
      "/j/abc123",
      "/admin/dashboard",
      "/api/identity/apps",
      "/api/identity/claims/redeem",
      "/api/host/stop",
      "/api/work/connect/assertion",
      "/api/connections/openai-codex/mint",
      // Neighboring MCP paths MUST remain matched by middleware.
      "/api/mcp",
      "/api/mcp/",
      "/api/mcp/other",
      "/api/mcp/owner-chats/",
      "/api/mcp/owner-chats/extra",
      "/api/mcp/owner-chats-extra",
      "/api/mcp/owner-chats.json",
      "/api/mcp/google/",
      "/api/mcp/google/extra",
      "/api/mcp/google-extra",
      "/api/mcp/audience/",
      "/api/mcp/audience/extra",
      "/api/mcp/audience-extra",
      "/api/mcp/agent-learning/",
      "/api/mcp/agent-learning/extra",
      "/api/mcp/agent-learning-extra",
      // Non-MCP API namespaces MUST remain matched by middleware (no wildcard exclusions).
      "/api/devices",
      "/api/devices/pairing/request",
      "/api/devices/revoke",
      "/api/devices/rotate",
      "/api/devices/11111111-1111-4111-8111-111111111111/revoke",
      "/api/public/v1/sign-in",
      "/api/public/v1/other",
      "/api/public/v1/account-deletion/11111111-1111-4111-8111-111111111111",
      "/api/payments/payos/webhook",
      "/api/payments/apple/notifications",
      "/api/payments/other",
      "/api/mail-feedback/ses",
      "/api/mail-feedback/other",
    ]) {
      expect(pattern.test(matched), `expected regex matcher to run on ${matched}`).toBe(true);
      expect(matchesNext(matched), `expected compiled Next matcher to run on ${matched}`).toBe(true);
    }
  });
});
