// Synthetic owner-console data for tests and screenshots: never production data. Shapes match
// migration 0435's admin_report_people / admin_user_detail and a MAS admin directory.
import type { AdminPersonFacts, PeopleReport, PersonDetailReport } from "../admin-people";

export const ISSUER = "https://mas.example.test/";
export const LINH = "98a7ccc0-9398-49a7-816f-c7bfab271388";
export const BAO = "43500000-0000-4000-8000-000000000002";
export const CHI = "43500000-0000-4000-8000-000000000003";
export const SUSPENDED = "43500000-0000-4000-8000-000000000004";
export const MAS_LINH = "01JDRVCMPNXQ7R8S9T0V2W3X4Y";
export const MAS_BAO = "01JDRVCMPNXQ7R8S9T0V2W3PAD";
export const MAS_CHI = "01JDRVCMPNXQ7R8S9T0V2W3EXP";

const ago = (now: number, hours: number) => new Date(now - hours * 3_600_000).toISOString();

function facts(base: Partial<AdminPersonFacts> & Pick<AdminPersonFacts, "id" | "signed_up_at">): AdminPersonFacts {
  return {
    state: "active", issuer: ISSUER, mas_user: null, matrix_user: null, handle: null, display_name: null,
    verification: null, google_email: null, google_state: null,
    assistants: { active: 0, total: 0, list: [] },
    cloud: { agents: 0, state: "none", reason: "no_offer", trial_ends_at: null, paid_through: null },
    protons: { unit: "micro_proton", available: 0, held: 0 },
    last_active_at: null, turns_7d: 0, messages_7d: 0, turns_30d: 0, messages_30d: 0,
    companies: { count: 0, list: [] },
    ...base,
  };
}

export function peopleReport(now = Date.parse("2026-11-10T07:30:00Z")): PeopleReport {
  return {
    generated_at: new Date(now).toISOString(),
    time_zone: "Asia/Ho_Chi_Minh",
    totals: { people: 4, signups_today: 1, signups_7d: 1, signups_30d: 3, active_today: 1, active_7d: 2 },
    truncated: false,
    people: [
      facts({ id: LINH, signed_up_at: ago(now, 3), mas_user: MAS_LINH, matrix_user: "@user-0a1b:example.test",
        handle: "linh", display_name: "Linh Trần", google_email: "linh.google@example.test", google_state: "ready",
        assistants: { active: 2, total: 2, list: [{ id: "a1", name: "Atum Bot", status: "active", is_default: true },
          { id: "a2", name: "Sổ tay", status: "active", is_default: false }] },
        cloud: { agents: 1, state: "trial", reason: null, trial_ends_at: ago(now, -24 * 7), paid_through: null },
        protons: { unit: "micro_proton", available: 100_000_000_000, held: 2_500_000 },
        last_active_at: ago(now, 0.5), turns_7d: 14, messages_7d: 11, turns_30d: 14, messages_30d: 11,
        companies: { count: 1, list: [{ id: "c1", name: "Hoa Sen Studio", role: "admin" }] } }),
      facts({ id: CHI, signed_up_at: ago(now, 240), mas_user: MAS_CHI, display_name: "Chi Lê",
        assistants: { active: 1, total: 1, list: [{ id: "a3", name: "Mây", status: "active", is_default: true }] },
        cloud: { agents: 0, state: "trial_expired", reason: null, trial_ends_at: ago(now, 72), paid_through: null },
        last_active_at: ago(now, 48), turns_7d: 1, messages_7d: 1, turns_30d: 6, messages_30d: 6,
        companies: { count: 1, list: [{ id: "c1", name: "Hoa Sen Studio", role: "member" }] } }),
      facts({ id: SUSPENDED, signed_up_at: ago(now, 480), state: "suspended" }),
      facts({ id: BAO, signed_up_at: ago(now, 960), mas_user: MAS_BAO, matrix_user: "@user-0c2d:example.test",
        handle: "bao", display_name: "Bảo Nguyễn",
        cloud: { agents: 1, state: "paid", reason: "paid_access", trial_ends_at: null, paid_through: ago(now, -24 * 30) },
        protons: { unit: "micro_proton", available: 12_340_000, held: 0 }, last_active_at: ago(now, 24 * 9),
        assistants: { active: 1, total: 2, list: [{ id: "a4", name: "Bếp", status: "active", is_default: true },
          { id: "a5", name: "Old", status: "retired", is_default: false }] } }),
    ],
  };
}

