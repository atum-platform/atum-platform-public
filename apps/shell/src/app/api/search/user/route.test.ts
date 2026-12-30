// @vitest-environment node
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const OWNER_ID = "42000000-0000-4000-8000-000000000001";
const MATCH_ID = "42000000-0000-4000-8000-000000000002";

const state = vi.hoisted(() => ({
  user: null as { id: string } | null,
  limit: null as { allowed: boolean; retryAfterSeconds: number } | null,
  limitThrows: false,
  rpc: [] as Array<{ name: string; args: Record<string, unknown> }>,
  rpcResult: { data: [] as unknown[], error: null as unknown },
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.user } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: async (name: string, args: Record<string, unknown>) => {
        state.rpc.push({ name, args });
        return state.rpcResult;
      },
    }),
  }),
}));
vi.mock("@/lib/rate-limit", () => ({
  consumeUserSearch: async () => {
    if (state.limitThrows) throw new Error("rate limit backend down");
    return state.limit;
  },
}));

import { POST } from "./route";

function request(body: unknown) {
  return new Request("https://atum.test/api/search/user", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

describe("exact user discovery", () => {
  beforeEach(() => {
    state.user = { id: OWNER_ID };
    state.limit = { allowed: true, retryAfterSeconds: 0 };
    state.limitThrows = false;
    state.rpc = [];
    state.rpcResult = { data: [], error: null };
  });
  afterEach(() => {
    state.rpc = [];
  });

  it("rejects an unauthenticated search before spending the rate limit", async () => {
    state.user = null;
    const response = await POST(request({ query: "minh" }));
    expect(response.status).toBe(401);
    expect(state.rpc).toHaveLength(0);
  });

  it("returns 503 rather than searching when the limiter is unavailable", async () => {
    state.limitThrows = true;
    const response = await POST(request({ query: "minh" }));
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "rate_limit_unavailable" });
    expect(state.rpc).toHaveLength(0);
  });

  it("surfaces retry-after when the caller is rate limited", async () => {
    state.limit = { allowed: false, retryAfterSeconds: 900 };
    const response = await POST(request({ query: "minh" }));
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBe("900");
    expect(state.rpc).toHaveLength(0);
  });

  it.each([
    ["a non-string query", { query: 42 }],
    ["an empty query", { query: "   " }],
    ["an over-long query", { query: "a".repeat(81) }],
    ["a missing query", {}],
  ])("rejects %s without querying", async (_label, body) => {
    const response = await POST(request(body));
    expect(response.status).toBe(400);
    expect(await response.json()).toEqual({ error: "invalid_query" });
    expect(state.rpc).toHaveLength(0);
  });

  it("routes a handle query to lookup_handle, normalized and @-stripped", async () => {
    await POST(request({ query: "  @MinhNguyen " }));
    expect(state.rpc).toEqual([{ name: "lookup_handle", args: { query: "minhnguyen" } }]);
  });

  it("routes a Vietnamese phone query to lookup_phone in E.164", async () => {
    await POST(request({ query: "0912 345 678" }));
    expect(state.rpc).toEqual([{ name: "lookup_phone", args: { query: "+84912345678" } }]);
  });

  it("returns a null user for no exact match instead of an error", async () => {
    const response = await POST(request({ query: "nobody" }));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ user: null });
  });

  it("returns only the three disclosable columns of an exact match", async () => {
    state.rpcResult = {
      data: [{
        user_id: MATCH_ID,
        display_name: "Minh",
        handle: "minhnguyen",
        // Columns a future lookup change could widen into. They must not escape.
        phone: "+84912345678",
        phone_discoverable: true,
      }],
      error: null,
    };
    const response = await POST(request({ query: "minhnguyen" }));
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      user: { user_id: MATCH_ID, display_name: "Minh", handle: "minhnguyen" },
    });
  });

  it("returns the live renamed handle shape from lookup_handle", async () => {
    state.rpcResult = { data: [{ user_id: MATCH_ID, display_name: "Minh", handle: "minh-renamed" }], error: null };
    const response = await POST(request({ query: "minh-renamed" }));
    expect(state.rpc).toEqual([{ name: "lookup_handle", args: { query: "minh-renamed" } }]);
    expect(await response.json()).toEqual({
      user: { user_id: MATCH_ID, display_name: "Minh", handle: "minh-renamed" },
    });
  });

  it("fails closed when the lookup errors", async () => {
    state.rpcResult = { data: null as unknown as unknown[], error: { message: "boom" } };
    const response = await POST(request({ query: "minhnguyen" }));
    expect(response.status).toBe(500);
    expect(await response.json()).toEqual({ error: "search_failed" });
  });
});
