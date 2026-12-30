// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  browserSession: vi.fn(),
  service: vi.fn(),
  mas: vi.fn(),
}));

vi.mock("server-only", () => ({}));
vi.mock("@supabase/ssr", () => ({ createServerClient: state.browserSession }));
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
vi.mock("@/lib/connection-device-flow", async (original) => ({
  ...(await original<typeof import("@/lib/connection-device-flow")>()),
  connectionServices: () => ({
    authenticateSupervisor: vi.fn(),
    resolvePrimaryAgentLearning: vi.fn(),
    agentLearning: vi.fn(),
  }),
}));

import { createRequire } from "node:module";
import * as ownerChatsRoute from "./app/api/mcp/owner-chats/route";
import * as googleRoute from "./app/api/mcp/google/route";
import * as audienceRoute from "./app/api/mcp/audience/route";
import * as agentLearningRoute from "./app/api/mcp/agent-learning/route";
import { bypassesBrowserSession, config } from "./middleware";
import { getMiddlewareRouteMatcher } from "next/dist/shared/lib/router/utils/middleware-route-matcher";

const require = createRequire(import.meta.url);
const { getMiddlewareMatchers } = require("next/dist/build/analysis/get-page-static-info") as {
  getMiddlewareMatchers: (matchers: string[], config: { nextConfig: Record<string, unknown> }) => Array<{ regexp: string; originalSource: string }>;
};

const METHODS = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"] as const;
type Handler = (request: Request) => Promise<Response>;
type RouteMod = Partial<Record<(typeof METHODS)[number], Handler>>;

const MCP_ROUTES: ReadonlyArray<{
  pathname: string;
  mod: RouteMod;
  exportsAllMethods: boolean;
}> = [
  { pathname: "/api/mcp/owner-chats", mod: ownerChatsRoute, exportsAllMethods: false },
  { pathname: "/api/mcp/google", mod: googleRoute, exportsAllMethods: false },
  { pathname: "/api/mcp/audience", mod: audienceRoute, exportsAllMethods: false },
  { pathname: "/api/mcp/agent-learning", mod: agentLearningRoute, exportsAllMethods: true },
];

beforeEach(() => {
  for (const [name, value] of Object.entries({
    ATUM_MATRIX_DOMAIN_ENABLED: "true",
    ATUM_MATRIX_ISSUER: "https://mas.example/",
    ATUM_MATRIX_NATIVE_CLIENT_ID: "native",
    ATUM_MATRIX_INTROSPECTION_CLIENT_ID: "reader",
    ATUM_MATRIX_INTROSPECTION_CLIENT_SECRET: "test-reader",
    ATUM_MATRIX_OPERATOR_CLIENT_ID: "operator",
    ATUM_MATRIX_OPERATOR_CLIENT_SECRET: "test-operator",
    ATUM_MATRIX_ADMIN_BASE_URL: "https://admin.example/",
    ATUM_OWNER_CHATS_MCP_ENABLED: "true",
    ATUM_GOOGLE_MCP_ENABLED: "true",
    ATUM_AUDIENCE_SCOPES_ENABLED: "true",
    ATUM_AGENT_LEARNING_MCP_ENABLED: "true",
  })) {
    vi.stubEnv(name, value);
  }
});

afterEach(() => {
  expect(state.browserSession).not.toHaveBeenCalled();
  vi.unstubAllEnvs();
  vi.resetAllMocks();
});

describe("exact 4 MCP routes enforce auth, cookie, origin, and method invariants without middleware", () => {
  const compiledMatcher = getMiddlewareRouteMatcher(
    getMiddlewareMatchers([...config.matcher], { nextConfig: {} as never }),
  );

  it.each(MCP_ROUTES)("$pathname is excluded from Edge middleware and preserves all direct route guards", async ({
    pathname,
    mod,
    exportsAllMethods,
  }) => {
    expect(bypassesBrowserSession(pathname)).toBe(true);
    expect(compiledMatcher(pathname, {} as never, {} as never)).toBe(false);
    expect(compiledMatcher(`${pathname}/extra`, {} as never, {} as never)).toBe(true);

    // Unauthenticated POST without bearer refuses 401 with WWW-Authenticate: Bearer and no-store.
    const unauth = await mod.POST!(new Request(`https://api.atum.test${pathname}`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: "{}",
    }));
    expect(unauth.status).toBe(401);
    expect(unauth.headers.get("cache-control")).toBe("no-store");
    expect(unauth.headers.get("www-authenticate")).toBe("Bearer");
    expect(unauth.headers.get("set-cookie")).toBeNull();
    expect(unauth.headers.get("location")).toBeNull();

    // Forged browser cookie and origin headers are refused 403 before bearer checks.
    for (const forbidden of [
      { cookie: "sb-access-token=forged" },
      { origin: "https://evil.example" },
    ]) {
      const refused = await mod.POST!(new Request(`https://api.atum.test${pathname}`, {
        method: "POST",
        headers: { "content-type": "application/json", authorization: "Bearer test-token", ...forbidden },
        body: "{}",
      }));
      expect(refused.status).toBe(403);
      expect(refused.headers.get("cache-control")).toBe("no-store");
      expect(refused.headers.get("set-cookie")).toBeNull();
      expect(refused.headers.get("location")).toBeNull();
    }

    // Query parameters are rejected 400 before bearer checks.
    const withQuery = await mod.POST!(new Request(`https://api.atum.test${pathname}?owner=forged`, {
      method: "POST",
      headers: { "content-type": "application/json", authorization: "Bearer test-token" },
      body: "{}",
    }));
    expect(withQuery.status).toBe(400);
    expect(withQuery.headers.get("cache-control")).toBe("no-store");

    // Non-POST methods are either not exported (Next 405) or answered 405 with Allow: POST.
    for (const method of METHODS) {
      if (method === "POST") continue;
      if (!exportsAllMethods) {
        expect(mod[method]).toBeUndefined();
      } else {
        const res = await mod[method]!(new Request(`https://api.atum.test${pathname}`, { method }));
        expect(res.status).toBe(405);
        expect(res.headers.get("allow")).toBe("POST");
        expect(res.headers.get("cache-control")).toBe("no-store");
        expect(res.headers.get("set-cookie")).toBeNull();
        expect(res.headers.get("location")).toBeNull();
      }
    }

    expect(state.mas).not.toHaveBeenCalled();
    expect(state.service).not.toHaveBeenCalled();
  });
});