/** MAS admin list resources for the same people. */
export function masLists() {
  const user = (id: string, username: string, extra: Record<string, unknown> = {}) =>
    ({ type: "user", id, attributes: { username, created_at: "2026-11-01T00:00:00Z", locked_at: null, deactivated_at: null, ...extra } });
  const email = (id: string, owner: string, address: string) => ({ type: "user-email", id, attributes: { user_id: owner, email: address, created_at: "2026-11-01T00:00:00Z" } });
  return {
    users: [user(MAS_LINH, "user-0a1b"), user(MAS_BAO, "user-0c2d"), user(MAS_CHI, "user-0e3f", { locked_at: "2026-11-09T00:00:00Z" })],
    "user-emails": [email("01JDRVCMPNXQ7R8S9T0V2W0001", MAS_LINH, "linh@example.test"),
      email("01JDRVCMPNXQ7R8S9T0V2W0002", MAS_BAO, "bao.nguyen@example.test"),
      email("01JDRVCMPNXQ7R8S9T0V2W0003", MAS_CHI, "chi@example.test")],
    "upstream-oauth-links": [{ type: "upstream-oauth-link", id: "01JDRVCMPNXQ7R8S9T0V2W0004",
      attributes: { user_id: MAS_BAO, provider_id: "01JDRVCMPNXQ7R8S9T0V2W0005", subject: "google-subject" } }],
    "upstream-oauth-providers": [{ type: "upstream-oauth-provider", id: "01JDRVCMPNXQ7R8S9T0V2W0005",
      attributes: { issuer: "https://accounts.google.com", human_name: null } }],
    "user-sessions": [{ type: "user-session", id: "01JDRVCMPNXQ7R8S9T0V2W0006", attributes: { user_id: MAS_LINH,
      created_at: "2026-11-10T04:00:00Z", last_active_at: "2026-11-10T07:00:00Z", finished_at: null, last_active_ip: "203.0.113.7",
      user_agent: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 Version/18.0 Mobile Safari/604.1" } }],
    "oauth2-sessions": [{ type: "oauth2-session", id: "01JDRVCMPNXQ7R8S9T0V2W0007", attributes: { user_id: MAS_LINH,
      created_at: "2026-11-04T04:00:00Z", last_active_at: "2026-11-10T07:20:00Z", finished_at: null, client_id: "NATIVE", last_active_ip: "203.0.113.7" } }],
    "compat-sessions": [],
  } as Record<string, any[]>;
}

/** A fake MAS admin reader over masLists(): honours filter[user], page[first]/[after] and page[last]. */
export function fakeMasRead(lists = masLists()) {
  return async (route: string): Promise<unknown> => {
    const url = new URL(route, "https://mas.example.test");
    const resource = url.pathname.replace("/api/admin/v1/", "");
    if (resource.startsWith("users/")) {
      const found = lists.users!.find((u) => u.id === resource.slice(6));
      if (!found) throw new Error("404");
      return { data: found };
    }
    let items = lists[resource] ?? [];
    const owner = url.searchParams.get("filter[user]");
    if (owner) items = items.filter((item) => item.attributes.user_id === owner);
    const last = url.searchParams.get("page[last]");
    return { data: last ? items.slice(-Number(last)) : items, links: {} };
  };
}

export function personDetail(now = Date.parse("2026-11-10T07:30:00Z")): PersonDetailReport {
  const profile = peopleReport(now).people[0]!;
  const day = (offset: number) => new Date(now - offset * 86_400_000).toISOString().slice(0, 10);
  return {
    generated_at: new Date(now).toISOString(),
    time_zone: "Asia/Ho_Chi_Minh",
    profile,
    assistants: [
      { id: "a1", name: "Atum Bot", status: "active", is_default: true, created_at: ago(now, 3), agent: "g1",
        model: "nhat-thuc", effort: "high", home: "cloud", cloud: "active", turns_30d: 12 },
      { id: "a2", name: "Sổ tay", status: "active", is_default: false, created_at: ago(now, 2), agent: "g2", home: "mac", turns_30d: 2 },
    ],
    companies: [{ id: "c1", name: "Hoa Sen Studio", role: "admin", state: "active", invited_at: ago(now, 2.5), joined_at: ago(now, 2.5), retired: false }],
    devices: [{ id: "d1", name: "Linh’s MacBook Air", platform: "macos", os_version: "26.6.2", state: "active", added_at: ago(now, 2), revoked_at: null, connected: true }],
    days: Array.from({ length: 30 }, (_, i) => ({ day: day(29 - i), turns: i === 29 ? 9 : i === 28 ? 5 : 0, messages: i === 29 ? 7 : i === 28 ? 4 : 0 })),
    events: [
      { at: ago(now, 0.5), key: "turn:00000000-0000-4000-8000-000000000001", kind: "turn", summary: "Turn", assistant: "Atum Bot",
        model: "nhat-thuc", outcome: "answered", duration_seconds: 42, charged_micro_protons: 1_250_000, place: "cloud" },
      { at: ago(now, 0.8), key: "turn:00000000-0000-4000-8000-000000000002", kind: "turn", summary: "Turn", assistant: "Atum Bot",
        outcome: "failed", duration_seconds: 9, charged_micro_protons: 0, place: "cloud" },
      { at: ago(now, 1), key: "sweep:00000000-0000-4000-8000-000000000003", kind: "sweep", summary: "Follow-up sweep", assistant: "Atum Bot",
        outcome: "answered · offer", place: "cloud" },
      { at: ago(now, 1.2), key: "money:1", kind: "money", summary: "Proton top-up credited", amount_micro_protons: 100_000_000_000 },
      { at: ago(now, 1.3), key: "topup_order:1", kind: "money", summary: "Top-up order protons-100k", outcome: "paid at 2026-11-10 06:12 UTC",
        amount_micro_protons: 100_000_000_000, amount_vnd: 95000 },
      { at: ago(now, 2), key: "device:1:added", kind: "device", summary: "Connected Linh’s MacBook Air", outcome: "macos 26.6.2", place: "mac" },
      { at: ago(now, 2.5), key: "company:1", kind: "team_space", summary: "Created Team Space Hoa Sen Studio", outcome: "active" },
      { at: ago(now, 2.6), key: "app_start:1", kind: "app_start", summary: "Started chat with skinexa", outcome: "ready" },
      { at: ago(now, 2.7), key: "enrollment:1", kind: "cloud", summary: "Cloud enrollment", assistant: "Atum Bot", outcome: "active", place: "cloud" },
      { at: ago(now, 2.8), key: "trial:161:start", kind: "trial", summary: "Cloud trial started", outcome: "active", place: "cloud" },
      { at: ago(now, 2.9), key: "handle:1", kind: "handle", summary: "Claim @linh", outcome: "assigned" },
      { at: ago(now, 3), key: "signup:1", kind: "signup", summary: "Signed up" },
    ],
    next: { before_at: ago(now, 3), before_key: "signup:1" },
  };
}
