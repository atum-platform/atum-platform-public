// Loader, merge and filters for the owner console's people pages (/admin/people and
// /admin/people/[id]); owner ruling 2026-11-10 lifted 0311's "no emails" rule for this console.
//
// The database half is two read-only security-definer reports (migration 0435). The MAS half
// is each account's email, MAS username, status and sign-in method, from one bulk MAS read per
// cache period (admin-people-mas.ts); the per-person page adds that one person's sessions.
// Either half failing degrades to "unavailable" for that half only; error text is never shown.
// Results are cached for 60 s per server instance, like the dashboard.

import type { AdminRpcClient } from "./admin-dashboard";
import {
  readMasDirectory,
  readMasPerson,
  type MasAdminRead,
  type MasDirectoryEntry,
  type MasSession,
} from "./admin-people-mas";

export const ADMIN_PEOPLE_TTL_MS = 60_000;
export const ADMIN_PEOPLE_PAGE_SIZE = 50;
export const ADMIN_PERSON_EVENTS_PAGE = 50;
export const ADMIN_TIME_ZONE = "Asia/Ho_Chi_Minh";

export type CloudState = "trial" | "paid" | "trial_expired" | "none";

export interface AdminPersonFacts {
  id: string;
  state: string;
  signed_up_at: string;
  issuer: string | null;
  mas_user: string | null;
  matrix_user: string | null;
  handle: string | null;
  display_name: string | null;
  verification: string | null;
  google_email: string | null;
  google_state: string | null;
  assistants: { active: number; total: number; list: { id: string; name: string; status: string; is_default: boolean }[] };
  cloud: { agents: number; state: CloudState; reason: string | null; trial_ends_at: string | null; paid_through: string | null };
  protons: { unit: "micro_proton"; available: number; held: number };
  last_active_at: string | null;
  turns_7d: number;
  messages_7d: number;
  turns_30d: number;
  messages_30d: number;
  companies: { count: number; list: { id: string; name: string; role: string }[] };
}

export interface PeopleReport {
  generated_at: string;
  time_zone: string;
  totals: { people: number; signups_today: number; signups_7d: number; signups_30d: number; active_today: number; active_7d: number };
  truncated: boolean;
  people: AdminPersonFacts[];
}

export type MasState = "ok" | "unavailable" | "not_configured";

export interface AdminPersonRow extends AdminPersonFacts {
  /** The MAS account email (first of its addresses), else the pinned Google account email. */
  email: string | null;
  emailSource: "mas" | "google" | null;
  emails: string[];
  signIn: string[];
  masStatus: MasDirectoryEntry["status"];
  masUsername: string | null;
}

export interface AdminPeopleDirectory {
  generatedAt: string;
  ok: boolean;
  mas: MasState;
  totals: PeopleReport["totals"] | null;
  truncated: boolean;
  rows: AdminPersonRow[];
}

export interface AdminMasSource {
  issuer: string;
  read: MasAdminRead;
  clientLabels: Readonly<Record<string, string>>;
}

export interface PersonEvent {
  at: string;
  key: string;
  kind: string;
  summary: string;
  assistant?: string;
  model?: string;
  provider_model?: string;
  outcome?: string;
  duration_seconds?: number;
  charged_micro_protons?: number;
  amount_micro_protons?: number;
  amount_vnd?: number;
  place?: string;
}

export interface PersonDetailReport {
  generated_at: string;
  time_zone: string;
  profile: AdminPersonFacts;
  assistants: { id: string; name: string; status: string; is_default: boolean; created_at: string; agent?: string;
    model?: string; effort?: string; home?: string; cloud?: string; turns_30d: number }[];
  companies: { id: string; name: string | null; role: string; state: string; invited_at: string; joined_at: string | null; retired: boolean }[];
  devices: { id: string; name: string; platform: string | null; os_version: string | null; state: string;
    added_at: string; revoked_at: string | null; connected: boolean | null }[];
  days: { day: string; turns: number; messages: number }[];
  events: PersonEvent[];
  next: { before_at: string; before_key: string } | null;
}

