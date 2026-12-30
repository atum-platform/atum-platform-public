// Mission Control data contract (owner 2026-11-30). Shared by the data lane
// (SQL functions + loader) and the page lane (UI). Change only together.
//
// Privacy: owner-only admin. Email is shown (owner decision). Never message
// content, prompts, replies, or raw provider error bodies: failures carry a
// stable code plus a short human label.

export type McSurface = "mac" | "phone" | "work" | "web";
export type McAssistantStatus = "up" | "restarting" | "down" | "unknown";
export type McOnboardingStep = "signed_up" | "handle" | "first_answer" | "google" | "topped_up";
export type McFilter = "all" | "active_now" | "failing" | "new_today" | "stuck" | "spent_money" | "paid_topup" | "used_protons";
export type McSort = "last_active" | "joined" | "turns_today" | "protons" | "name";

export interface McCounts {
  activeNow: number;     // qualifying activity in the last 5 min
  activeToday: number;   // since local (Asia/Ho_Chi_Minh) midnight
  newToday: number;
  turnsToday: number;    // deduplicated published answers
  failedToday: number;
  paidToday: number;     // paid top-up orders
  people: number;
  activeBySurface?: Partial<Record<McSurface, number>>;
  protonsUsed7d?: McProtonUsage;
  generatedAt: string;   // ISO
}

export interface McAssistant {
  id: string;
  name: string;
  status: McAssistantStatus; // "unknown" until the S2 heartbeat exists
}

export interface McApp {
  slug: string;
  name: string;
  turns7d: number;
}

export interface McPersonRow {
  userId: string;
  name: string | null;
  handle: string | null;          // null = no handle yet
  email: string | null;
  joinedAt: string;
  lastActiveAt: string | null;
  activeNow: boolean;
  surface: McSurface | null;      // latest identifiable app observation
  surfaceAt?: string | null;
  surfaceSource?: string | null;
  assistants: McAssistant[];
  turnsToday: number;
  lastFailure: { at: string; code: string; label: string } | null;
  protons: { balance: number; spent7d: number; used7d?: McProtonUsage }; // Proton units, converted once in SQL
  onboarding: McOnboardingStep;
  stuck: boolean;
  googleConnected: boolean;
  apps: McApp[];
}

export interface McPeoplePage {
  rows: McPersonRow[];
  total: number;                  // for the current filter + search
  filterCounts: Record<Exclude<McFilter, "paid_topup" | "used_protons">, number> & Partial<Record<"paid_topup" | "used_protons", number>>;
  nextCursor: string | null;
}

export type McEventKind =
  | "signed_up" | "picked_handle" | "first_answer" | "turn_failed"
  | "topup_paid" | "topup_pending" | "topup_not_credited"
  | "app_opened" | "google_connected" | "google_expired"
  | "mac_connected" | "assistant_moved" | "assistant_restarted";

export interface McEvent {
  id: string;
  at: string;
  kind: McEventKind;
  userId: string | null;
  personName: string | null;
  detail: string;                 // short label, never content
  problem: boolean;
  money: boolean;
  app?: { slug: string; name: string }; // app_opened only
}

export type McIncidentLevel = "P1" | "P2";
export interface McIncident {
  id: string;
  level: McIncidentLevel;
  title: string;
  detail: string;
  openedAt: string;
  userId: string | null;
  kind: "turn_failures" | "signup_stall" | "app_failure_rate" | "topup_not_credited" | "assistant_crashloop" | "dashboard_mismatch";
}

export interface McProtonUsage {
  total: number;
  paid: number;
  promo: number;
  earned: number;
}

export type McSection = "counts" | "people" | "activity" | "incidents" | "releases" | "email";
export type McSourceStatus = "fresh" | "stale" | "unavailable";

export interface McSourceFreshness {
  asOf: string | null;
  source: string;
  status: McSourceStatus;
  coverageSince?: string | null;
}

export interface McReleaseSnapshot {
  dmgFetches7d: number | null;
  dmgFetchesPrevious7d?: number | null;
  dmgRangeRequests7d: number | null;
  latestStableVersion?: string | null;
  firstLaunches7d: number | null;
  firstLaunchesPrevious7d?: number | null;
  activeInstalls7d: number | null;
  adoption: { version: string; count: number; eligible: number } | null;
  dailyFetches: { day: string; fetches: number; rangeRequests: number; estimated: boolean }[];
  dailyFirstLaunches?: { day: string; count: number }[];
  dailyActiveInstalls?: { day: string; version: string; count: number }[];
  versions: {
    version: string;
    platform: "mac";
    dmgFetches7d: number | null;
    firstLaunches7d: number | null;
    activeInstalls7d: number | null;
    crashFreeSessionRate: number | null; // fraction from 0 to 1
  }[];
  freshness: { downloads: McSourceFreshness; installations: McSourceFreshness; firstLaunches?: McSourceFreshness; crashFree: McSourceFreshness };
}

export interface McReconciliationMetric {
  name: string;
  checkedAt: string;
  computed: number;
  independent: number;
  classification: "independent" | "consistency";
  tolerance: number;
  ok: boolean;
}

export interface McReconciliation {
  checkedAt: string;
  metrics: McReconciliationMetric[];
}

export interface McSnapshot {
  counts: McCounts;
  incidents: McIncident[];
  people: McPeoplePage;
  activity: McEvent[];            // newest first, max 50
  freshness?: Record<McSection, McSourceFreshness>;
  releases?: McReleaseSnapshot | null;
  reconciliation?: McReconciliation | null;
  partial: string[];              // section names that failed to load
}
