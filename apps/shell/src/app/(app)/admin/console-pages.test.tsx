// @vitest-environment node
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { DASHBOARD_FIXTURE, REPORTS_FIXTURE, v1Snapshot, v2Snapshot } from "@/lib/__fixtures__/admin-v2";

const state = vi.hoisted(() => ({
  userId: null as string | null,
  masActor: null as null | { principal: string },
  load: vi.fn(),
  rpc: vi.fn(),
  reports: { data: null as unknown[] | null, error: null as unknown },
  messages: [] as unknown[],
  readMessages: vi.fn(),
}));

vi.mock("next/navigation", () => ({
  notFound: () => { throw new Error("NEXT_NOT_FOUND"); },
  redirect: (to: string) => { throw new Error(`NEXT_REDIRECT ${to}`); },
  useRouter: () => ({ refresh: vi.fn() }),
}));
vi.mock("next/headers", () => ({ cookies: async () => ({ get: () => ({ value: "sealed-admin-session" }) }) }));
vi.mock("@/lib/admin-mas-auth", () => ({
  ADMIN_SESSION_COOKIE: "atum_admin_session",
  validateAdminMasSessionCookie: async () => state.masActor,
  adminMasReader: () => null,
}));
vi.mock("@/app/admin/sign-in/actions", () => ({ signOutAdmin: vi.fn(), switchAdminAccount: vi.fn() }));
vi.mock("@/lib/supabase/server", () => ({
  createClient: async () => ({ auth: { getUser: async () => ({ data: { user: state.userId ? { id: state.userId } : null } }) } }),
}));
vi.mock("@/lib/admin-mission-control", async (importOriginal) => ({
  ...await importOriginal<typeof import("@/lib/admin-mission-control")>(),
  loadMissionControl: state.load,
}));
vi.mock("@/lib/supabase/service", () => ({
  createServiceRoleClient: () => ({
    schema: () => ({
      rpc: state.rpc,
      from: (table: string) => table === "reports"
        ? { select: () => ({ eq: () => ({ order: () => ({ order: () => ({ limit: async () => ({ ...state.reports, count: state.reports.data?.length ?? null }) }) }) }) }) }
        : { select: () => ({ in: state.readMessages }) },
    }),
  }),
}));

import { resetAdminDashboardCache } from "@/lib/admin-dashboard";
import DashboardPage from "./dashboard/page";
import MoneyPage from "./money/page";
import PeoplePage from "./people/page";
import ReleasesPage from "./releases/page";
import ReportsPage from "./reports/page";
import SystemPage from "./system/page";

