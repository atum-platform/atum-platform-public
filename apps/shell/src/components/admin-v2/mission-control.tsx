"use client";

// Live owner views: Mission control (snapshot every 60 s, activity every 15 s) and the
// People directory (first page every 60 s). Polling pauses while the tab is hidden.
// Never renders message content.
import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { ActivityStream, PeopleTable, Watchdog } from "@/components/admin-v2/blocks";
import { Icon } from "@/components/admin-v2/icons";
import { AsOf, KpiRow, KpiTile, PartialNotice, Seg, SourceNote, StatStrip, useNow } from "@/components/admin-v2/primitives";
import { useBandUpdate } from "@/components/admin-v2/shell";
import { useVisiblePoll } from "@/components/use-visible-poll";
import { mcFreshness, releasesView, type V2Snapshot } from "@/lib/admin-v2-adapter";
import type { McEvent, McPeoplePage, McPersonRow, McSurface } from "@/lib/admin-mission-control-types";
import {
  MC_ACTIVITY_POLL_MS, MC_FAILURE_SCOPE, MC_SNAPSHOT_POLL_MS, MC_SYNAPSE_MAX_AGE_MS, clock, mcQueryString, type McQuery,
} from "@/lib/admin-mission-control-view";
import { compact, deltaPct, fmtInt, missionControlStatus, visibleFilters, withClientAge, type Freshness } from "@/lib/admin-v2-view";

export interface McFetchers {
  snapshot(query: McQuery): Promise<V2Snapshot>;
  people(query: McQuery): Promise<McPeoplePage>;
  activity(): Promise<McEvent[]>;
}

async function getJson<T>(url: string): Promise<T> {
  const response = await fetch(url, { cache: "no-store", credentials: "same-origin", headers: { accept: "application/json" } });
  if (!response.ok) throw new Error(`mission control ${response.status}`);
  return (await response.json()) as T;
}

export const httpMcFetchers: McFetchers = {
  snapshot: (query) => getJson(`/admin/mission-control/api/snapshot${mcQueryString({ ...query, cursor: null })}`),
  people: (query) => getJson(`/admin/mission-control/api/people${mcQueryString(query)}`),
  activity: () => getJson("/admin/mission-control/api/activity"),
};

type Section = "counts" | "incidents" | "people" | "activity" | "refresh";

function freshIds(next: McEvent[], previous: McEvent[] | null) {
  if (!previous) return new Set(next.slice(0, 1).map((event) => event.id));
  const seen = new Set(previous.map((event) => event.id));
  return new Set(next.filter((event) => !seen.has(event.id)).map((event) => event.id));
}

// ---------- the people card (Mission control + Directory) ----------

export function PeopleCard({ page, rows, query, searchText, onSearch, onQuery, freshness, now, note, limit, nextCursor, loadingMore, onMore, missing }: {
  page: McPeoplePage;
  rows: McPersonRow[];
  query: McQuery;
  searchText: string;
  onSearch: (text: string) => void;
  onQuery: (query: McQuery) => void;
  freshness: Freshness;
  now: number;
  note?: ReactNode | undefined;
  /** Mission control shows the most recent few and links to the directory. */
  limit?: number | undefined;
  nextCursor?: string | null | undefined;
  loadingMore?: boolean | undefined;
  onMore?: (() => void) | undefined;
  missing: boolean;
}) {
  const shown = limit ? rows.slice(0, limit) : rows;
  const filters = visibleFilters(page.filterCounts);
  return (
    <section className="card" aria-label="People" data-stale={freshness.stale || freshness.unavailable || undefined}>
      <div className="sec-head">
        <h2>People</h2>
        <span className="meta">sorted by {query.sort.replace("_", " ")}</span>
        <AsOf freshness={freshness} />
        <span className="spacer" />
        <Seg label="People filter" value={query.filter} onChange={(filter) => onQuery({ ...query, filter, cursor: null })}
          options={filters.map((f) => ({ key: f.key, label: f.label, count: missing ? null : (page.filterCounts as Record<string, number | undefined>)[f.key] ?? 0 }))} />
        <label className="field">
          <Icon name="search" />
          <input type="search" value={searchText} onChange={(event) => onSearch(event.target.value)} placeholder="Name, @handle or email"
            aria-label="Search people" maxLength={100} />
        </label>
      </div>
      {note}
      {query.filter === "failing" ? <div className="table-foot">{MC_FAILURE_SCOPE} · past 24 hours</div> : null}
      {missing && rows.length === 0 ? null : shown.length === 0 ? (
        <div className="state" role="status"><b>No one matches</b>Try another filter or search.</div>
      ) : (
        <PeopleTable rows={shown} now={now} sort={query.sort} onSort={(sort) => onQuery({ ...query, sort, cursor: null })} />
      )}
      <div className="table-foot">
        {missing ? <span>People unavailable</span> : <span className="num">Showing {fmtInt(shown.length)} of {fmtInt(page.total)}</span>}
        <span className="spacer" />
        {limit ? <a className="btn" href={`/admin/people${mcQueryString({ ...query, cursor: null })}`}>All people <Icon name="chevronRight" /></a> : null}
        {!limit && nextCursor && onMore ? (
          <button type="button" className="btn" onClick={onMore} disabled={loadingMore}>{loadingMore ? "Loading…" : "Show more"}</button>
        ) : null}
      </div>
      <SourceNote freshness={freshness} />
    </section>
  );
}

