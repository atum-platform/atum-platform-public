// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  result: { data: null, error: null } as { data: unknown; error: unknown },
  calls: [] as { name: string; args: Record<string, unknown> }[],
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/desktop-http", () => ({
  authorizeDesktop: async () => ({ userId: "owner", token: "owner-token", identity: {} }),
  desktopNoStoreHeaders: {
    "cache-control": "no-store, max-age=0",
    "content-type": "application/json; charset=utf-8",
  },
}));
vi.mock("@/lib/supabase/config", () => ({
  getSupabaseConfig: () => ({ url: "https://atum.test", anonKey: "anon" }),
}));
vi.mock("@supabase/supabase-js", () => ({
  createClient: () => ({ schema: () => ({ rpc: async (name: string, args: Record<string, unknown>) => {
    state.calls.push({ name, args });
    return state.result;
  } }) }),
}));

import { GET, projectManagedAccessState } from "./route";

const ready = {
  state: "ready", access_alias: "binh-minh", billing_currency: "protons", alias_version: "binh-minh-v1",
  display_name: "Bình Minh", display_version: "1.1", available_protons: 9679.807,
  held_protons: 12.55, next_quote_protons: 35.01,
};
describe("Proton managed access route", () => {
  beforeEach(() => { state.result = { data: null, error: null }; state.calls = []; });
  it.each(["ready", "insufficient_funds", "service_paused"])("projects %s without legacy allowance authority", async (accessState) => {
    state.result = { data: { ...ready, state: accessState, issued_microcredits: 0, remaining_microcredits: -7906 }, error: null };
    const response = await GET(new Request("https://atum.test/api/managed-model/access"));
    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store, max-age=0");
    expect(await response.json()).toEqual({ ...ready, state: accessState });
  });
  it.each(["denied", "model_unavailable"])("projects minimal %s without leaking financial internals", async (accessState) => {
    const authority = { state: accessState, access_alias: "binh-minh", billing_currency: "protons" };
    expect(projectManagedAccessState({ ...ready, ...authority })).toEqual(authority);
  });
  it("retains account/model authorization separately from funding", () => {
    expect(projectManagedAccessState({ ...ready, state: "denied", reason: "funding_required" }))
      .toEqual({ state: "denied", access_alias: "binh-minh", billing_currency: "protons", reason: "funding_required" });
  });
  it("fails closed on invalid currency, legacy states or malformed Proton amounts", () => {
    for (const invalid of [NaN, Infinity, -1, Number.MAX_SAFE_INTEGER + 1, "12", null]) {
      expect(projectManagedAccessState({ ...ready, available_protons: invalid })).toBeNull();
    }
    expect(projectManagedAccessState({ ...ready, billing_currency: "legacy" })).toBeNull();
    expect(projectManagedAccessState({ ...ready, state: "warning" })).toBeNull();
    expect(projectManagedAccessState({ ...ready, state: "no_grant" })).toBeNull();
  });
  it("queries the selected alias and rejects mismatched authority", async () => {
    state.result = { data: ready, error: null };
    const response = await GET(new Request("https://atum.test/api/managed-model/access?model=nguyet-thuc"));
    expect(response.status).toBe(503);
    expect(state.calls).toEqual([{ name: "owner_managed_access_state_for_alias", args: { target_access_alias: "nguyet-thuc" } }]);
  });
  it("rejects unknown aliases before authority lookup", async () => {
    expect((await GET(new Request("https://atum.test/api/managed-model/access?model=internal"))).status).toBe(404);
    expect(state.calls).toEqual([]);
  });
  it.each([["authentication_required", 401, "authentication_expired"], ["JWT expired", 401, "authentication_expired"],
    ["database unavailable", 503, "managed_model_unavailable"]])("maps %s to an explicit failure", async (message, status, error) => {
    state.result = { data: null, error: { message } };
    const response = await GET(new Request("https://atum.test/api/managed-model/access"));
    expect(response.status).toBe(status); expect(await response.json()).toEqual({ error });
  });
});