export type AdminPersonDetail =
  | { ok: true; generatedAt: string; person: AdminPersonRow; detail: PersonDetailReport; mas: MasState; sessions: MasSession[] | null }
  | { ok: false; reason: "not_found" | "unavailable" };

export interface PersonCursor { before_at: string; before_key: string }

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;

async function rpc<T>(client: AdminRpcClient, fn: string, args: Record<string, unknown>): Promise<T | null> {
  try {
    const { data, error } = await client.schema("atum").rpc(fn, args);
    return error || data === undefined ? null : (data as T | null);
  } catch {
    return null;
  }
}

/** One person's console row: database facts plus their MAS account, matched only on the same issuer. */
export function mergePerson(facts: AdminPersonFacts, entry: MasDirectoryEntry | undefined): AdminPersonRow {
  const emails = entry?.emails ?? [];
  const email = emails[0] ?? facts.google_email ?? null;
  return {
    ...facts,
    email,
    emailSource: emails[0] ? "mas" : facts.google_email ? "google" : null,
    emails,
    signIn: entry?.signIn ?? [],
    masStatus: entry?.status ?? null,
    masUsername: entry?.username ?? null,
  };
}

function masEntry(directory: ReadonlyMap<string, MasDirectoryEntry> | null, issuer: string | undefined, facts: AdminPersonFacts) {
  return directory && facts.mas_user && facts.issuer === issuer ? directory.get(facts.mas_user) : undefined;
}

let peopleCache: { at: number; value: AdminPeopleDirectory } | null = null;
const personCache = new Map<string, { at: number; value: AdminPersonDetail }>();
const PERSON_CACHE_MAX = 64;

export function resetAdminPeopleCache() {
  peopleCache = null;
  personCache.clear();
}

export async function loadAdminPeople(
  client: AdminRpcClient,
  mas: AdminMasSource | null,
  options: { now?: () => number; ttlMs?: number } = {},
): Promise<AdminPeopleDirectory> {
  const now = options.now ?? Date.now;
  const ttlMs = options.ttlMs ?? ADMIN_PEOPLE_TTL_MS;
  const hit = peopleCache;
  if (hit && now() - hit.at < ttlMs) return hit.value;

  const [report, directory] = await Promise.all([
    rpc<PeopleReport>(client, "admin_report_people", { p_limit: 5000 }),
    mas ? readMasDirectory(mas.read).catch(() => null) : Promise.resolve(null),
  ]);
  const masState: MasState = !mas ? "not_configured" : directory ? "ok" : "unavailable";
  const value: AdminPeopleDirectory = {
    generatedAt: new Date(now()).toISOString(),
    ok: report !== null && Array.isArray(report.people),
    mas: masState,
    totals: report?.totals ?? null,
    truncated: report?.truncated === true,
    rows: report && Array.isArray(report.people)
      ? report.people.map((facts) => mergePerson(facts, masEntry(directory, mas?.issuer, facts)))
      : [],
  };
  // A partial result is shown but not remembered, so a transient failure heals on refresh.
  peopleCache = value.ok && masState !== "unavailable" ? { at: now(), value } : null;
  return value;
}

/** A cursor from the query string, or null when absent or malformed (then the first page). */
export function parsePersonCursor(params: Record<string, string | string[] | undefined>): PersonCursor | null {
  const at = first(params.before_at), key = first(params.before_key);
  if (!at || !key || at.length > 40 || !Number.isFinite(Date.parse(at))) return null;
  if (key.length > 200 || !/^[a-z_]+:[0-9a-z:-]+$/u.test(key)) return null;
  return { before_at: at, before_key: key };
}