function LoadNote({ what, at }: { what: string; at: string }) {
  return <PartialNotice>Couldn&apos;t load {what} · last try <time dateTime={at}>{clock(at)}</time>. Showing the last good numbers.</PartialNotice>;
}

const SURFACE_SHORT: Record<McSurface, string> = { mac: "Mac", phone: "iPhone", work: "Work", web: "Web" };

function surfaceLine(by: Partial<Record<McSurface, number>> | undefined) {
  if (!by) return null;
  const parts = (Object.entries(by) as [McSurface, number][]).filter(([, n]) => n > 0).map(([key, n]) => `${fmtInt(n)} ${SURFACE_SHORT[key]}`);
  return parts.length ? parts.join(" · ") : null;
}

// ---------- Mission control ----------

export function MissionControlLive({ initial, initialQuery, fetchers = httpMcFetchers, clockNow = Date.now }: {
  initial: V2Snapshot;
  initialQuery: McQuery;
  fetchers?: McFetchers | undefined;
  clockNow?: (() => number) | undefined;
}) {
  const band = useBandUpdate();
  const now = useNow();
  const [snapshot, setSnapshot] = useState(initial);
  const [events, setEvents] = useState(initial.activity);
  const [fresh, setFresh] = useState(() => freshIds(initial.activity, null));
  const [query, setQuery] = useState<McQuery>({ ...initialQuery, cursor: null });
  const [searchText, setSearchText] = useState(initialQuery.search);
  const [failed, setFailed] = useState<Partial<Record<Section, string>>>({});
  const [lastGood, setLastGood] = useState(initial.counts.generatedAt);
  const [activityAt, setActivityAt] = useState(initial.counts.generatedAt);
  const request = useRef(0);
  const eventsRef = useRef(events);
  eventsRef.current = events;

  const fail = useCallback((section: Section) => setFailed((current) => ({ ...current, [section]: new Date(clockNow()).toISOString() })), [clockNow]);
  const clear = useCallback((...sections: Section[]) => setFailed((current) => {
    const next = { ...current };
    for (const section of sections) delete next[section];
    return next;
  }), []);

  const loadSnapshot = useCallback(async (next: McQuery) => {
    const mine = ++request.current;
    try {
      const got = await fetchers.snapshot(next);
      if (mine !== request.current) return;
      setSnapshot(got);
      if (!got.partial.includes("activity")) {
        setFresh(freshIds(got.activity, eventsRef.current));
        setEvents(got.activity);
        setActivityAt(got.counts.generatedAt);
      }
      setLastGood(got.counts.generatedAt);
      clear("refresh", "activity", "people");
    } catch {
      if (mine === request.current) fail("refresh");
    }
  }, [fetchers, clear, fail]);

  const applyQuery = useCallback((next: McQuery) => {
    setQuery(next);
    if (typeof window !== "undefined") {
      window.history.replaceState(window.history.state, "", `${window.location.pathname}${mcQueryString(next)}`);
    }
    void loadSnapshot(next);
  }, [loadSnapshot]);

  useEffect(() => {
    const search = searchText.trim();
    if (search === query.search) return;
    const timer = setTimeout(() => applyQuery({ ...query, search, cursor: null }), 300);
    return () => clearTimeout(timer);
  }, [searchText, query, applyQuery]);

  useVisiblePoll(async () => {
    try {
      const next = await fetchers.activity();
      setFresh(freshIds(next, eventsRef.current));
      setEvents(next);
      setActivityAt(new Date(clockNow()).toISOString());
      setSnapshot((current) => current.partial.includes("activity")
        ? { ...current, partial: current.partial.filter((section) => section !== "activity") } : current);
      clear("activity");
    } catch {
      fail("activity");
    }
  }, MC_ACTIVITY_POLL_MS);

  useVisiblePoll(() => loadSnapshot(query), MC_SNAPSHOT_POLL_MS);

  // The title band shows the live state and the newest reconciliation.
  const reconciliation = snapshot.reconciliation ?? null;
  const activityStatus = snapshot.freshness?.activity?.status;
  useEffect(() => {
    band?.({
      status: missionControlStatus(lastGood, activityStatus, Boolean(failed.refresh)),
      reconciliation,
    });
  }, [activityStatus, band, failed.refresh, lastGood, reconciliation]);

  const maxAge = MC_SNAPSHOT_POLL_MS * 3;
  const counts = snapshot.counts;
  const partial = new Set(snapshot.partial);
  const countsF = withClientAge(mcFreshness(snapshot, "counts"), now, maxAge);
  const incidentsF = withClientAge(mcFreshness(snapshot, "incidents"), now, maxAge);
  const peopleF = withClientAge(mcFreshness(snapshot, "people"), now, maxAge);
  const activityBase = mcFreshness(snapshot, "activity");
  const activityF = withClientAge(snapshot.freshness?.activity ? activityBase : { ...activityBase, asOf: activityAt }, now, MC_SYNAPSE_MAX_AGE_MS);
  const releases = releasesView(snapshot);
  const countsMissing = partial.has("counts");
  const usedProtons = counts.protonsUsed7d;
  const noteFor = (section: Section, what: string) => {
    const at = failed[section] ?? (partial.has(section) ? counts.generatedAt : null);
    return at ? <LoadNote what={what} at={at} /> : null;
  };
  const other = snapshot.partial.filter((name) => !["counts", "incidents", "people", "activity", "releases"].includes(name));

  return (
    <>
      {other.length > 0 ? <PartialNotice>Partly loaded: {other.join(", ")} unavailable{other.includes("email") ? " (emails come from MAS; everything else is current)" : ""}.</PartialNotice> : null}

      <Watchdog incidents={snapshot.incidents} freshness={incidentsF} missing={partial.has("incidents")} />

      <KpiRow label="Releases" count={4} link={{ href: "/admin/releases", text: "Open Releases" }}>
        <KpiTile label="DMG fetches · 7 days" freshness={releases.downloads}
          value={releases.dmgFetches7d === null ? null : fmtInt(releases.dmgFetches7d)}
          delta={releases.dmgFetches7d === null ? null : deltaPct(releases.dmgFetches7d, releases.dmgFetchesPrevious7d)}
          spark={releases.dailyFetches.slice(-14).map((d) => d.value)}
          sub={releases.rangeRequests7d ? `${fmtInt(releases.rangeRequests7d)} partial (206) not counted` : releases.sampled ? "sampled by Cloudflare" : "successful GETs (HTTP 200)"}
          missingReason="Download collector not reporting yet" />
        <KpiTile label="First launches · 7 days" freshness={releases.firstLaunches}
          value={releases.firstLaunches7d === null ? null : fmtInt(releases.firstLaunches7d)}
          delta={releases.firstLaunches7d === null ? null : deltaPct(releases.firstLaunches7d, releases.firstLaunchesPrevious7d)}
          spark={releases.dailyFirstLaunches.slice(-14).map((d) => d.value)}
          missingReason="Install telemetry not in the apps yet" />
        <KpiTile label="Active installs · 7 days" freshness={releases.installations}
          value={releases.activeInstalls7d === null ? null : fmtInt(releases.activeInstalls7d)}
          missingReason="Install telemetry not in the apps yet" />
        <KpiTile label={releases.latestVersion ? `On latest · ${releases.latestVersion}` : "On latest"} freshness={releases.installations}
          value={releases.adoption ? fmtInt(Math.round(releases.adoption.pct)) : null} unit={releases.adoption ? "%" : undefined}
          sub={releases.adoption ? `${fmtInt(releases.adoption.count)} of ${fmtInt(releases.adoption.eligible)} active installs` : undefined}
          adoption={releases.adoption ? [releases.adoption.pct, 100 - releases.adoption.pct] : undefined}
          missingReason="Needs install version reports" />
      </KpiRow>

      <div className="mc-today">
        <StatStrip label="Today" freshness={countsF} ariaLabel="Live counts">
          <KpiTile hideAsOf label="Clients seen in the last 5 min" freshness={countsF} value={countsMissing ? null : fmtInt(counts.activeNow)}
            sub={surfaceLine(counts.activeBySurface) ?? "unique people"} missingReason="Counts unavailable" />
          <KpiTile hideAsOf label="Clients seen today" freshness={countsF} value={countsMissing ? null : fmtInt(counts.activeToday)}
            sub="unique people since midnight (ICT)" missingReason="Counts unavailable" />
          <KpiTile hideAsOf label="New today" freshness={countsF} value={countsMissing ? null : fmtInt(counts.newToday)}
            sub={`of ${fmtInt(counts.people)} people`} missingReason="Counts unavailable" />
          <KpiTile hideAsOf label="Answered turns" freshness={countsF} value={countsMissing ? null : fmtInt(counts.turnsToday)}
            sub="Answers in encrypted rooms not measured" missingReason="Counts unavailable" />
          <KpiTile hideAsOf label="Failed turns" freshness={countsF} value={countsMissing ? null : fmtInt(counts.failedToday)}
            bad={counts.failedToday > 0} sub={MC_FAILURE_SCOPE} missingReason={MC_FAILURE_SCOPE} />
          <KpiTile hideAsOf label="Paid today" freshness={countsF} value={countsMissing ? null : fmtInt(counts.paidToday)}
            sub={usedProtons ? `${compact(usedProtons.total).value}${compact(usedProtons.total).unit} Protons used · 7d` : "paid top-up orders"} missingReason="Counts unavailable" />
        </StatStrip>
        {noteFor("counts", "the live counts")}
      </div>

      <PeopleCard page={snapshot.people} rows={snapshot.people.rows} query={query} searchText={searchText} onSearch={setSearchText}
        onQuery={applyQuery} freshness={peopleF} now={now} limit={7} missing={partial.has("people")}
        note={failed.refresh ? <LoadNote what="the latest numbers" at={failed.refresh} /> : noteFor("people", "people")} />

      <ActivityStream events={events} fresh={fresh} freshness={activityF} note={noteFor("activity", "activity")} />
    </>
  );
}