const owner = "11111111-1111-4111-8111-111111111111";
const stranger = "22222222-2222-4222-8222-222222222222";
const text = (html: string) => html.replace(/<[^>]+>/g, " ").replace(/&#x27;/g, "'").replace(/&amp;/g, "&").replace(/\s+/g, " ");
const REPORT_FN: Record<string, keyof typeof DASHBOARD_FIXTURE> = {
  admin_report_users: "users", admin_report_assistants: "assistants", admin_report_apps: "apps",
  admin_report_money: "money", admin_report_health: "health", admin_report_activity: "activity",
};
const people = (params: Record<string, string> = {}) => PeoplePage({ searchParams: Promise.resolve(params) });

describe("owner console v2 pages", () => {
  beforeEach(() => {
    resetAdminDashboardCache();
    process.env.ATUM_ADMIN_USER_IDS = owner;
    state.userId = null;
    state.masActor = null;
    state.load.mockReset();
    state.load.mockImplementation(async () => v2Snapshot());
    state.rpc.mockReset();
    state.rpc.mockImplementation(async (fn: string) => {
      if (fn === "admin_mc_topups_ict" && DASHBOARD_FIXTURE.money.ok) {
        return { data: { asOf: DASHBOARD_FIXTURE.generatedAt, days: DASHBOARD_FIXTURE.money.data.days }, error: null };
      }
      const part = DASHBOARD_FIXTURE[REPORT_FN[fn]!] as { ok: boolean; data?: unknown };
      return { data: part?.ok ? part.data : null, error: null };
    });
    state.reports = { data: [], error: null };
    state.messages = [];
    state.readMessages.mockReset().mockImplementation(async () => ({ data: state.messages, error: null }));
  });
  afterEach(() => { delete process.env.ATUM_ADMIN_USER_IDS; });

  it("is the same content-free 404 on every page for strangers, before any data is read", async () => {
    for (const page of [() => MoneyPage(), () => SystemPage(), () => ReleasesPage(), () => people(), () => DashboardPage(), () => ReportsPage()]) {
      state.userId = null;
      await expect(page()).rejects.toThrow("NEXT_NOT_FOUND");
      state.userId = stranger;
      await expect(page()).rejects.toThrow("NEXT_NOT_FOUND");
    }
    expect(state.load).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
    expect(state.readMessages).not.toHaveBeenCalled();
  });

  it("sends the old Overview to System and the old Reports page to People › Reports for the owner", async () => {
    state.masActor = { principal: owner };
    await expect(DashboardPage()).rejects.toThrow("NEXT_REDIRECT /admin/system");
    await expect(ReportsPage()).rejects.toThrow("NEXT_REDIRECT /admin/people?tab=reports");
    state.masActor = null;
    state.userId = owner;
    await expect(ReportsPage()).rejects.toThrow("NEXT_REDIRECT /admin/people?tab=reports");
  });

  it("opens People › Reports on the console session alone (no second sign-in)", async () => {
    state.masActor = { principal: owner };
    state.reports = { data: [{ id: "r1", reporter_user_id: owner, reported_user_id: stranger, conversation_id: null, message_id: "m1", reason: "spam", note: "five links", auto_blocked: false, status: "open", created_at: "2026-11-30T02:00:00.000Z" }], error: null };
    state.messages = [{ id: "m1", content: "SAMPLE body", recalled_at: null }];
    await people();
    expect(state.readMessages).not.toHaveBeenCalled();
    const html = renderToStaticMarkup(await people({ tab: "reports" }));
    const body = text(html);
    expect(body).toContain("Open reports");
    expect(body).toContain("spam");
    expect(body).toContain("five links");
    // The evidence stays folded inside <details> until the owner opens it.
    expect(html).toMatch(/<details><summary>Show reported message<\/summary><q>SAMPLE body<\/q><\/details>/u);
    expect(html).toContain('aria-selected="true">Reports');
    state.readMessages.mockResolvedValueOnce({ data: null, error: { message: "fixture evidence failure" } });
    expect(text(renderToStaticMarkup(await people({ tab: "reports" })))).toContain("Couldn't load reports");
  });

  it("renders the rail, the title band with live status and data checks, and keeps sources hidden by default", async () => {
    state.masActor = { principal: owner };
    const html = renderToStaticMarkup(await people());
    expect(html).toMatch(/aria-current="page"[^>]*>.*People/u);
    for (const page of ["Mission control", "Releases", "Money", "System", "Directory", "Sign-up funnel", "Reports"]) expect(html).toContain(page);
    expect(html).toContain('role="switch" aria-checked="false"');
    expect(html).not.toContain("show-src");
    expect(text(html)).toMatch(/Checks matched \d+ min ago/u);
    expect(text(html)).toContain("Atum account · 11111111");
  });

  it("People shows the summary strip with as-of lines and the live directory", async () => {
    state.masActor = { principal: owner };
    const body = text(renderToStaticMarkup(await people({ filter: "failing" })));
    for (const label of ["People", "Clients seen today", "Clients seen in the last 5 min", "Paid a top-up", "Stuck in set-up", "Open reports"]) expect(body).toContain(label);
    expect(body).toContain("1,284");
    expect(body).toMatch(/as of just now/u);
    expect(body).toContain("Linh A.");
    expect(state.load).toHaveBeenCalledWith(expect.anything(), expect.objectContaining({ filter: "failing" }));
  });

  it("Sign-up funnel shows the stuck count and sign-up history from the users report", async () => {
    state.masActor = { principal: owner };
    const body = text(renderToStaticMarkup(await people({ tab: "funnel" })));
    expect(body).toContain("Where sign-ups stop");
    expect(body).toContain("Sign-ups per day");
    expect(body).toContain("Active people per day");
    expect(state.rpc).toHaveBeenCalledWith("admin_report_users", { p_days: 14 });
  });

  it("Releases shows real numbers with their sources, or a missing state that waits for the collector", async () => {
    state.masActor = { principal: owner };
    let body = text(renderToStaticMarkup(await ReleasesPage()));
    expect(body).toContain("412");
    expect(body).toContain("+18%");
    expect(body).toContain("On latest · 0.20.56");
    expect(body).toContain("99.71");
    expect(body).toContain("+14%");
    expect(body).toContain("Cloudflare zone GraphQL");
    state.load.mockImplementation(async () => v1Snapshot());
    body = text(renderToStaticMarkup(await ReleasesPage()));
    expect(body).toContain("release collector isn't reporting yet");
    expect(body).toContain("Waits for the Cloudflare download collector");
    expect(body).not.toContain("412");
  });

  it("Money reads the money report and shows a stale-proof missing state when it fails", async () => {
    state.masActor = { principal: owner };
    let body = text(renderToStaticMarkup(await MoneyPage()));
    expect(body).toContain("Top-ups paid · 7 days");
    expect(body).toContain("Top-ups paid per ICT day");
    expect(body).toContain("Top-up orders by status");
    expect(body).toContain("14,200,000 ₫");
    expect(body).toContain("248,000 paid · 2,852,000 promo · 0 earned");
    expect(body).toContain("atum.admin_report_money (0311)");
    resetAdminDashboardCache();
    state.rpc.mockImplementation(async (fn: string) => (fn === "admin_report_money" ? { data: null, error: { message: "relation atum_private.x does not exist" } } : { data: null, error: null }));
    body = text(renderToStaticMarkup(await MoneyPage()));
    expect(body).toContain("Money numbers are unavailable right now");
    expect(body).toContain("Money report unavailable");
    expect(body).not.toContain("atum_private.x");
  });

  it("System lists every source with its age and state, the data checks and the go-deeper links", async () => {
    state.masActor = { principal: owner };
    const checkedAt = v2Snapshot().counts.generatedAt;
    state.load.mockImplementation(async () => v2Snapshot({}, { reconciliation: { checkedAt, metrics: [
      { name: "Turns today", classification: "independent", checkedAt, computed: 2877, independent: 2870, tolerance: 0, ok: false },
    ] } }));
    const html = renderToStaticMarkup(await SystemPage());
    const body = text(html);
    expect(body).toContain("1 independent check mismatched · Turns today");
    expect(body).toContain("Mismatch Turns today Independent 2877 2870 0");
    for (const section of ["Live counts", "Downloads", "Installs", "Crash-free", "Money report", "Health report"]) expect(body).toContain(section);
    expect(body).toContain("61 / 80");
    expect(body).toContain("provider_timeout");
    expect(html).toContain('rel="noopener noreferrer"');
    expect(body).toContain("Not collected yet, so not shown");
  });
});
