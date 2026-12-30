// Pure helpers for the Mission Control page: query parsing, labels and formatting.
// Shared by the server page (initial query from the URL) and the live client view.
import type {
  McAssistantStatus, McEventKind, McFilter, McOnboardingStep, McSort, McSurface,
} from "@/lib/admin-mission-control-types";

export const MC_TIME_ZONE = "Asia/Ho_Chi_Minh";
export const MC_ACTIVITY_POLL_MS = 15_000;
export const MC_SNAPSHOT_POLL_MS = 60_000;
const MC_SYNAPSE_COLLECTOR_MS = 60_000;
const MC_ACTIVITY_MARGIN_MS = 60_000;
export const MC_SYNAPSE_MAX_AGE_MS = MC_SYNAPSE_COLLECTOR_MS + MC_SNAPSHOT_POLL_MS + MC_ACTIVITY_MARGIN_MS;

export const MC_FAILURE_SCOPE = "App + legacy failures · native not measured";

export interface McQuery {
  filter: McFilter;
  search: string;
  sort: McSort;
  cursor: string | null;
}

export const MC_FILTERS: { key: McFilter; label: string }[] = [
  { key: "all", label: "All" },
  { key: "active_now", label: "Recently active" },
  { key: "failing", label: "Failing" },
  { key: "new_today", label: "New today" },
  { key: "stuck", label: "Stuck" },
  { key: "paid_topup", label: "Paid top-up" },
  { key: "used_protons", label: "Used Protons" },
];

export const MC_SORTS: McSort[] = ["last_active", "joined", "turns_today", "protons", "name"];

const MAX_SEARCH = 100;
export const MC_CURSOR_MAX_LENGTH = 2_048;

function first(value: string | string[] | undefined) {
  return Array.isArray(value) ? value[0] : value;
}

export function parseMcQuery(params: Record<string, string | string[] | undefined>): McQuery {
  const filter = first(params.filter);
  const sort = first(params.sort);
  const cursor = first(params.cursor);
  return {
    filter: (filter === "spent_money" || MC_FILTERS.some((f) => f.key === filter)) ? (filter as McFilter) : "all",
    sort: MC_SORTS.includes(sort as McSort) ? (sort as McSort) : "last_active",
    search: (first(params.search) ?? "").trim().slice(0, MAX_SEARCH),
    cursor: cursor && cursor.length <= MC_CURSOR_MAX_LENGTH ? cursor : null,
  };
}

/** Query string for the URL and the API routes; defaults are left out so links stay short. */
export function mcQueryString(query: Partial<McQuery>) {
  const params = new URLSearchParams();
  if (query.filter && query.filter !== "all") params.set("filter", query.filter);
  if (query.search) params.set("search", query.search);
  if (query.sort && query.sort !== "last_active") params.set("sort", query.sort);
  if (query.cursor) params.set("cursor", query.cursor);
  const text = params.toString();
  return text ? `?${text}` : "";
}

const number = new Intl.NumberFormat("en-GB");
export const fmtCount = (value: number) => number.format(value);

const clockFormat = new Intl.DateTimeFormat("en-GB", { timeZone: MC_TIME_ZONE, hour: "2-digit", minute: "2-digit", hourCycle: "h23" });
const dayFormat = new Intl.DateTimeFormat("en-GB", { timeZone: MC_TIME_ZONE, day: "numeric", month: "short" });
const localDay = new Intl.DateTimeFormat("en-CA", { timeZone: MC_TIME_ZONE, year: "numeric", month: "2-digit", day: "2-digit" });

/** "14:02", Ho Chi Minh City time. */
export const clock = (iso: string) => clockFormat.format(new Date(iso));
/** "18 Nov". */
export const dayLabel = (iso: string) => dayFormat.format(new Date(iso));
export const sameLocalDay = (iso: string, now: number) => localDay.format(new Date(iso)) === localDay.format(new Date(now));

export function relative(iso: string, now: number) {
  const seconds = Math.max(0, Math.round((now - Date.parse(iso)) / 1000));
  if (seconds < 60) return "just now";
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `${minutes} min ago`;
  const hours = Math.round(minutes / 60);
  if (hours < 48) return `${hours} h ago`;
  return `${Math.round(hours / 24)} days ago`;
}

/** Today: the clock time; earlier: the day. */
export const whenShort = (iso: string, now: number) => (sameLocalDay(iso, now) ? clock(iso) : dayLabel(iso));

export const SURFACE_LABELS: Record<McSurface, string> = { mac: "Mac", phone: "Phone", work: "Work", web: "Web" };

export const ASSISTANT_STATUS: Record<McAssistantStatus, { label: string; dot: string | null }> = {
  up: { label: "up", dot: "bg-online" },
  restarting: { label: "restarting", dot: "bg-progress" },
  down: { label: "down", dot: "bg-danger" },
  unknown: { label: "status —", dot: null },
};

export const ONBOARDING_STEPS: { key: McOnboardingStep; label: string }[] = [
  { key: "signed_up", label: "Signed up" },
  { key: "handle", label: "Handle" },
  { key: "first_answer", label: "First answer" },
  { key: "google", label: "Google" },
  { key: "topped_up", label: "Top-up" },
];

export const EVENT_LABELS: Record<McEventKind, string> = {
  signed_up: "signed up",
  picked_handle: "picked a handle",
  first_answer: "got a first answer",
  turn_failed: "turn failed",
  topup_paid: "topped up",
  topup_pending: "started a top-up",
  topup_not_credited: "top-up not credited",
  app_opened: "opened an app",
  google_connected: "connected Google",
  google_expired: "Google connection expired",
  mac_connected: "connected a Mac",
  assistant_moved: "assistant moved",
  assistant_restarted: "assistant restarted",
};

export function initials(text: string | null | undefined) {
  const words = (text ?? "").replace(/^@/, "").trim().split(/[\s._-]+/u).filter(Boolean);
  const letters = words.map((word) => Array.from(word)[0] ?? "").join("").slice(0, 2).toUpperCase();
  return letters || "·";
}
