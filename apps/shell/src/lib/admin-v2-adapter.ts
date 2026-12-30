// The one place the v2 pages read loader shapes. Everything downstream works on
// these small view models, so the data lane can change its contract in one spot.
//
// Sources: Mission control snapshot (`loadMissionControl`, data-lane contract with
// per-section `freshness` and `releases`) and the 0311 owner reports
// (`loadAdminDashboard`) for Money, System and the sign-up charts.
import type { AdminDashboard, AdminSection } from "@/lib/admin-dashboard";
import type { McReconciliation, McReleaseSnapshot, McSection, McSnapshot } from "@/lib/admin-mission-control-types";
import { freshness, type Freshness } from "@/lib/admin-v2-view";

export type { McSnapshot as V2Snapshot };

// Legacy source names, used only when the loader returns no `freshness` for a section.
const LEGACY_SOURCE: Record<McSection, string> = {
  counts: "atum.admin_mc_counts (Supabase)",
  people: "atum.admin_mc_people (Supabase) + MAS directory for emails",
  activity: "atum.admin_mc_activity (Supabase)",
  incidents: "atum.admin_mc_incidents (Supabase)",
  releases: "release collector (not reporting yet)",
  email: "MAS admin directory",
};

export function mcFreshness(snapshot: McSnapshot, section: McSection): Freshness {
  const meta = snapshot.freshness?.[section];
  const partial = snapshot.partial.includes(section);
  // Without loader freshness, the DB-backed sections were read at generatedAt.
  const fallbackAsOf = section === "releases" ? null : partial ? null : snapshot.counts.generatedAt;
  const value = freshness(meta, { asOf: fallbackAsOf, source: LEGACY_SOURCE[section] });
  return partial && !value.unavailable ? { ...value, unavailable: true } : value;
}

// ---------- releases ----------

export interface ReleasesView {
  downloads: Freshness;
  installations: Freshness;
  firstLaunches: Freshness;
  crashFreeFreshness: Freshness;
  latestVersion: string | null;
  dmgFetches7d: number | null;
  dmgFetchesPrevious7d: number | null;
  rangeRequests7d: number | null;
  sampled: boolean;
  firstLaunches7d: number | null;
  firstLaunchesPrevious7d: number | null;
  activeInstalls7d: number | null;
  adoption: { version: string; pct: number; count: number; eligible: number } | null;
  crashFree: { version: string; rate: number } | null;
  dailyFetches: { day: string; value: number }[];
  dailyFirstLaunches: { day: string; value: number }[];
  stacked: { series: string[]; rows: { day: string; values: Record<string, number> }[] };
  versions: McReleaseSnapshot["versions"];
}

export function compareVersions(a: string, b: string) {
  const pa = a.split(".").map((part) => Number.parseInt(part, 10) || 0);
  const pb = b.split(".").map((part) => Number.parseInt(part, 10) || 0);
  for (let i = 0; i < Math.max(pa.length, pb.length); i += 1) {
    const diff = (pa[i] ?? 0) - (pb[i] ?? 0);
    if (diff !== 0) return diff;
  }
  return 0;
}

const UNAVAILABLE_RELEASES = "release collector (not reporting yet)";

