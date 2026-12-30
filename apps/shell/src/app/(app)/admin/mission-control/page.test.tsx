// @vitest-environment node
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { mcFixtureSnapshot } from "@/lib/__fixtures__/mission-control";
import { v2Snapshot } from "@/lib/__fixtures__/admin-v2";
import { mcQueryString, parseMcQuery } from "@/lib/admin-mission-control-view";

const state = vi.hoisted(() => ({
  userId: null as string | null,
  masActor: null as null | { principal: string },
  load: vi.fn(),
}));

vi.mock("next/navigation", () => ({
  notFound: () => { throw new Error("NEXT_NOT_FOUND"); },
  redirect: (to: string) => { throw new Error(`NEXT_REDIRECT ${to}`); },
  useRouter: () => ({ refresh: () => undefined }),
}));
vi.mock("next/headers", () => ({ cookies: async () => ({ get: () => ({ value: "sealed-admin-session" }) }) }));
vi.mock("@/lib/admin-mas-auth", () => ({
  ADMIN_SESSION_COOKIE: "atum_admin_session",
  validateAdminMasSessionCookie: async () => state.masActor,
}));
vi.mock("@/app/admin/sign-in/actions", () => ({ signOutAdmin: vi.fn(), switchAdminAccount: vi.fn() }));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.userId ? { id: state.userId } : null } }) } }),
}));
vi.mock("@/lib/supabase/service", () => ({ createServiceRoleClient: () => ({ schema: () => ({}) }) }));
vi.mock("@/lib/admin-mission-control", () => ({ loadMissionControl: state.load }));

import AdminLandingPage from "../page";
import MissionControlPage from "./page";

const owner = "11111111-1111-4111-8111-111111111111";
const stranger = "22222222-2222-4222-8222-222222222222";
const render = async (params: Record<string, string> = {}) =>
  renderToStaticMarkup(await MissionControlPage({ searchParams: Promise.resolve(params) }));

describe("Mission control page", () => {
  beforeEach(() => {
    process.env.ATUM_ADMIN_USER_IDS = owner;
    state.userId = null;
    state.masActor = null;
    state.load.mockReset();
    state.load.mockImplementation(async (_client: unknown, query: Parameters<typeof mcFixtureSnapshot>[0]) => v2Snapshot(query));
  });
  afterEach(() => { delete process.env.ATUM_ADMIN_USER_IDS; });

  it("is a content-free 404 for strangers, without loading anything", async () => {
    await expect(render()).rejects.toThrow("NEXT_NOT_FOUND");
    state.userId = stranger;
    await expect(render()).rejects.toThrow("NEXT_NOT_FOUND");
    await expect(AdminLandingPage()).rejects.toThrow("NEXT_NOT_FOUND");
    expect(state.load).not.toHaveBeenCalled();
  });

  it("is where /admin lands for the owner", async () => {
    state.masActor = { principal: owner };
    await expect(AdminLandingPage()).rejects.toThrow("NEXT_REDIRECT /admin/mission-control");
  });

  it("loads with the query from the URL and renders the v2 console with the incident count, freshness and data checks", async () => {
    state.masActor = { principal: owner };
    const html = await render({ filter: "failing", sort: "protons", search: "  linh " });
    expect(state.load).toHaveBeenCalledWith(expect.anything(), { filter: "failing", sort: "protons", search: "linh", cursor: null });
    expect(html).toContain("<h1>Mission control</h1>");
    expect(html).toMatch(/aria-current="page"[^>]*>.*?Mission control<span class="count num alert" aria-label="2 open">2<\/span>/u);
    expect(html).toContain("2 need a look");
    expect(html).toContain("Checks matched");
    expect(html).toContain("as of just now");
    expect(html).toContain("linh@example.com");
    expect(html).not.toContain(">Overview<");
  });

  it("parses only known filters and sorts, and writes short query strings", () => {
    expect(parseMcQuery({ filter: "drop table", sort: ["joined", "name"], search: "x".repeat(300) }))
      .toEqual({ filter: "all", sort: "joined", search: "x".repeat(100), cursor: null });
    expect(mcQueryString({ filter: "all", sort: "last_active", search: "", cursor: null })).toBe("");
    expect(mcQueryString({ filter: "stuck", sort: "name", search: "@a b", cursor: "25" })).toBe("?filter=stuck&search=%40a+b&sort=name&cursor=25");
  });
});
