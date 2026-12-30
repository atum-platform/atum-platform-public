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

import { GET, projectManagedUsageHistory, projectManagedUsageTurn } from "./route";

const settledTurn = {
  reservation_id: "76000000-0000-4000-8000-000000000010",
  access_alias: "binh-minh",
  display_name: "Atum",
  status: "settled",
  actual_microcredits: 1_176,
  quoted_microcredits: 6_774,
  provider_calls: 7,
  prompt_tokens: 7_000,
  cache_hit_tokens: 0,
  completion_tokens: 700,
  started_at: "2026-09-02T12:58:00+00:00",
  settled_at: "2026-09-02T13:00:00+00:00",
};

describe("managed model usage route", () => {
  beforeEach(() => {
    state.result = { data: null, error: null };
    state.calls = [];
  });

  it("projects the caller's recent turns without caching", async () => {
    state.result = { data: [{ ...settledTurn, provider_request_ids: ["private"] }], error: null };

    const response = await GET(new Request("https://atum.test/api/managed-model/usage"));

    expect(response.status).toBe(200);
    expect(response.headers.get("cache-control")).toBe("no-store, max-age=0");
    expect(await response.json()).toEqual({ turns: [settledTurn] });
    expect(state.calls).toEqual([{ name: "owner_managed_usage_history", args: { target_limit: 20 } }]);
  });

  it("clamps the requested limit", async () => {
    state.result = { data: [], error: null };
    await GET(new Request("https://atum.test/api/managed-model/usage?limit=500"));
    await GET(new Request("https://atum.test/api/managed-model/usage?limit=0"));
    await GET(new Request("https://atum.test/api/managed-model/usage?limit=abc"));
    expect(state.calls.map((call) => call.args.target_limit)).toEqual([50, 1, 20]);
  });

  it("keeps an in-flight turn with a null cost", () => {
    expect(projectManagedUsageTurn({ ...settledTurn, status: "dispatched", actual_microcredits: null, settled_at: null }))
      .toEqual({ ...settledTurn, status: "dispatched", actual_microcredits: null, settled_at: null });
  });

  it.each([
    [undefined, "Atum"],
    ["openai/gpt-6.1-sol", "GPT-6.1 Sol"],
    ["openai/gpt-6.1-terra", "GPT-6.1 Terra"],
    ["openai/gpt-6.1-terra-20261026", "GPT-6.1 Terra"],
    ["google/gemini-2.5-flash", "Gemini 2.5 Flash"],
    ["unverified/raw-id", "Atum"],
  ])("labels receipts from recorded serving identity %s", (provider_model, display_name) => {
    const receipt = { ...settledTurn, access_alias: "nhat-thuc" };
    expect(projectManagedUsageTurn({ ...receipt, display_name: "Nhật Thực 1.2", provider_model }))
      .toEqual({ ...receipt, display_name });
  });

  it("fails closed on malformed turns", () => {
    expect(projectManagedUsageTurn({ ...settledTurn, access_alias: "deepseek-v4-flash" })).toBeNull();
    expect(projectManagedUsageTurn({ ...settledTurn, status: "billing_internal" })).toBeNull();
    expect(projectManagedUsageTurn({ ...settledTurn, provider_calls: -1 })).toBeNull();
    expect(projectManagedUsageTurn({ ...settledTurn, actual_microcredits: "1176" })).toBeNull();
    expect(projectManagedUsageHistory([settledTurn, { broken: true }])).toBeNull();
    expect(projectManagedUsageHistory("not-a-list")).toBeNull();
  });

  it("returns an unavailable state instead of a malformed list", async () => {
    state.result = { data: [{ ...settledTurn, quoted_microcredits: "6774" }], error: null };
    const response = await GET(new Request("https://atum.test/api/managed-model/usage"));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "managed_model_unavailable" });
  });

  it.each([
    ["authentication_required", 401, "authentication_expired"],
    ["JWT expired", 401, "authentication_expired"],
    ["database unavailable", 503, "managed_model_unavailable"],
  ])("maps %s to a stable client state", async (message, status, code) => {
    state.result = { data: null, error: { message } };
    const response = await GET(new Request("https://atum.test/api/managed-model/usage"));
    expect(response.status).toBe(status);
    expect(await response.json()).toEqual({ error: code });
  });
});
