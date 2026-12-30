// @vitest-environment node
import { beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  finish: vi.fn(),
  transaction: "sealed-transaction",
}));

vi.mock("next/headers", () => ({
  cookies: async () => ({ get: () => ({ value: state.transaction }) }),
}));
vi.mock("@/lib/admin-mas-auth", () => ({
  ADMIN_OIDC_COOKIE: "atum_admin_oidc",
  ADMIN_SESSION_COOKIE: "atum_admin_session",
  adminSessionCookieOptions: { httpOnly: true, secure: true, sameSite: "strict", path: "/admin", maxAge: 900 },
  finishAdminMasSignIn: state.finish,
}));

import { GET } from "./route";

describe("admin MAS callback route", () => {
  beforeEach(() => state.finish.mockReset());

  it("sets only the admin-scoped secure session and redirects after admission", async () => {
    state.finish.mockResolvedValue({ actor: { principal: "11111111-1111-4111-8111-111111111111" }, session: "sealed-session" });
    const response = await GET(new Request("https://account.atumplatform.com/admin/auth/callback?code=x&state=y"));
    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe("https://account.atumplatform.com/admin/dashboard");
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    const session = response.cookies.get("atum_admin_session");
    expect(session?.value).toBe("sealed-session");
    expect(session?.httpOnly).toBe(true);
    expect(session?.secure).toBe(true);
    expect(session?.sameSite).toBe("strict");
    expect(session?.path).toBe("/admin");
    expect(response.cookies.get("atum_admin_oidc")?.maxAge).toBe(0);
  });

  it("returns the same content-free denial for a rejected callback", async () => {
    state.finish.mockResolvedValue(null);
    const response = await GET(new Request("https://account.atumplatform.com/admin/auth/callback?code=x&state=bad"));
    expect(response.status).toBe(404);
    expect(await response.text()).toBe("");
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    expect(response.cookies.get("atum_admin_oidc")?.maxAge).toBe(0);
    expect(response.cookies.get("atum_admin_session")).toBeUndefined();
  });
});
