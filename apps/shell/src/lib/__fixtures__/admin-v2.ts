// SAMPLE DATA ONLY — tests and screenshot renders of the owner console v2.
// Fake people (@example.com), invented release numbers. Never imported by app code.
import type { AdminDashboard } from "@/lib/admin-dashboard";
import type { AdminReportsResult } from "@/lib/admin-reports";
import type { McReleaseSnapshot, McSection, McSourceFreshness } from "@/lib/admin-mission-control-types";
import type { V2Snapshot } from "@/lib/admin-v2-adapter";
import { MC_FIXTURE_NOW, mcFixtureSnapshot, type McFixtureQuery } from "@/lib/__fixtures__/mission-control";

const iso = (minutesAgo: number) => new Date(MC_FIXTURE_NOW - minutesAgo * 60_000).toISOString();

/** Day keys ending at the fixture day, oldest first. */
export function fixtureDays(count: number) {
  return Array.from({ length: count }, (_, i) => new Date(MC_FIXTURE_NOW - (count - 1 - i) * 86_400_000).toISOString().slice(0, 10));
}

/** Deterministic wobble so charts look real without randomness in tests. */
const wave = (i: number, base: number, slope: number, amp: number) => Math.max(0, Math.round(base + slope * i + amp * Math.sin(i * 1.7) + (amp / 2) * Math.cos(i * 0.6)));

export const V2_FRESHNESS: Record<McSection, McSourceFreshness> = {
  counts: { asOf: iso(0.5), source: "atum.admin_mc_counts · admin_person_activity (0567)", status: "fresh" },
  people: { asOf: iso(0.5), source: "atum.admin_mc_people (0567) + MAS directory", status: "fresh" },
  activity: { asOf: iso(0.2), source: "atum.admin_mc_activity (0567)", status: "fresh" },
  incidents: { asOf: iso(3), source: "atum.admin_mc_watchdog_scan (0567)", status: "fresh" },
  releases: { asOf: iso(42), source: "Cloudflare zone GraphQL · hourly collector", status: "fresh", coverageSince: "2026-11-02" },
  email: { asOf: iso(1), source: "MAS admin directory", status: "fresh" },
};

const days30 = fixtureDays(30);
const days14 = fixtureDays(14);

export const V2_RELEASES: McReleaseSnapshot = {
  dmgFetches7d: 412,
  dmgFetchesPrevious7d: 350,
  dmgRangeRequests7d: 37,
  latestStableVersion: "0.20.56",
  firstLaunches7d: 318,
  firstLaunchesPrevious7d: 280,
  activeInstalls7d: 1_046,
  adoption: { version: "0.20.56", count: 743, eligible: 1_046 },
  dailyFetches: days30.map((day, i) => ({ day, fetches: wave(i, 30, 1.6, 7), rangeRequests: wave(i, 3, 0.1, 2), estimated: i === 12 })),
  dailyFirstLaunches: days30.map((day, i) => ({ day, count: wave(i, 22, 1.2, 6) })),
  dailyActiveInstalls: days14.flatMap((day, i) => {
    const latest = i >= 11 ? [180, 520, 743][i - 11]! : 0;
    const prev = i >= 11 ? Math.max(181, 700 - latest) : 520 + i * 6;
    return [
      { day, version: "0.20.56", count: latest },
      { day, version: "0.20.55", count: prev },
      { day, version: "0.20.54", count: Math.max(72, 260 - i * 12) },
      { day, version: "0.20.52", count: 40 },
      { day, version: "0.20.49", count: 10 },
    ].filter((row) => row.count > 0);
  }),
  versions: [
    { version: "0.20.56", platform: "mac", dmgFetches7d: 301, firstLaunches7d: 240, activeInstalls7d: 743, crashFreeSessionRate: 0.9971 },
    { version: "0.20.55", platform: "mac", dmgFetches7d: 88, firstLaunches7d: 61, activeInstalls7d: 181, crashFreeSessionRate: 0.9948 },
    { version: "0.20.54", platform: "mac", dmgFetches7d: 23, firstLaunches7d: 17, activeInstalls7d: 72, crashFreeSessionRate: 0.9912 },
    { version: "0.20.49", platform: "mac", dmgFetches7d: 0, firstLaunches7d: null, activeInstalls7d: 50, crashFreeSessionRate: 0.984 },
  ],
  freshness: {
    downloads: { asOf: iso(42), source: "Cloudflare zone GraphQL (httpRequestsAdaptiveGroups) · updates.atumplatform.com", status: "fresh", coverageSince: "2026-11-02" },
    installations: { asOf: iso(6), source: "atum.app_installations (0567) · app first-launch + foreground events", status: "fresh" },
    crashFree: { asOf: iso(70), source: "Sentry release health · sessions", status: "fresh" },
  },
};

