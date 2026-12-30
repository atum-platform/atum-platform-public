// Sample Mission Control data for tests and local renders. Fake people only
// (@example.com), never real users. Times are relative to MC_FIXTURE_NOW.
import type {
  McEvent, McFilter, McIncident, McPeoplePage, McPersonRow, McSnapshot, McSort,
} from "@/lib/admin-mission-control-types";

export const MC_FIXTURE_NOW = Date.parse("2026-11-30T07:30:00.000Z"); // 14:30 in Ho Chi Minh City

const ago = (minutes: number) => new Date(MC_FIXTURE_NOW - minutes * 60_000).toISOString();
const id = (n: number) => `43500000-0000-4000-8000-${String(n).padStart(12, "0")}`;

type PersonInput = Partial<McPersonRow> & Pick<McPersonRow, "name" | "email">;

function person(n: number, input: PersonInput): McPersonRow {
  return {
    userId: id(n),
    handle: null,
    joinedAt: ago(60 * 24 * 20),
    lastActiveAt: null,
    activeNow: false,
    surface: null,
    assistants: [],
    turnsToday: 0,
    lastFailure: null,
    protons: { balance: 5_000, spent7d: 0 },
    onboarding: "signed_up",
    stuck: false,
    googleConnected: false,
    apps: [],
    ...input,
  };
}

export const MC_PEOPLE: McPersonRow[] = [
  person(1, {
    name: "Linh A.", handle: "linh.sample", email: "linh@example.com", joinedAt: ago(60 * 24 * 12),
    lastActiveAt: ago(2), activeNow: true, surface: "mac", turnsToday: 46,
    assistants: [{ id: "a1", name: "Mai", status: "down" }, { id: "a2", name: "Khoa", status: "up" }],
    lastFailure: { at: ago(4), code: "provider_timeout", label: "provider timeout" },
    protons: { balance: 38_200, spent7d: 12_900 }, onboarding: "topped_up", googleConnected: true,
    apps: [{ slug: "moon", name: "Moon", turns7d: 21 }],
  }),
  person(2, {
    name: "Minh K.", handle: "minhk.sample", email: "minhk@example.com", joinedAt: ago(60 * 24 * 28),
    lastActiveAt: ago(0.2), activeNow: true, surface: "phone", turnsToday: 31,
    assistants: [{ id: "a3", name: "An", status: "up" }],
    protons: { balance: 120_000, spent7d: 4_100 }, onboarding: "topped_up", googleConnected: true,
    apps: [{ slug: "moon", name: "Moon", turns7d: 3 }, { slug: "andy", name: "Andy", turns7d: 9 }, { slug: "troly", name: "Trợ lý", turns7d: 1 }],
  }),
  person(3, {
    name: "Tuấn B.", email: "tuanb@example.com", joinedAt: ago(60 * 24 * 2), lastActiveAt: ago(60 * 24 * 2),
    surface: null, stuck: true,
  }),
  person(4, {
    name: "Hà C.", handle: "ha.sample", email: "hac@example.com", joinedAt: ago(60 * 24 * 21),
    lastActiveAt: ago(40), surface: "work", turnsToday: 12,
    assistants: [{ id: "a4", name: "Hạnh", status: "restarting" }],
    lastFailure: { at: ago(59), code: "agent_restarting", label: "agent restarting" },
    protons: { balance: 22_800, spent7d: 3_000 }, onboarding: "google", googleConnected: true,
    apps: [{ slug: "andy", name: "Andy", turns7d: 4 }],
  }),
  person(5, {
    name: null, handle: "namd.sample", email: "namd@example.com", joinedAt: ago(60 * 24 * 9),
    lastActiveAt: ago(5), activeNow: true, surface: "phone", turnsToday: 8,
    assistants: [{ id: "a5", name: "Nam", status: "unknown" }],
    protons: { balance: 0, spent7d: 800 }, onboarding: "topped_up", googleConnected: true,
    apps: [{ slug: "ben", name: "Ben", turns7d: 2 }],
  }),
  person(6, {
    name: "An H.", email: null, joinedAt: ago(60), lastActiveAt: ago(60), surface: "mac", stuck: true,
  }),
  person(7, {
    name: "Phúc G.", handle: "phuc.sample", email: "phucg@example.com", joinedAt: ago(15),
    lastActiveAt: ago(12), surface: "phone", turnsToday: 4,
    assistants: [{ id: "a7", name: "Phương", status: "up" }], onboarding: "first_answer",
  }),
];

