import { NextRequest } from "next/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  user: { id: "49000000-0000-4000-8000-000000000001" } as { id: string } | null,
  /** Keyed by RPC name so the membership and beta gates answer independently. */
  rpcResults: {} as Record<string, { data: unknown; error: unknown }>,
  rpcCalls: [] as string[],
}));

vi.mock("@supabase/ssr", () => ({
  createServerClient: vi.fn(() => ({
    auth: { getUser: vi.fn(async () => ({ data: { user: state.user } })) },
    schema: vi.fn(() => ({
      rpc: vi.fn(async (name: string) => {
        state.rpcCalls.push(name);
        return state.rpcResults[name] ?? { data: true, error: null };
      }),
    })),
  })),
}));

vi.mock("@/lib/supabase/config", () => ({
  getSupabaseConfig: vi.fn(() => ({ url: "http://127.0.0.1:55321", anonKey: "local-anon" })),
}));

import { middleware, requiresBetaAccess } from "./middleware";

const originalMembership = process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED;
const originalBeta = process.env.ATUM_CLOSED_BETA_ENABLED;

function get(pathname: string) {
  return middleware(new NextRequest(`https://atum.test${pathname}`));
}

function denyBeta() {
  state.rpcResults.has_beta_access = { data: false, error: null };
}

beforeEach(() => {
  state.user = { id: "49000000-0000-4000-8000-000000000001" };
  state.rpcResults = {};
  state.rpcCalls = [];
  process.env.ATUM_CLOSED_BETA_ENABLED = "true";
  delete process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED;
});

afterEach(() => {
  if (originalMembership === undefined) delete process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED;
  else process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED = originalMembership;
  if (originalBeta === undefined) delete process.env.ATUM_CLOSED_BETA_ENABLED;
  else process.env.ATUM_CLOSED_BETA_ENABLED = originalBeta;
});

describe("closed-beta gate scope", () => {
  it.each([
    "/api/messages",
    "/api/contacts",
    "/api/search/user",
    "/api/conversations",
    "/settings",
  ])("gates ordinary route %s", (pathname) => {
    expect(requiresBetaAccess(pathname)).toBe(true);
  });

  it.each([
    ["the invite landing page", "/invite/abcdefghijklmnopqrstuvwxyz012345"],
    ["the redeem route", "/api/invites/redeem"],
    ["identity bootstrap", "/api/identity/ensure"],
    ["the login page", "/login"],
    ["the auth callback", "/auth/callback"],
  ])("never gates %s, or an invitation could not be accepted", (_label, pathname) => {
    expect(requiresBetaAccess(pathname)).toBe(false);
  });

  it("does not gate the root, which is where denied page loads are sent from", () => {
    expect(requiresBetaAccess("/")).toBe(false);
  });

  it("leaves desktop-authenticated app routes to their own bearer checks", () => {
    expect(requiresBetaAccess("/api/desktop/v1/apps")).toBe(false);
    expect(requiresBetaAccess("/api/desktop/v1/apps/moon/connect/status")).toBe(false);
  });
});

describe("closed-beta gate behaviour", () => {
  it("asks the database nothing while the gate is disabled", async () => {
    delete process.env.ATUM_CLOSED_BETA_ENABLED;
    const response = await get("/api/messages");
    expect(response.status).toBe(200);
    expect(state.rpcCalls).not.toContain("has_beta_access");
  });

  it("admits a granted account", async () => {
    state.rpcResults.has_beta_access = { data: true, error: null };
    const response = await get("/api/messages");
    expect(response.status).toBe(200);
    expect(state.rpcCalls).toContain("has_beta_access");
  });

  it("refuses a denied account on an API route", async () => {
    denyBeta();
    const response = await get("/api/messages");
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "beta_access_required" });
    expect(response.headers.get("cache-control")).toBe("no-store");
  });

  it("fails closed but distinguishably when the gate is unreachable", async () => {
    state.rpcResults.has_beta_access = { data: null, error: { message: "boom" } };
    const response = await get("/api/messages");
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "beta_access_check_failed" });
  });

  it("sends a denied page load to the login screen with a reason", async () => {
    denyBeta();
    const response = await get("/settings");
    expect(response.status).toBe(307);
    const location = new URL(response.headers.get("location")!);
    expect(location.pathname).toBe("/login");
    expect(location.searchParams.get("beta")).toBe("required");
  });

  it("does not bounce a signed-in visitor off the beta notice, which would loop", async () => {
    denyBeta();
    const response = await get("/login?beta=required");
    expect(response.status).toBe(200);
    expect(response.headers.get("location")).toBeNull();
  });

  it("still bounces a signed-in visitor off an ordinary /login visit", async () => {
    const response = await get("/login");
    expect(response.status).toBe(307);
    expect(new URL(response.headers.get("location")!).pathname).toBe("/");
  });

  it("preserves only the allowlisted claim continuation for a signed-in login bounce", async () => {
    const claim = await get("/login?next=%2Flink%2Fclaim");
    expect(claim.status).toBe(307);
    expect(new URL(claim.headers.get("location")!).pathname).toBe("/link/claim");

    const external = await get("/login?next=https%3A%2F%2Fevil.test");
    expect(external.status).toBe(307);
    expect(new URL(external.headers.get("location")!).pathname).toBe("/");
  });

  it("lets a denied account reach the invite page and redeem", async () => {
    denyBeta();
    const page = await get("/invite/abcdefghijklmnopqrstuvwxyz012345");
    expect(page.status).toBe(200);
    const redeem = await get("/api/invites/redeem");
    expect(redeem.status).toBe(200);
  });

  it("gates independently of the account-membership flag", async () => {
    denyBeta();
    delete process.env.ATUM_ACCOUNT_MEMBERSHIP_ENABLED;
    const response = await get("/api/messages");
    expect(response.status).toBe(403);
  });

  it("does not gate a signed-out visitor, who is sent to login first", async () => {
    state.user = null;
    denyBeta();
    const response = await get("/api/messages");
    expect(response.status).toBe(307);
    expect(state.rpcCalls).not.toContain("has_beta_access");
  });
});
