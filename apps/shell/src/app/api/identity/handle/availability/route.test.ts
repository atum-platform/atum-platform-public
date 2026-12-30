// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

type Table = "reserved_handles" | "handles";
const state = vi.hoisted(() => ({
  user: { id: "69000000-0000-4000-8000-000000000001" } as { id: string } | null,
  limit: { allowed: true, retryAfterSeconds: 0 }, limitThrows: false,
  reserved: null as { handle: string } | null,
  owner: { handle_customized: false, last_handle_change_at: null as string | null },
  existing: null as { user_id: string } | null,
  tableError: null as { message: string } | null,
}));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({ createClient: async () => ({ auth: {
  getUser: async () => ({ data: { user: state.user } }),
} }) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({ schema: () => ({
  from: (table: Table) => ({ select: () => ({ eq: (_column: string, value: string) => ({
    maybeSingle: async () => ({ data: table === "reserved_handles" ? state.reserved : state.existing, error: state.tableError }),
    single: async () => ({ data: value === state.user?.id ? state.owner : null, error: state.tableError }),
  }) }) }),
}) }) }));
vi.mock("@/lib/rate-limit", () => ({ consumeHandleAvailability: async () => {
  if (state.limitThrows) throw new Error("down"); return state.limit;
} }));
import { GET } from "./route";
const request = (handle: string) => new Request(`https://atum.test/api/identity/handle/availability?handle=${encodeURIComponent(handle)}`);

describe("handle availability", () => {
  beforeEach(() => {
    state.user = { id: "69000000-0000-4000-8000-000000000001" };
    state.limit = { allowed: true, retryAfterSeconds: 0 }; state.limitThrows = false;
    state.reserved = null; state.owner = { handle_customized: false, last_handle_change_at: null };
    state.existing = null; state.tableError = null;
  });
  it("requires authentication", async () => { state.user = null; expect((await GET(request("free-name"))).status).toBe(401); });
  it("rejects invalid format", async () => {
    const response = await GET(request("Bad_Name")); expect(await response.json()).toEqual({ available: false, reason: "invalid" });
  });
  it("reports a reserved handle", async () => {
    state.reserved = { handle: "admin" }; expect(await (await GET(request("admin"))).json()).toEqual({ available: false, reason: "reserved" });
  });
  it("reports cooldown for a customized identity", async () => {
    state.owner = { handle_customized: true, last_handle_change_at: new Date().toISOString() };
    expect(await (await GET(request("free-name"))).json()).toEqual({ available: false, reason: "cooldown" });
  });
  it("reports taken and available names", async () => {
    state.existing = { user_id: "other" };
    expect(await (await GET(request("taken-name"))).json()).toEqual({ available: false, reason: "taken" });
    state.existing = null; expect(await (await GET(request("free-name"))).json()).toEqual({ available: true });
  });
  it("fails closed on storage errors", async () => {
    state.tableError = { message: "down" }; const response = await GET(request("free-name"));
    expect(response.status).toBe(500); expect(await response.json()).toEqual({ error: "availability_failed" });
  });
});
