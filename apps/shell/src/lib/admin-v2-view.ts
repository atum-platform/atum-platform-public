// Pure helpers for the owner console v2: freshness, formatting and the console
// navigation table. No React here so server pages, client views and tests share it.
import type { McFilter, McReconciliation, McSourceFreshness } from "@/lib/admin-mission-control-types";
import type { LiveStatus } from "@/components/admin-v2/shell";
import { MC_FILTERS } from "@/lib/admin-mission-control-view";

export type AdminPageKey = "mission-control" | "people" | "releases" | "money" | "system";
export type PeopleTab = "directory" | "funnel" | "reports";

export interface AdminNavEntry {
  key: AdminPageKey;
  label: string;
  href: string;
  icon: "pulse" | "people" | "box" | "coins" | "server";
}

export const ADMIN_PAGES: AdminNavEntry[] = [
  { key: "mission-control", label: "Mission control", href: "/admin/mission-control", icon: "pulse" },
  { key: "people", label: "People", href: "/admin/people", icon: "people" },
  { key: "releases", label: "Releases", href: "/admin/releases", icon: "box" },
  { key: "money", label: "Money", href: "/admin/money", icon: "coins" },
  { key: "system", label: "System", href: "/admin/system", icon: "server" },
];

export const PEOPLE_TABS: { key: PeopleTab; label: string }[] = [
  { key: "directory", label: "Directory" },
  { key: "funnel", label: "Sign-up funnel" },
  { key: "reports", label: "Reports" },
];

export const peopleTabHref = (tab: PeopleTab) => (tab === "directory" ? "/admin/people" : `/admin/people?tab=${tab}`);

export function parsePeopleTab(value: string | string[] | undefined): PeopleTab {
  const tab = Array.isArray(value) ? value[0] : value;
  return PEOPLE_TABS.some((t) => t.key === tab) ? (tab as PeopleTab) : "directory";
}

// ---------- freshness ----------

/** What every tile and section shows: as-of time, exact source, stale flag. */
export interface Freshness {
  asOf: string | null;
  source: string;
  stale: boolean;
  /** The loader could not read the source at all (status "unavailable"). */
  unavailable: boolean;
  staleReason: string | null;
  coverageFrom: string | null;
  sampled: boolean;
}

export function missionControlStatus(at: string, source: McSourceFreshness["status"] | undefined, failed: boolean): LiveStatus {
  if (failed) return { kind: "stale", at, note: "the latest refresh failed" };
  if (source === "unavailable") return { kind: "stale", at, note: "activity source not reporting" };
  if (source === "stale") return { kind: "stale", at, note: "activity source delayed" };
  return { kind: "live", at };
}

/** Map the loader's per-section freshness; fall back to the legacy RPC and render time. */
export function freshness(meta: McSourceFreshness | undefined | null, fallback: { asOf: string | null; source: string }, extra: { sampled?: boolean } = {}): Freshness {
  return {
    asOf: meta ? meta.asOf : fallback.asOf,
    source: meta?.source || fallback.source,
    stale: meta?.status === "stale",
    unavailable: meta?.status === "unavailable",
    staleReason: null,
    coverageFrom: meta?.coverageSince ?? null,
    sampled: extra.sampled === true,
  };
}

/**
 * The client also marks a section stale when its own refreshes have been failing:
 * the numbers on screen are older than `maxAgeMs` even though the loader said fresh.
 */
export function withClientAge(value: Freshness, now: number, maxAgeMs: number): Freshness {
  if (value.stale || !value.asOf) return value;
  const age = now - Date.parse(value.asOf);
  if (!Number.isFinite(age) || age <= maxAgeMs) return value;
  return { ...value, stale: true, staleReason: "refresh is failing; numbers on screen are old" };
}

export function relativeAge(iso: string, now: number) {
  const seconds = Math.max(0, Math.round((now - Date.parse(iso)) / 1000));
  if (!Number.isFinite(seconds)) return "unknown";
  if (seconds < 45) return "just now";
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `${minutes} min ago`;
  const hours = Math.round(minutes / 60);
  if (hours < 48) return `${hours} h ago`;
  return `${Math.round(hours / 24)} days ago`;
}

export function asOfLabel(value: Freshness, now: number) {
  if (!value.asOf) return "as of unknown";
  return `as of ${relativeAge(value.asOf, now)}`;
}

// ---------- reconciliation ("Data checks") ----------

export interface DataChecksSummary {
  tone: "ok" | "warn" | "unknown";
  label: string;
  title: string;
}

