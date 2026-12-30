// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  enabled: false,
  user: { id: "50000000-0000-4000-8000-000000000001" } as { id: string } | null,
  result: { status: "available" } as { status: string } | { error: string },
  calls: 0,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-match", () => ({
  appMatchEnabled: () => state.enabled,
  discoverExistingAppAccount: async () => { state.calls += 1; return state.result; },
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({}) }));

import { POST } from "./route";

describe("Moon match candidate route", () => {
  beforeEach(() => {
    state.enabled = false;
    state.user = { id: "50000000-0000-4000-8000-000000000001" };
    state.result = { status: "available" };
    state.calls = 0;
  });

  it("is inert before its independent flag is enabled", async () => {
    const response = await POST();
    expect(response.status).toBe(404);
    expect(state.calls).toBe(0);
  });

  it("requires an authenticated Atum user", async () => {
    state.enabled = true;
    state.user = null;
    expect((await POST()).status).toBe(401);
    expect(state.calls).toBe(0);
  });

  it("returns only the public matched-card state", async () => {
    state.enabled = true;
    const response = await POST();
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(await response.json()).toEqual({ status: "available" });
  });

  it("keeps provider failure distinct from a successful no-match", async () => {
    state.enabled = true;
    state.result = { error: "match_provider_unavailable" };
    const response = await POST();
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "match_unavailable" });
  });

  it("keeps an inactive membership opaque", async () => {
    state.enabled = true;
    state.result = { error: "membership_inactive" };
    const response = await POST();
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "match_unavailable" });
  });
});
