// @vitest-environment node
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const state = vi.hoisted(() => ({
  userId: null as string | null,
  reader: null as null | { issuer: string; read: (route: string) => Promise<unknown>; clientLabels: Record<string, string> },
  rpc: vi.fn(),
}));

vi.mock("next/navigation", () => ({ notFound: () => { throw new Error("NEXT_NOT_FOUND"); } }));
vi.mock("next/headers", () => ({ cookies: async () => ({ get: () => undefined }) }));
vi.mock("@/lib/admin-mas-auth", () => ({
  ADMIN_SESSION_COOKIE: "atum_admin_session",
  validateAdminMasSessionCookie: async () => null,
  adminMasReader: () => state.reader,
}));
vi.mock("@/app/admin/sign-in/actions", () => ({ signOutAdmin: vi.fn(), switchAdminAccount: vi.fn() }));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.userId ? { id: state.userId } : null } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({ schema: () => ({ rpc: state.rpc }) }) }));

import { resetAdminPeopleCache } from "@/lib/admin-people";
import { fakeMasRead, ISSUER, LINH, personDetail } from "@/lib/__fixtures__/admin-people";
import AdminPersonPage from "./page";

const owner = "11111111-1111-4111-8111-111111111111";
const render = async (id: string, params: Record<string, string> = {}) =>
  renderToStaticMarkup(await AdminPersonPage({ params: Promise.resolve({ id }), searchParams: Promise.resolve(params) }));
const textOf = (html: string) => html.replace(/<[^>]+>/g, " ").replace(/&#x27;/g, "'").replace(/&amp;/g, "&");

describe("owner console person page", () => {
  beforeEach(() => {
    resetAdminPeopleCache();
    process.env.ATUM_ADMIN_USER_IDS = owner;
    state.userId = owner;
    state.reader = { issuer: ISSUER, read: fakeMasRead(), clientLabels: { NATIVE: "Atum for Mac" } };
    state.rpc.mockReset();
    state.rpc.mockImplementation(async (fn: string, args: { p_principal: string }) =>
      ({ data: fn === "admin_user_detail" && args.p_principal === LINH ? personDetail() : null, error: null }));
  });
  afterEach(() => { delete process.env.ATUM_ADMIN_USER_IDS; });

  it("is a 404 for anyone but the owner, before any read", async () => {
    state.userId = "22222222-2222-4222-8222-222222222222";
    await expect(render(LINH)).rejects.toThrow("NEXT_NOT_FOUND");
    state.userId = null;
    await expect(render(LINH)).rejects.toThrow("NEXT_NOT_FOUND");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("is a 404 for an unknown or malformed id", async () => {
    await expect(render("43500000-0000-4000-8000-000000000009")).rejects.toThrow("NEXT_NOT_FOUND");
    await expect(render("not-a-uuid")).rejects.toThrow("NEXT_NOT_FOUND");
  });

  it("shows the profile, assistants, Team Spaces, Macs, sign-ins and the activity timeline", async () => {
    const html = await render(LINH.toUpperCase());
    const text = textOf(html);
    for (const value of ["Linh Trần", "@linh", "linh@example.test", "linh.google@example.test", "user-0a1b", "@user-0a1b:example.test",
      "Activity per day (30 d)", "Atum Bot", "GPT-6.1 Terra", "Hoa Sen Studio", "Linh’s MacBook Air", "Atum for Mac", "Safari on iPhone",
      "Follow-up sweep", "answered", "failed", "42 s", "charged 1.25 Protons", "+100,000 Protons", "95,000 VND", "Signed up",
      "Started chat with skinexa", "no message content", "100,000", "2.5 held"])
      expect(text).toContain(value);
    expect(html).toContain(`href="/admin/people/${LINH}?before_at=`);
    expect(html).toContain("before_key=signup%3A1");
    expect(text).not.toContain("203.0.113.7");
    expect(text).not.toContain("nhat-thuc");
    expect(text).toMatch(/Atum\s+·\s+cloud\s+·\s+42 s/);
    expect(state.rpc).toHaveBeenCalledWith("admin_user_detail", { p_principal: LINH, p_limit: 50, p_before_at: null, p_before_key: null });
  });

  it("passes a valid cursor through and offers the way back to the newest", async () => {
    const html = await render(LINH, { before_at: "2026-11-10T04:30:00.000Z", before_key: "signup:1" });
    expect(state.rpc).toHaveBeenCalledWith("admin_user_detail", expect.objectContaining({ p_before_at: "2026-11-10T04:30:00.000Z", p_before_key: "signup:1" }));
    expect(textOf(html)).toContain("← Newest");
  });

  it("uses the historical model pin for turn attribution", async () => {
    const detail = personDetail();
    const turn = detail.events.find((event) => event.kind === "turn")!;
    turn.provider_model = "openai/gpt-6.1-sol";
    state.rpc.mockResolvedValueOnce({ data: detail, error: null });

    const text = textOf(await render(LINH));
    expect(text).toContain("GPT-6.1 Terra · high");
    expect(text).toMatch(/GPT-6\.1 Sol\s+·\s+cloud\s+·\s+42 s\s+·\s+charged 1\.25 Protons/);
  });

  it("shows unavailable, not the error, when the database fails", async () => {
    state.rpc.mockImplementation(async () => ({ data: null, error: { message: "permission denied for function admin_user_detail" } }));
    const text = textOf(await render(LINH));
    expect(text).toContain("unavailable right now");
    expect(text).not.toContain("permission denied");
  });
});