// ---------- People directory ----------

export function PeopleDirectoryLive({ initial, initialQuery, initialFreshness, fetchers = httpMcFetchers }: {
  initial: McPeoplePage;
  initialQuery: McQuery;
  initialFreshness: Freshness;
  fetchers?: McFetchers | undefined;
}) {
  const now = useNow();
  const [page, setPage] = useState(initial);
  const [rows, setRows] = useState(initial.rows);
  const [nextCursor, setNextCursor] = useState(initial.nextCursor);
  const [query, setQuery] = useState<McQuery>({ ...initialQuery, cursor: null });
  const [searchText, setSearchText] = useState(initialQuery.search);
  const [loadedAt, setLoadedAt] = useState(initialFreshness.asOf);
  const [failedAt, setFailedAt] = useState<string | null>(null);
  const [loadingMore, setLoadingMore] = useState(false);
  const pages = useRef(1);
  const request = useRef(0);

  const load = useCallback(async (next: McQuery, { keepPages = false } = {}) => {
    const mine = ++request.current;
    try {
      const got = await fetchers.people({ ...next, cursor: null });
      if (mine !== request.current) return;
      setPage(got);
      if (!keepPages || pages.current === 1) {
        setRows(got.rows);
        setNextCursor(got.nextCursor);
        pages.current = 1;
      }
      setLoadedAt(new Date().toISOString());
      setFailedAt(null);
    } catch {
      if (mine === request.current) setFailedAt(new Date().toISOString());
    }
  }, [fetchers]);

  const applyQuery = useCallback((next: McQuery) => {
    setQuery(next);
    if (typeof window !== "undefined") {
      const params = new URLSearchParams(mcQueryString(next).slice(1));
      window.history.replaceState(window.history.state, "", `${window.location.pathname}${params.toString() ? `?${params}` : ""}`);
    }
    void load(next);
  }, [load]);

  useEffect(() => {
    const search = searchText.trim();
    if (search === query.search) return;
    const timer = setTimeout(() => applyQuery({ ...query, search, cursor: null }), 300);
    return () => clearTimeout(timer);
  }, [searchText, query, applyQuery]);

  useVisiblePoll(() => load(query, { keepPages: true }), MC_SNAPSHOT_POLL_MS);

  const more = async () => {
    if (!nextCursor) return;
    setLoadingMore(true);
    try {
      const got = await fetchers.people({ ...query, cursor: nextCursor });
      setRows((current) => [...current, ...got.rows]);
      setNextCursor(got.nextCursor);
      pages.current += 1;
    } catch {
      setFailedAt(new Date().toISOString());
    } finally {
      setLoadingMore(false);
    }
  };

  const freshness = withClientAge({ ...initialFreshness, asOf: loadedAt }, now, MC_SNAPSHOT_POLL_MS * 3);
  return (
    <PeopleCard page={page} rows={rows} query={query} searchText={searchText} onSearch={setSearchText} onQuery={applyQuery}
      freshness={freshness} now={now} nextCursor={nextCursor} loadingMore={loadingMore} onMore={() => void more()}
      missing={initialFreshness.unavailable && rows.length === 0}
      note={failedAt ? <LoadNote what="people" at={failedAt} /> : null} />
  );
}
