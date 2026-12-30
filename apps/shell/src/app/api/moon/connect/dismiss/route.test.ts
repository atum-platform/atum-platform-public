// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  enabled: true,
  user: { id: "50000000-0000-4000-8000-000000000001" } as { id: string } | null,
  result: { status: "dismissed" } as { status: string } | { error: string },
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/app-match", () => ({
  appMatchEnabled: () => state.enabled,
  dismissAppMatchCandidate: async () => state.result,
}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({}) }));

import { POST } from "./route";

describe("Moon match dismissal route", () => {
  beforeEach(() => {
    state.enabled = true;
    state.user = { id: "50000000-0000-4000-8000-000000000001" };
    state.result = { status: "dismissed" };
  });

  it("persists the authenticated user's dismissal", async () => {
    const response = await POST();
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ status: "dismissed" });
  });

  it("fails closed for an inactive membership", async () => {
    state.result = { error: "membership_inactive" };
    const response = await POST();
    expect(response.status).toBe(403);
  });
});
