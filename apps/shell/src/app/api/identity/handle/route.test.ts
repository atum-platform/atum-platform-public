// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  user: { id: "69000000-0000-4000-8000-000000000001" } as { id: string } | null,
  limit: { allowed: true, retryAfterSeconds: 0 },
  limitThrows: false,
  rpcResult: { data: "new-handle" as string | null, error: null as { message: string } | null },
  rpc: [] as Array<{ name: string; args: Record<string, unknown> }>,
}));

vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({ createClient: async () => ({
  auth: { getUser: async () => ({ data: { user: state.user } }) },
  schema: () => ({ rpc: async (name: string, args: Record<string, unknown>) => {
    state.rpc.push({ name, args }); return state.rpcResult;
  } }),
}) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({}) }));
vi.mock("@/lib/rate-limit", () => ({ consumeHandleRename: async () => {
  if (state.limitThrows) throw new Error("down"); return state.limit;
} }));

import { POST } from "./route";
const request = (body: unknown) => new Request("https://atum.test/api/identity/handle", {
  method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
});

describe("handle rename", () => {
  beforeEach(() => {
    state.user = { id: "69000000-0000-4000-8000-000000000001" };
    state.limit = { allowed: true, retryAfterSeconds: 0 }; state.limitThrows = false;
    state.rpcResult = { data: "new-handle", error: null }; state.rpc = [];
  });
  it("requires authentication before rate limiting", async () => {
    state.user = null; expect((await POST(request({ handle: "new-handle" }))).status).toBe(401);
    expect(state.rpc).toHaveLength(0);
  });
  it("fails closed when rate limiting is unavailable", async () => {
    state.limitThrows = true; const response = await POST(request({ handle: "new-handle" }));
    expect(response.status).toBe(503); expect(await response.json()).toEqual({ error: "rate_limit_unavailable" });
  });
  it("returns retry-after when limited", async () => {
    state.limit = { allowed: false, retryAfterSeconds: 3600 };
    const response = await POST(request({ handle: "new-handle" }));
    expect(response.status).toBe(429); expect(response.headers.get("retry-after")).toBe("3600");
  });
  it("invokes the authenticated rename RPC", async () => {
    const response = await POST(request({ handle: "new-handle" }));
    expect(response.status).toBe(200); expect(await response.json()).toEqual({ handle: "new-handle" });
    expect(state.rpc).toEqual([{ name: "rename_handle", args: { new_handle: "new-handle" } }]);
  });
  it.each([["taken", 409], ["cooldown", 409], ["invalid", 422], ["reserved", 422]] as const)
  ("maps %s failures", async (reason, status) => {
    state.rpcResult = { data: null, error: { message: reason } };
    const response = await POST(request({ handle: "new-handle" }));
    expect(response.status).toBe(status); expect(await response.json()).toEqual({ error: reason });
  });
  it("rejects a non-string payload", async () => {
    const response = await POST(request({ handle: 3 }));
    expect(response.status).toBe(422); expect(await response.json()).toEqual({ error: "invalid" });
  });
});
