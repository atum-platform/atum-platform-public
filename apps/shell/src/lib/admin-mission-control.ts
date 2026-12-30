import { MC_SYNAPSE_MAX_AGE_MS } from "@/lib/admin-mission-control-view";
import type { AdminRpcClient } from "@/lib/admin-dashboard";
import { adminMasReader } from "@/lib/admin-mas-auth";
import type {
  McCounts, McEvent, McFilter, McIncident, McPeoplePage, McPersonRow, McReconciliation, McReleaseSnapshot,
  McSection, McSnapshot, McSort, McSourceFreshness,
} from "@/lib/admin-mission-control-types";
import { MC_CURSOR_MAX_LENGTH } from "@/lib/admin-mission-control-view";
import type { AdminMasSource } from "@/lib/admin-people";
import { readMasDirectory, type MasDirectory } from "@/lib/admin-people-mas";

const filters: McFilter[] = ["all", "active_now", "failing", "new_today", "stuck", "spent_money", "paid_topup", "used_protons"];
const sorts: McSort[] = ["last_active", "joined", "turns_today", "protons", "name"];

export interface MissionControlQuery {
  filter: McFilter;
  search: string;
  sort: McSort;
  cursor: string | null;
  limit?: number;
}

export function parseMissionControlQuery(params: URLSearchParams): MissionControlQuery {
  const filter = params.get("filter") as McFilter;
  const sort = params.get("sort") as McSort;
  return {
    filter: filters.includes(filter) ? filter : "all",
    search: (params.get("search") ?? "").trim().slice(0, 100),
    sort: sorts.includes(sort) ? sort : "last_active",
    cursor: params.get("cursor"),
    limit: queryLimit(params.get("limit"), 100),
  };
}

export function queryLimit(value: string | null, max: number) {
  return value && /^\d{1,3}$/u.test(value) ? Math.max(1, Math.min(Number(value), max)) : 50;
}

function parseCursor(query: MissionControlQuery) {
  if (!query.cursor || query.cursor.length > MC_CURSOR_MAX_LENGTH) return null;
  try {
    const value: unknown = JSON.parse(query.cursor);
    if (!value || typeof value !== "object") return null;
    const cursor = value as { id?: unknown; value?: unknown; sort?: unknown; sort_name?: unknown };
    if (cursor.sort === query.sort && typeof cursor.id === "string" &&
      /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/iu.test(cursor.id) &&
      typeof cursor.value === "string" && /^-?\d{1,24}(?:\.\d{1,6})?$/u.test(cursor.value)) {
      const key = { id: cursor.id, value: cursor.value };
      if (query.sort !== "name") return key;
      if (typeof cursor.sort_name === "string") return { ...key, sort_name: cursor.sort_name };
    }
  } catch { /* A stale or malformed cursor restarts pagination. */ }
  return null;
}

interface RawPerson extends McPersonRow {
  identities: Record<string, string>;
}

interface RawPeoplePage extends McPeoplePage {
  rows: RawPerson[];
}

async function readReport<T>(client: AdminRpcClient, fn: string, args: Record<string, unknown> = {}): Promise<T | null> {
  try {
    const { data, error } = await client.schema("atum").rpc(fn, args);
    return error || data == null ? null : data as T;
  } catch {
    return null;
  }
}

// Share the in-flight bulk directory across dashboard polls and requests. Failed
// reads clear the entry so a later refresh heals.
let cachedDirectory: { issuer: string; expires: number; read: Promise<DirectoryObservation | null> } | undefined;

interface DirectoryObservation {
  directory: MasDirectory;
  asOf: string;
}

function directoryFor(mas: AdminMasSource | null): Promise<DirectoryObservation | null> {
  if (!mas) return Promise.resolve(null);
  if (cachedDirectory?.issuer === mas.issuer && cachedDirectory.expires > Date.now()) return cachedDirectory.read;
  const read = readMasDirectory(mas.read)
    .then((directory) => ({ directory, asOf: new Date().toISOString() }))
    .catch(() => {
      if (cachedDirectory?.read === read) cachedDirectory = undefined;
      return null;
    });
  cachedDirectory = { issuer: mas.issuer, expires: Date.now() + 60_000, read };
  return read;
}

export async function loadMissionControlPeople(
  client: AdminRpcClient, query: MissionControlQuery, mas: AdminMasSource | null = adminMasReader(),
): Promise<{ people: McPeoplePage | null; emailPartial: boolean; emailAsOf: string | null }> {
  const directoryRead = directoryFor(mas);
  const search = query.search.toLowerCase();
  const matches = search && mas ? [...(await directoryRead)?.directory.values() ?? []]
    .filter((entry) => entry.emails.some((email) => email.includes(search)))
    .map((entry) => entry.masUser) : [];
  const [page, directory] = await Promise.all([
    readReport<RawPeoplePage>(client, "admin_mc_people", {
      p_filter: query.filter,
      p_search: query.search,
      p_sort: query.sort,
      p_cursor: parseCursor(query),
      p_limit: query.limit ?? 50,
      p_mas_search: mas && matches.length ? { issuer: mas.issuer, subjects: matches } : null,
    }),
    directoryRead,
  ]);
  if (!page || !Array.isArray(page.rows)) return { people: null, emailPartial: !directory, emailAsOf: directory?.asOf ?? null };
  const rows = page.rows.map(({ identities, ...row }) => {
    const subject = mas ? identities?.[mas.issuer] : undefined;
    const email = subject ? directory?.directory.get(subject)?.emails[0] : undefined;
    return { ...row, email: email ?? row.email };
  });
  return { people: { ...page, rows }, emailPartial: !directory, emailAsOf: directory?.asOf ?? null };
}