export function v2Snapshot(query: McFixtureQuery = {}, overrides: Partial<V2Snapshot> = {}): V2Snapshot {
  const base = mcFixtureSnapshot(query);
  return {
    ...base,
    counts: { ...base.counts, activeBySurface: { mac: 2, phone: 1 }, protonsUsed7d: { total: 3_100_000, paid: 248_000, promo: 2_852_000, earned: 0 } },
    freshness: V2_FRESHNESS,
    releases: V2_RELEASES,
    reconciliation: {
      checkedAt: iso(3),
      metrics: [
        { name: "People", classification: "consistency", checkedAt: iso(3), computed: 1_284, independent: 1_284, tolerance: 0, ok: true },
        { name: "DMG fetches", classification: "independent", checkedAt: iso(12), computed: 58, independent: 57, tolerance: 2, ok: true },
      ],
    },
    ...overrides,
  };
}

/** The pre-0567 loader: no freshness, no releases. */
export function v1Snapshot(query: McFixtureQuery = {}, overrides: Partial<V2Snapshot> = {}): V2Snapshot {
  return { ...mcFixtureSnapshot(query), ...overrides };
}

const days = fixtureDays(14);

export const DASHBOARD_FIXTURE: AdminDashboard = {
  generatedAt: new Date(MC_FIXTURE_NOW - 40_000).toISOString(),
  days: 14,
  users: {
    ok: true,
    data: {
      totals: { people: 1_284, agents: 1_540, apps: 6, organizations: 31, legacy_shell_accounts: 12 },
      days: days.map((day, i) => ({ day, signups: wave(i, 4, 0.2, 2), active: wave(i, 420, 6, 30) })),
      official: [],
    },
  },
  assistants: {
    ok: true,
    data: {
      assistants: { total: 1_540, by_status: { active: 1_498, retired: 42 } },
      cloud: { enrollments_active: 62, seats_used: 61, seats_capacity: 80, enrollments_by_state: { active: 61, restarting: 1, pending: 2 } },
      days: days.map((day, i) => ({ day, cloud_turns: wave(i, 2_400, 30, 200), mac_turns: 0, answered: wave(i, 2_300, 30, 180), stopped: wave(i, 20, 0, 6), failed: wave(i, 30, 0, 10), uncertain: i % 4 === 0 ? 2 : 0 })),
      latency_seconds: { samples: 2_877, p50: 3.1, p90: 9.4 },
    },
  },
  apps: {
    ok: true,
    data: {
      start_requests: [],
      turns_by_app_day: [],
      failure_classes: [{ slug: "moon", state: "failed", outcome_code: "provider_timeout", undeliverable_reason: "", reconciliation: "", count: 9 }],
      bots: [{ slug: "moon", state: "active", session_state: "ready" }, { slug: "andy", state: "active", session_state: "ready" }, { slug: "skinexa", state: "paused", session_state: null }],
    },
  },
  money: {
    ok: true,
    data: {
      topups: { by_status: { paid: 41, pending: 3, failed: 2 }, paid_orders: 41, paid_vnd: 14_200_000 },
      days: days.map((day, i) => ({ day, paid_orders: wave(i, 3, 0.1, 2), paid_vnd: wave(i, 900_000, 20_000, 300_000), protons_granted: wave(i, 25_000, 0, 9_000), protons_consumed: wave(i, 380_000, 9_000, 60_000) })),
      ledger_operations: [],
      store: { purchases_by_kind_status: [{ kind: "look_pack", status: "completed", count: 12, protons: 36_000 }], hires: { assistant: 3 } },
      refunds: { store_refunds: 1, store_refunded_protons: 3_000, spend_refunds: 2, spend_refunded_protons: 1_400 },
    },
  },
  health: {
    ok: true,
    data: {
      cloud_outcomes_window: { answered: 32_100, failed: 412, stopped: 280 },
      app_bot_turns_not_published: {},
      drive_mappings: { active: 940, pending: 4 },
      drive_provisioning: { pending: 4, blocked: 0, last_error_codes: {} },
      watchdog_events_window: 38,
      admission_denials_window: {},
      open_reports: 2,
    },
  },
  activity: { ok: true, data: [] },
};

export const REPORTS_FIXTURE: AdminReportsResult = {
  ok: true,
  count: 2,
  oldestAt: iso(600),
  readAt: new Date(MC_FIXTURE_NOW).toISOString(),
  reports: [
    {
      id: "r1", reporterUserId: "43500000-0000-4000-8000-000000000002", reportedUserId: "43500000-0000-4000-8000-000000000004",
      conversationId: "c0000000-0000-4000-8000-000000000001", messageId: "m0000000-0000-4000-8000-000000000001",
      reason: "spam", note: "Sent the same link five times", autoBlocked: false, createdAt: iso(5 * 60),
      message: { recalled: false, content: "SAMPLE reported text" },
    },
    {
      id: "r2", reporterUserId: "43500000-0000-4000-8000-000000000001", reportedUserId: null, conversationId: null, messageId: null,
      reason: "harassment", note: null, autoBlocked: true, createdAt: iso(50), message: null,
    },
  ],
};
