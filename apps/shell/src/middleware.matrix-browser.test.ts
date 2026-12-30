// @vitest-environment node
import { afterEach, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";
const state = vi.hoisted(() => ({ create: vi.fn() }));
vi.mock("@supabase/ssr", () => ({ createServerClient: state.create }));
vi.mock("@/lib/supabase/config", () => ({ getSupabaseConfig: () => ({ url: "https://supabase.example", anonKey: "test-only" }) }));
import { bypassesBrowserSession, middleware } from "./middleware";
afterEach(() => vi.clearAllMocks());
it("the exact browser API paths and preflights bypass legacy cookies and login redirects", async () => {
  for (const path of ["me", "assistant", "agents", "wallet", "wallet/history", "cloud/status", "cloud/disclosure",
    "cloud/trial", "cloud/funding", "cloud/stop", "cloud/enrollments",
    "cloud/enrollments/15900000-0000-4000-8000-000000000001/handoff", "cloud/enrollments/15900000-0000-4000-8000-000000000001/verification", "drive/account"]) {
    const url = `https://api.atum.test/api/matrix/web/v1/${path}`;
    expect(bypassesBrowserSession(new URL(url).pathname)).toBe(true);
    for (const method of ["GET", "POST", "OPTIONS"]) {
      const result = await middleware(new NextRequest(url, { method, headers: { origin: "https://web.atum.test", cookie: "legacy=forged" } }));
      expect(result.headers.get("location")).toBeNull(); expect(result.headers.get("set-cookie")).toBeNull();
    }
  }
  for (const path of [
    "/api/matrix/v1/cloud/enrollments/15900000-0000-4000-8000-000000000001/verification",
    "/api/matrix/v1/cloud/controller/executors/15900000-0000-4000-8000-000000000001/reader-verification"
  ]) {
    expect(bypassesBrowserSession(path)).toBe(true);
    for (const method of ["GET", "POST", "OPTIONS"]) {
      const result = await middleware(new NextRequest(`https://api.atum.test${path}`, { method }));
      expect(result.headers.get("location")).toBeNull(); expect(result.headers.get("set-cookie")).toBeNull();
    }
  }
  expect(state.create).not.toHaveBeenCalled();
});
it("does not broaden /api/matrix/ bypass to non-Matrix lookalikes or traversal paths", () => {
  for (const path of ["/api/matrix", "/api/matrixfoo", "/api/matrix-web/v1/me", "/api/matrix/../dashboard", "/api/matrix/web/v1/../../dashboard"])
    expect(bypassesBrowserSession(path), path).toBe(false);
});

it("controller jobs reach credential authentication without a browser session", async () => {
  const base = "/api/matrix/v1/cloud/controller/executors/15900000-0000-4000-8000-000000000001/jobs";
  for (const [suffix, method] of [["", "GET"], ["/resolve", "POST"], ["/reconcile", "POST"], ["/fire", "POST"]] as const) {
    const pathname = base + suffix;
    expect(bypassesBrowserSession(pathname)).toBe(true);
    const response = await middleware(new NextRequest(`https://api.atum.test${pathname}`, {
      method, headers: { authorization: "Bearer synthetic-controller-credential" },
    }));
    expect(response.headers.get("location")).toBeNull();
    expect(response.headers.get("set-cookie")).toBeNull();
  }
  expect(state.create).not.toHaveBeenCalled();
});