export async function loadAdminPerson(
  client: AdminRpcClient,
  id: string,
  mas: AdminMasSource | null,
  cursor: PersonCursor | null = null,
  options: { now?: () => number; ttlMs?: number } = {},
): Promise<AdminPersonDetail> {
  if (!UUID.test(id)) return { ok: false, reason: "not_found" };
  const now = options.now ?? Date.now;
  const ttlMs = options.ttlMs ?? ADMIN_PEOPLE_TTL_MS;
  const key = `${id}|${cursor?.before_at ?? ""}|${cursor?.before_key ?? ""}`;
  const hit = personCache.get(key);
  if (hit && now() - hit.at < ttlMs) return hit.value;

  let detail: PersonDetailReport | null;
  try {
    const { data, error } = await client.schema("atum").rpc("admin_user_detail", {
      p_principal: id, p_limit: ADMIN_PERSON_EVENTS_PAGE,
      p_before_at: cursor?.before_at ?? null, p_before_key: cursor?.before_key ?? null,
    });
    if (error) return { ok: false, reason: "unavailable" };
    detail = (data ?? null) as PersonDetailReport | null;
  } catch {
    return { ok: false, reason: "unavailable" };
  }
  if (!detail || !detail.profile) return { ok: false, reason: "not_found" };

  const facts = detail.profile;
  let masState: MasState = mas ? "ok" : "not_configured";
  let entry: MasDirectoryEntry | undefined;
  let sessions: MasSession[] | null = null;
  if (mas && facts.mas_user && facts.issuer === mas.issuer) {
    const read = await readMasPerson(mas.read, facts.mas_user, mas.clientLabels).catch(() => null);
    if (read) { entry = read.entry; sessions = read.sessions; } else masState = "unavailable";
  }
  const value: AdminPersonDetail = {
    ok: true, generatedAt: new Date(now()).toISOString(), person: mergePerson(facts, entry), detail, mas: masState, sessions,
  };
  if (masState !== "unavailable") {
    if (personCache.size >= PERSON_CACHE_MAX) personCache.delete(personCache.keys().next().value!);
    personCache.set(key, { at: now(), value });
  }
  return value;
}

// ── Filters ─────────────────────────────────────────────────────────────────────────────────

export interface PeopleFilters {
  q: string;
  from: string | null;
  to: string | null;
  cloud: "any" | "yes" | "no";
  active: "any" | "7d" | "idle";
  page: number;
}

const DAY = /^\d{4}-\d{2}-\d{2}$/u;

function first(value: string | string[] | undefined) {
  return Array.isArray(value) ? value[0] : value;
}

function oneOf<T extends string>(value: string | undefined, allowed: readonly T[], fallback: T): T {
  return allowed.includes(value as T) ? (value as T) : fallback;
}

export function parsePeopleFilters(params: Record<string, string | string[] | undefined>): PeopleFilters {
  const day = (value: string | undefined) => (value && DAY.test(value) && Number.isFinite(Date.parse(value)) ? value : null);
  const page = Number.parseInt(first(params.page) ?? "1", 10);
  return {
    q: (first(params.q) ?? "").trim().slice(0, 120),
    from: day(first(params.from)),
    to: day(first(params.to)),
    cloud: oneOf(first(params.cloud), ["any", "yes", "no"] as const, "any"),
    active: oneOf(first(params.active), ["any", "7d", "idle"] as const, "any"),
    page: Number.isSafeInteger(page) && page >= 1 && page <= 1000 ? page : 1,
  };
}

/** The ?query for the directory with these filters (defaults left out). */
export function peopleQuery(filters: PeopleFilters, overrides: Partial<PeopleFilters> = {}) {
  const merged = { ...filters, ...overrides };
  const query = new URLSearchParams();
  if (merged.q) query.set("q", merged.q);
  if (merged.from) query.set("from", merged.from);
  if (merged.to) query.set("to", merged.to);
  if (merged.cloud !== "any") query.set("cloud", merged.cloud);
  if (merged.active !== "any") query.set("active", merged.active);
  if (merged.page > 1) query.set("page", String(merged.page));
  const text = query.toString();
  return text ? `?${text}` : "";
}

