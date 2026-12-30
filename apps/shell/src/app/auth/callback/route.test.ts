// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const auth = vi.hoisted(() => ({ exchangeError: null as Error | null }));

vi.mock("@/lib/identity", () => ({ ensureIdentity: vi.fn() }));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({
    auth: {
      exchangeCodeForSession: async () => ({ error: auth.exchangeError }),
      getUser: async () => ({ data: { user: { id: "50000000-0000-4000-8000-000000000001" } } }),
    },
  }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({}) }));

import { GET } from "./route";

describe("auth callback continuation", () => {
  beforeEach(() => { auth.exchangeError = null; });

  it("returns a successful OAuth sign-in to the sealed claim flow", async () => {
    const response = await GET(new NextRequest(
      "https://atum.example/auth/callback?code=oauth-code&next=%2Flink%2Fclaim",
    ));
    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe("https://atum.example/link/claim");
  });

  it("does not honor an external or widened destination", async () => {
    const response = await GET(new NextRequest(
      "https://atum.example/auth/callback?code=oauth-code&next=https%3A%2F%2Fevil.test",
    ));
    expect(response.headers.get("location")).toBe("https://atum.example/");
  });

  it("preserves only the allowlisted continuation when OAuth fails", async () => {
    auth.exchangeError = new Error("oauth failed");
    const response = await GET(new NextRequest(
      "https://atum.example/auth/callback?code=oauth-code&next=%2Flink%2Fclaim",
    ));
    expect(response.headers.get("location"))
      .toBe("https://atum.example/login?error=auth_callback&next=%2Flink%2Fclaim");
  });
});
