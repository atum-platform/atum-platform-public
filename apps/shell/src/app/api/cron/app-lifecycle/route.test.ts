// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  authorized: true,
  expiry: {
    expired_total: 1,
    ticket_unopened_desktop: 0,
    ticket_unopened_browser: 0,
    browser_incomplete_desktop: 1,
    browser_incomplete_browser: 0,
    oldest_age_seconds: 1801,
  },
  expiryError: false,
  deliveryError: false,
  deliveryCalls: [] as Array<{ credentialCache?: { size: number; set: (k: string, v: string | null) => void }; oidcToken?: string }>,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/cron-auth", () => ({ isAuthorizedCronRequest: () => state.authorized }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({}) }));
vi.mock("@/lib/lifecycle-delivery", () => ({
  deliverNextAppLifecycleEvent: async (_service: unknown, deps?: { credentialCache?: { size: number; set: (k: string, v: string | null) => void }; oidcToken?: string }) => {
    if (deps) {
      deps.credentialCache?.set("/atum/prod/app-lifecycle/11111111-2222-4333-8444-555555555555", "ephemeral");
      state.deliveryCalls.push(deps);
      if (state.deliveryError) throw new Error("synthetic failure");
    }
    return { state: "idle" };
  },
}));
vi.mock("@/lib/app-link-attempt-state", () => ({
  expireAppLinkInitiations: async () => {
    if (state.expiryError) throw new Error("unavailable");
    return state.expiry;
  },
}));

import { POST } from "./route";

describe("app lifecycle cron", () => {
  beforeEach(() => {
    state.authorized = true;
    state.expiryError = false;
    state.deliveryError = false;
    state.deliveryCalls.length = 0;
  });

  it("returns typed identifier-free initiation expiry evidence", async () => {
    const response = await POST(new Request("https://atum.test/api/cron/app-lifecycle"));
    expect(response.status).toBe(200);
    expect((await response.json()).initiation_expiry).toEqual(state.expiry);
  });

  it("keeps lifecycle delivery available when expiry observation is unavailable", async () => {
    state.expiryError = true;
    const response = await POST(new Request("https://atum.test/api/cron/app-lifecycle"));
    expect(response.status).toBe(200);
    expect((await response.json())).toEqual({
      initiation_expiry: { error: "initiation_expiry_unavailable" },
      results: [{ state: "idle" }],
    });
  });

  it("does no maintenance for an unauthorized request", async () => {
    state.authorized = false;
    expect((await POST(new Request("https://atum.test/api/cron/app-lifecycle"))).status).toBe(401);
  });

  it("scopes credential cache to a single cron invocation, forwards OIDC header, and clears cache on exit", async () => {
    const response = await POST(new Request("https://atum.test/api/cron/app-lifecycle", {
      headers: { "x-vercel-oidc-token": "vercel-oidc-jwt" },
    }));
    expect(response.status).toBe(200);
    expect(state.deliveryCalls).toHaveLength(1);
    expect(state.deliveryCalls[0]?.oidcToken).toBe("vercel-oidc-jwt");
    // Cache was populated during delivery and cleared in finally before POST returned.
    expect(state.deliveryCalls[0]?.credentialCache?.size).toBe(0);
    state.deliveryError = true;
    expect((await POST(new Request("https://atum.test/api/cron/app-lifecycle"))).status).toBe(503);
    expect(state.deliveryCalls[1]?.credentialCache).not.toBe(state.deliveryCalls[0]?.credentialCache);
    expect(state.deliveryCalls[1]?.credentialCache?.size).toBe(0);
  });

});