const fold = (value: string) => value.normalize("NFD").replace(/\p{M}/gu, "").replace(/đ/gu, "d").replace(/Đ/gu, "D").toLowerCase();

/** The person's sign-up day in the owner's time zone, "YYYY-MM-DD". */
export function localDay(iso: string, timeZone = ADMIN_TIME_ZONE) {
  return new Intl.DateTimeFormat("en-CA", { timeZone, year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date(iso));
}

export function filterPeople(rows: readonly AdminPersonRow[], filters: PeopleFilters): AdminPersonRow[] {
  const needle = fold(filters.q.replace(/^@/u, ""));
  return rows.filter((row) => {
    if (needle) {
      const haystack = [row.display_name, row.handle, row.email, ...row.emails, row.google_email, row.matrix_user,
        row.masUsername, row.id, ...row.assistants.list.map((a) => a.name), ...row.companies.list.map((c) => c.name)]
        .filter((value): value is string => typeof value === "string")
        .map(fold);
      if (!haystack.some((value) => value.includes(needle))) return false;
    }
    const day = localDay(row.signed_up_at);
    if (filters.from && day < filters.from) return false;
    if (filters.to && day > filters.to) return false;
    if (filters.cloud === "yes" && row.cloud.agents === 0) return false;
    if (filters.cloud === "no" && row.cloud.agents > 0) return false;
    const active = row.turns_7d + row.messages_7d > 0;
    if (filters.active === "7d" && !active) return false;
    if (filters.active === "idle" && active) return false;
    return true;
  });
}

// ── Formatting ──────────────────────────────────────────────────────────────────────────────

const localFormat = new Intl.DateTimeFormat("en-GB", {
  timeZone: ADMIN_TIME_ZONE, day: "2-digit", month: "short", year: "numeric", hour: "2-digit", minute: "2-digit", hourCycle: "h23",
});
const localTimeFormat = new Intl.DateTimeFormat("en-GB", { timeZone: ADMIN_TIME_ZONE, hour: "2-digit", minute: "2-digit", hourCycle: "h23" });
const localDayFormat = new Intl.DateTimeFormat("en-GB", { timeZone: ADMIN_TIME_ZONE, weekday: "short", day: "2-digit", month: "short", year: "numeric" });

/** "10 Nov 2026, 14:20" in Asia/Ho_Chi_Minh. */
export function formatLocal(iso: string) {
  return localFormat.format(new Date(iso));
}

export function formatLocalTime(iso: string) {
  return localTimeFormat.format(new Date(iso));
}

export function formatLocalDay(iso: string) {
  return localDayFormat.format(new Date(iso));
}

/** "2026-11-10 07:20:31 UTC", for hover titles. */
export function formatUtc(iso: string) {
  return `${new Date(iso).toISOString().replace("T", " ").slice(0, 19)} UTC`;
}

export function relativeTime(iso: string, now: number) {
  const seconds = Math.max(0, Math.round((now - Date.parse(iso)) / 1000));
  if (seconds < 60) return "just now";
  const minutes = Math.round(seconds / 60);
  if (minutes < 60) return `${minutes} min ago`;
  const hours = Math.round(minutes / 60);
  if (hours < 48) return `${hours} h ago`;
  const days = Math.round(hours / 24);
  return days < 60 ? `${days} d ago` : `${Math.round(days / 30)} mo ago`;
}

const protonFormat = new Intl.NumberFormat("en-GB", { maximumFractionDigits: 2 });

/** Whole Protons from micro-Protons ("95,000"; small amounts keep two decimals). */
export function formatProtons(micro: number) {
  const protons = micro / 1_000_000;
  return protonFormat.format(Math.abs(protons) >= 100 ? Math.trunc(protons) : protons);
}