export function releasesView(snapshot: McSnapshot): ReleasesView {
  const releases = snapshot.releases ?? null;
  const fallback = { asOf: null, source: UNAVAILABLE_RELEASES };
  const sampled = releases?.dailyFetches.some((day) => day.estimated) ?? false;
  const downloads = freshness(releases?.freshness.downloads, fallback, { sampled });
  const installations = freshness(releases?.freshness.installations, fallback);
  const firstLaunches = releases?.freshness.firstLaunches ? freshness(releases.freshness.firstLaunches, fallback) : installations;
  const crashFreeFreshness = freshness(releases?.freshness.crashFree, fallback);
  if (!releases) {
    const missing = { ...downloads, unavailable: true };
    return {
      downloads: missing, firstLaunches: missing, installations: { ...installations, unavailable: true }, crashFreeFreshness: { ...crashFreeFreshness, unavailable: true },
      latestVersion: null, dmgFetches7d: null, dmgFetchesPrevious7d: null, rangeRequests7d: null, sampled: false, firstLaunches7d: null, firstLaunchesPrevious7d: null, activeInstalls7d: null,
      adoption: null, crashFree: null, dailyFetches: [], dailyFirstLaunches: [], stacked: { series: [], rows: [] }, versions: [],
    };
  }
  const sortedVersions = releases.versions.map((row) => ({
    ...row, crashFreeSessionRate: row.crashFreeSessionRate === null ? null : row.crashFreeSessionRate * 100,
  })).sort((a, b) => compareVersions(b.version, a.version));
  const latestVersion = releases.latestStableVersion ?? releases.adoption?.version ?? null;
  const latestRow = sortedVersions.find((row) => row.version === latestVersion);

  // Stacked active installs: the three newest versions by name, the rest as "Older".
  const byDay = new Map<string, Record<string, number>>();
  const allVersions = [...new Set((releases.dailyActiveInstalls ?? []).map((row) => row.version))].sort((a, b) => compareVersions(b, a));
  const top = allVersions.slice(0, 3);
  for (const row of releases.dailyActiveInstalls ?? []) {
    const key = top.includes(row.version) ? row.version : "Older";
    const values = byDay.get(row.day) ?? {};
    values[key] = (values[key] ?? 0) + row.count;
    byDay.set(row.day, values);
  }
  const series = allVersions.length > 3 ? [...top, "Older"] : top;

  return {
    downloads, installations, firstLaunches, crashFreeFreshness, latestVersion,
    dmgFetches7d: releases.dmgFetches7d,
    dmgFetchesPrevious7d: releases.dmgFetchesPrevious7d ?? null,
    rangeRequests7d: releases.dmgRangeRequests7d,
    sampled,
    firstLaunches7d: releases.firstLaunches7d,
    firstLaunchesPrevious7d: releases.firstLaunchesPrevious7d ?? null,
    activeInstalls7d: releases.activeInstalls7d,
    adoption: releases.adoption && releases.adoption.eligible > 0
      ? { ...releases.adoption, pct: (releases.adoption.count / releases.adoption.eligible) * 100 }
      : null,
    crashFree: latestRow?.crashFreeSessionRate != null && latestVersion ? { version: latestVersion, rate: latestRow.crashFreeSessionRate } : null,
    dailyFetches: releases.dailyFetches.map((day) => ({ day: day.day, value: day.fetches })),
    dailyFirstLaunches: (releases.dailyFirstLaunches ?? []).map((day) => ({ day: day.day, value: day.count })),
    stacked: { series, rows: [...byDay.entries()].sort(([a], [b]) => a.localeCompare(b)).map(([day, values]) => ({ day, values })) },
    versions: sortedVersions,
  };
}

// ---------- 0311 owner reports (Money, System, sign-ups) ----------

const REPORT_SOURCE = {
  users: "atum.admin_report_users (0311)",
  assistants: "atum.admin_report_assistants (0311)",
  apps: "atum.admin_report_apps (0311)",
  money: "atum.admin_report_money (0311)",
  health: "atum.admin_report_health (0311)",
  activity: "atum.admin_report_activity (0311)",
} as const;

/** Report sections are cached up to 60 s per server; generatedAt is when they were read. */
export function reportFreshness(dashboard: AdminDashboard, key: keyof typeof REPORT_SOURCE): Freshness {
  const part = dashboard[key] as AdminSection<unknown>;
  return {
    asOf: part.ok ? dashboard.generatedAt : null,
    source: `${REPORT_SOURCE[key]} · ${dashboard.days}-day window, UTC days`,
    stale: false,
    unavailable: !part.ok,
    staleReason: null,
    coverageFrom: null,
    sampled: false,
  };
}

export function sum(values: number[]) {
  return values.reduce((total, value) => total + (Number.isFinite(value) ? value : 0), 0);
}

/** Last N days of a day series (the reports return the whole window, oldest first). */
export function lastDays<T>(rows: T[], days: number) {
  return rows.slice(Math.max(0, rows.length - days));
}

// ---------- the console frame (rail counts, watchdog line, band) ----------

export interface ConsoleFrame {
  navCounts: { "mission-control": number | null; people: number | null; releases: string | null };
  watch: { open: number; titles: string[] } | null;
  reconciliation: McReconciliation | null;
  generatedAt: string;
}

export function consoleFrame(snapshot: McSnapshot): ConsoleFrame {
  const incidentsOk = !snapshot.partial.includes("incidents");
  return {
    navCounts: {
      "mission-control": incidentsOk ? snapshot.incidents.length : null,
      people: snapshot.partial.includes("counts") ? null : snapshot.counts.people,
      releases: releasesView(snapshot).latestVersion,
    },
    watch: incidentsOk ? { open: snapshot.incidents.length, titles: snapshot.incidents.map((incident) => incident.title) } : null,
    reconciliation: snapshot.reconciliation ?? null,
    generatedAt: snapshot.counts.generatedAt,
  };
}