export function summariseChecks(reconciliation: McReconciliation | null | undefined, now: number): DataChecksSummary {
  if (!reconciliation || reconciliation.metrics.length === 0) {
    return { tone: "unknown", label: "Data checks not run yet", title: "No reconciliation result from the loader yet." };
  }
  const independent = reconciliation.metrics.filter((check) => check.classification === "independent");
  const title = reconciliation.metrics.map((check) =>
    (check.ok ? "✓" : "✗") + " " + check.name + " (" + check.classification + ")"
  ).join("\n");
  const oldest = Math.min(...independent.map((check) => Date.parse(check.checkedAt)));
  if (!Number.isFinite(oldest) || now - oldest > 15 * 60_000) {
    return { tone: "warn", label: "Data checks not running", title };
  }
  const failed = independent.filter((check) => !check.ok);
  if (failed.length === 0) {
    const when = relativeAge(new Date(oldest).toISOString(), now);
    return { tone: "ok", label: "Checks matched " + when, title };
  }
  const first = failed[0]!.name;
  const label = failed.length === 1
    ? "1 independent check mismatched · " + first
    : failed.length + " independent checks mismatched · " + first + " +" + (failed.length - 1);
  return { tone: "warn", label, title };
}

// ---------- numbers ----------

const whole = new Intl.NumberFormat("en-GB");
const oneDecimal = new Intl.NumberFormat("en-GB", { maximumFractionDigits: 1 });
const twoDecimals = new Intl.NumberFormat("en-GB", { minimumFractionDigits: 2, maximumFractionDigits: 2 });

export const MINUS = "−";

/** 1,284 · negative numbers use a real minus sign. */
export function fmtInt(value: number) {
  const text = whole.format(Math.round(Math.abs(value)));
  return value < 0 ? `${MINUS}${text}` : text;
}

/** Compact value + unit for big money/Proton numbers: { value: "14.2", unit: "M" }. */
export function compact(value: number): { value: string; unit: string } {
  const abs = Math.abs(value);
  const sign = value < 0 ? MINUS : "";
  if (abs >= 1e9) return { value: sign + oneDecimal.format(abs / 1e9), unit: "B" };
  if (abs >= 1e6) return { value: sign + oneDecimal.format(abs / 1e6), unit: "M" };
  if (abs >= 1e5) return { value: sign + whole.format(Math.round(abs / 1e3)), unit: "K" };
  return { value: fmtInt(value), unit: "" };
}

export function fmtPct(value: number, digits: 0 | 1 | 2 = 0) {
  if (digits === 2) return `${twoDecimals.format(value)}%`;
  return `${digits === 1 ? oneDecimal.format(value) : whole.format(Math.round(value))}%`;
}

export function fmtVnd(value: number) {
  return `${fmtInt(value)} ₫`;
}

/** "+18%" / "−5%" against a previous period; null when there is no comparable previous value. */
export function deltaPct(value: number, previous: number | null | undefined): { text: string; down: boolean } | null {
  if (previous === null || previous === undefined || previous <= 0) return null;
  const change = ((value - previous) / previous) * 100;
  const rounded = Math.round(change);
  if (rounded === 0) return { text: "±0%", down: false };
  return { text: `${rounded > 0 ? "+" : MINUS}${Math.abs(rounded)}%`, down: rounded < 0 };
}

export function fmtSeconds(value: number | null | undefined) {
  if (value === null || value === undefined) return null;
  return value < 10 ? `${oneDecimal.format(value)} s` : `${whole.format(Math.round(value))} s`;
}

/** Short axis label for an ISO day: "17 Nov". */
export function dayAxis(day: string) {
  const date = new Date(`${day.slice(0, 10)}T00:00:00Z`);
  if (Number.isNaN(date.getTime())) return day;
  return new Intl.DateTimeFormat("en-GB", { day: "numeric", month: "short", timeZone: "UTC" }).format(date);
}

// ---------- people filters ----------

const SPENT_MONEY = { key: "spent_money" as const, label: "Spent money" };

/**
 * The v2 loader splits "Spent money" into a paid top-up filter and a Proton-use filter
 * (DATA.md: promo burn is not money). An older loader only counts "spent_money".
 */
export function visibleFilters(counts: Partial<Record<McFilter, number>>): { key: McFilter; label: string }[] {
  const split = counts.paid_topup !== undefined || counts.used_protons !== undefined;
  return split ? MC_FILTERS : [...MC_FILTERS.filter((f) => f.key !== "paid_topup" && f.key !== "used_protons"), SPENT_MONEY];
}
