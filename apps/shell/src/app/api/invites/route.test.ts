// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({ limit: { allowed: true, retryAfterSeconds: 0 }, throws: false }));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/server", () => ({ createClient: async () => ({ auth: { getUser: async () => ({ data: { user: { id: "user-1" } } }) } }) }));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({}) }));
vi.mock("@/lib/rate-limit", () => ({ consumeInviteCreate: async () => {
  if (state.throws) throw new Error("down");
  return state.limit;
} }));
vi.mock("@/lib/identity", () => ({ ensureIdentity: vi.fn() }));

import { POST } from "./route";

describe("invite creation rate limit", () => {
  beforeEach(() => { state.limit = { allowed: true, retryAfterSeconds: 0 }; state.throws = false; });
  const request = () => new Request("https://atum.test/api/invites", { method: "POST", body: "{}" });

  it("fails closed when the limiter is unavailable", async () => {
    state.throws = true;
    const response = await POST(request());
    expect(response.status).toBe(503);
    expect(await response.json()).toEqual({ error: "rate_limit_unavailable" });
  });

  it("returns retry-after when limited", async () => {
    state.limit = { allowed: false, retryAfterSeconds: 864 };
    const response = await POST(request());
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBe("864");
  });
});