export interface McTopupsIct {
  asOf: string;
  days: { day: string; paid_orders: number; paid_vnd: number }[];
}

export function loadMissionControlTopups(client: AdminRpcClient) {
  return readReport<McTopupsIct>(client, "admin_mc_topups_ict", { p_days: 30 });
}

export async function loadMissionControlActivity(client: AdminRpcClient, since: string | null = null, limit = 50) {
  const activity = await readReport<McEvent[]>(client, "admin_mc_activity", { p_since: since, p_limit: limit });
  return Array.isArray(activity) ? activity : null;
}

const cadenceMs = {
  counts: MC_SYNAPSE_MAX_AGE_MS,
  people: MC_SYNAPSE_MAX_AGE_MS,
  activity: MC_SYNAPSE_MAX_AGE_MS,
  incidents: 600_000,
  releases: 10_800_000,
  email: 120_000,
} satisfies Record<McSection, number>;

const sourceLabels = {
  counts: "Synapse, Atum receipts, people and wallet ledger",
  people: "Synapse, Atum receipts, people and wallet ledger",
  activity: "Synapse and Atum activity receipts",
  incidents: "Atum watchdog",
  releases: "Cloudflare edge request analytics",
  email: "MAS admin directory",
} satisfies Record<McSection, string>;

function freshness(
  source: string, observation: McSourceFreshness | undefined, maxAge: number, now: number,
): McSourceFreshness {
  const asOf = observation?.asOf ?? null;
  const time = asOf ? Date.parse(asOf) : NaN;
  if (!Number.isFinite(time) || time > now || observation?.status === "unavailable") {
    return { source, asOf: null, status: "unavailable" };
  }
  return {
    ...observation,
    source: observation?.source ?? source,
    asOf,
    status: now - time > maxAge || observation?.status === "stale" ? "stale" : "fresh",
  };
}

export async function loadMissionControl(
  client: AdminRpcClient, query: MissionControlQuery, mas: AdminMasSource | null = adminMasReader(),
): Promise<McSnapshot> {
  const [counts, { people, emailPartial, emailAsOf }, incidents, activity, sourceTimes, releaseData, reconciliation] = await Promise.all([
    readReport<McCounts>(client, "admin_mc_counts"),
    loadMissionControlPeople(client, query, mas),
    readReport<McIncident[]>(client, "admin_mc_incidents"),
    loadMissionControlActivity(client),
    readReport<Partial<Record<McSection, McSourceFreshness>>>(client, "admin_mc_freshness"),
    readReport<McReleaseSnapshot>(client, "admin_mc_release_snapshot"),
    readReport<McReconciliation>(client, "admin_mc_reconciliation_snapshot"),
  ]);
  const partial: string[] = [];
  if (!counts) partial.push("counts");
  if (!people) partial.push("people");
  if (!Array.isArray(incidents)) partial.push("incidents");
  if (!activity) partial.push("activity");
  if (people && emailPartial) partial.push("email");
  if (!releaseData?.freshness) partial.push("releases");

  const now = Date.now();
  const observed = {
    ...sourceTimes,
    email: emailAsOf ? { source: sourceLabels.email, asOf: emailAsOf, status: "fresh" as const } : undefined,
  };
  const sections = Object.fromEntries((Object.keys(cadenceMs) as McSection[]).map((key) => [
    key, freshness(sourceLabels[key], partial.includes(key) ? undefined : observed[key], cadenceMs[key], now),
  ])) as Record<McSection, McSourceFreshness>;
  const releases = releaseData?.freshness ? {
    ...releaseData,
    freshness: {
      ...(releaseData.freshness.firstLaunches ? {
        firstLaunches: freshness("Authenticated Mac first-launch flags", releaseData.freshness.firstLaunches, 86_400_000, now),
      } : {}),
      downloads: freshness(sourceLabels.releases, releaseData.freshness.downloads, cadenceMs.releases, now),
      installations: freshness("Authenticated Mac launches", releaseData.freshness.installations, 86_400_000, now),
      crashFree: freshness("Sentry release health sessions", releaseData.freshness.crashFree, cadenceMs.releases, now),
    },
  } : null;

  return {
    counts: counts ?? {
      activeNow: 0, activeToday: 0, newToday: 0, turnsToday: 0,
      failedToday: 0, paidToday: 0, people: 0, generatedAt: new Date(now).toISOString(),
    },
    people: people ?? {
      rows: [], total: 0, nextCursor: null,
      filterCounts: { all: 0, active_now: 0, failing: 0, new_today: 0, stuck: 0, spent_money: 0 },
    },
    incidents: Array.isArray(incidents) ? incidents : [],
    activity: activity ?? [],
    releases,
    reconciliation,
    freshness: sections,
    partial,
  };
}