export const MC_EVENTS: McEvent[] = [
  { id: "e1", at: ago(0.3), kind: "turn_failed", userId: id(1), personName: "Linh A.", detail: "provider timeout", problem: true, money: false },
  { id: "e2", at: ago(1), kind: "topup_paid", userId: id(2), personName: "Minh K.", detail: "500,000 ₫", problem: false, money: true },
  { id: "e3", at: ago(3), kind: "first_answer", userId: id(7), personName: "Phúc G.", detail: "Phone · 4 min after sign-up", problem: false, money: false },
  { id: "e4", at: ago(4), kind: "app_opened", userId: id(2), personName: "Minh K.", detail: "Opened moon", problem: false, money: false, app: { slug: "moon", name: "Moon" } },
  { id: "e5", at: ago(15), kind: "signed_up", userId: id(7), personName: "Phúc G.", detail: "Google", problem: false, money: false },
  { id: "e6", at: ago(18), kind: "assistant_restarted", userId: id(4), personName: "Hà C.", detail: "3rd time in 40 min", problem: true, money: false },
  { id: "e7", at: ago(60), kind: "topup_not_credited", userId: id(5), personName: null, detail: "paid 200,000 ₫, Protons pending", problem: true, money: true },
  { id: "e8", at: ago(180), kind: "google_expired", userId: null, personName: null, detail: "", problem: true, money: false },
];

export const MC_INCIDENTS: McIncident[] = [
  { id: "i2", level: "P2", title: "Sign-ups stalling at handle", detail: "4 of the last 9 sign-ups never picked a handle", openedAt: ago(22), userId: null, kind: "signup_stall" },
  { id: "i1", level: "P1", title: "Turns failing for Linh A.", detail: "3 in 10 min · provider timeout · Mai", openedAt: ago(4), userId: id(1), kind: "turn_failures" },
];

const SEARCHABLE = (p: McPersonRow) => [p.name, p.handle, p.email].filter(Boolean).join(" ").toLowerCase();

const FILTERS: Record<McFilter, (p: McPersonRow) => boolean> = {
  all: () => true,
  active_now: (p) => p.activeNow,
  failing: (p) => p.lastFailure !== null,
  new_today: (p) => MC_FIXTURE_NOW - Date.parse(p.joinedAt) < 24 * 3_600_000,
  stuck: (p) => p.stuck,
  spent_money: (p) => p.protons.spent7d > 0,
  paid_topup: (p) => p.onboarding === "topped_up",
  used_protons: (p) => p.protons.spent7d > 0,
};

const time = (iso: string | null) => (iso ? Date.parse(iso) : 0);
const SORTS: Record<McSort, (a: McPersonRow, b: McPersonRow) => number> = {
  last_active: (a, b) => time(b.lastActiveAt) - time(a.lastActiveAt),
  joined: (a, b) => time(b.joinedAt) - time(a.joinedAt),
  turns_today: (a, b) => b.turnsToday - a.turnsToday,
  protons: (a, b) => b.protons.balance - a.protons.balance,
  name: (a, b) => (a.name ?? a.handle ?? "").localeCompare(b.name ?? b.handle ?? ""),
};

export interface McFixtureQuery {
  filter?: McFilter;
  search?: string;
  sort?: McSort;
  cursor?: string | null;
  pageSize?: number;
}

/** Filters, searches, sorts and pages the sample people the way the real loader does server-side. */
export function mcFixturePeople(query: McFixtureQuery = {}, people: McPersonRow[] = MC_PEOPLE): McPeoplePage {
  const search = (query.search ?? "").trim().toLowerCase();
  const matching = people.filter((p) => !search || SEARCHABLE(p).includes(search));
  const filterCounts = Object.fromEntries(
    (Object.keys(FILTERS) as McFilter[]).map((key) => [key, matching.filter(FILTERS[key]).length]),
  ) as Record<McFilter, number>;
  const rows = matching.filter(FILTERS[query.filter ?? "all"]).sort(SORTS[query.sort ?? "last_active"]);
  const start = query.cursor ? Number(query.cursor) : 0;
  const size = query.pageSize ?? 25;
  const end = start + size;
  return { rows: rows.slice(start, end), total: rows.length, filterCounts, nextCursor: end < rows.length ? String(end) : null };
}

export function mcFixtureSnapshot(query: McFixtureQuery = {}, overrides: Partial<McSnapshot> = {}): McSnapshot {
  return {
    counts: {
      activeNow: 3, activeToday: 512, newToday: 2, turnsToday: 2_877, failedToday: 41, paidToday: 6,
      people: 1_284, generatedAt: new Date(MC_FIXTURE_NOW).toISOString(),
    },
    incidents: MC_INCIDENTS,
    people: mcFixturePeople(query),
    activity: MC_EVENTS,
    partial: [],
    ...overrides,
  };
}
