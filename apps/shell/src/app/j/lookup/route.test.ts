// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  service: {} as object | null, limit: { allowed: true, remaining: 5, retryAfterSeconds: 30 } as unknown,
  landing: "share" as string, consume: [] as string[],
}));
vi.mock("server-only", () => ({}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => state.service }));
vi.mock("@/lib/rate-limit", () => ({
  consumeInviteLanding: async (_service: unknown, key: string) => {
    state.consume.push(key);
    if (state.limit instanceof Error) throw state.limit;
    return state.limit;
  },
}));
vi.mock("@/lib/company-invite-landing", () => ({ inviteLanding: async () => state.landing }));

import { POST } from "./route";

const token = "Q".repeat(43);
const post = (body: unknown, headers: Record<string, string> = { "x-real-ip": "203.0.113.7" }) =>
  POST(new Request("https://atum.test/j/lookup", { method: "POST", body: typeof body === "string" ? body : JSON.stringify(body), headers }));

describe("POST /j/lookup", () => {
  beforeEach(() => { state.service = {}; state.limit = { allowed: true, remaining: 5, retryAfterSeconds: 30 };
    state.landing = "share"; state.consume = []; });

  it("answers a closed word, uncached, and rate limits by hashed source with no token in the key", async () => {
    const response = await post({ token });
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ kind: "share" });
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(state.consume).toHaveLength(1);
    expect(state.consume[0]).toMatch(/^[0-9a-f]{32}$/u);
    expect(state.consume[0]).not.toContain(token);
    expect(state.consume[0]).not.toContain("203");
  });

  it("returns 429 with Retry-After, and never reaches the database read, when the source is over budget", async () => {
    state.limit = { allowed: false, remaining: 0, retryAfterSeconds: 42 };
    state.landing = "SHOULD-NOT-BE-READ";
    const response = await post({ token });
    expect(response.status).toBe(429);
    expect(response.headers.get("retry-after")).toBe("42");
    expect(await response.json()).toEqual({ kind: "unknown" });
  });

  it("fails closed (503, no lookup) when the limiter or the service is unavailable", async () => {
    state.limit = new Error("db down");
    expect((await post({ token })).status).toBe(503);
    state.limit = { allowed: true, remaining: 1, retryAfterSeconds: 1 };
    state.service = null;
    expect((await post({ token })).status).toBe(503);
  });

  it("spends no database work on a malformed body or token", async () => {
    for (const body of ["not json", "[]", { token: "short" }, { token, extra: 1 }, { token: 5 }, "x".repeat(600)]) {
      const response = await post(body);
      expect([400, 413]).toContain(response.status);
      expect(await response.json()).toEqual({ kind: "unavailable" });
    }
    expect(state.consume).toHaveLength(0);
  });

  it("passes through every closed lookup answer and shares one strict bucket without a trusted header", async () => {
    for (const kind of ["share", "email", "unavailable", "unknown"]) {
      state.landing = kind;
      expect(await (await post({ token }, {})).json()).toEqual({ kind });
    }
    expect(new Set(state.consume).size).toBe(1);
  });
});
