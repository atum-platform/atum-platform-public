"use client";

// Mission control blocks: Watchdog, PeopleTable/PersonRow and ActivityStream.
// Never renders message content: rows and events carry counts, codes and short labels.
import { useState, type ReactNode } from "react";
import { Icon, type IconName } from "@/components/admin-v2/icons";
import { Sparkline } from "@/components/admin-v2/charts";
import { AsOf, EmptyState, PartialNotice, Seg, SevPill, Skeleton, SourceNote, useNow } from "@/components/admin-v2/primitives";
import type { McAssistant, McEvent, McEventKind, McIncident, McPersonRow, McSort } from "@/lib/admin-mission-control-types";
import {
  ASSISTANT_STATUS, EVENT_LABELS, ONBOARDING_STEPS, clock, dayLabel, initials, sameLocalDay, whenShort,
} from "@/lib/admin-mission-control-view";
import { fmtInt, relativeAge, type Freshness } from "@/lib/admin-v2-view";

export const personHref = (userId: string) => `/admin/people/${encodeURIComponent(userId)}`;

// ---------- Watchdog ----------

export function Watchdog({ incidents, freshness, missing, loading, checks }: {
  incidents: McIncident[];
  freshness: Freshness;
  missing: boolean;
  loading?: boolean | undefined;
  /** Recent check results, oldest first: "ok" | "warn" | "bad". */
  checks?: ("ok" | "warn" | "bad")[] | undefined;
}) {
  const now = useNow();
  const sorted = [...incidents].sort((a, b) => a.level.localeCompare(b.level) || Date.parse(b.openedAt) - Date.parse(a.openedAt));
  return (
    <section className="card watch" id="watchdog" aria-label="Watchdog" data-stale={freshness.stale || freshness.unavailable || undefined}>
      <div className="sec-head">
        <h2>Watchdog</h2>
        {loading ? <Skeleton width={120} /> : missing ? null : (
          <span className="meta">{sorted.length === 0 ? "All quiet" : `${sorted.length} open`}</span>
        )}
        {loading ? null : <AsOf freshness={freshness} />}
        {checks && checks.length > 0 ? (
          <span className="ticks hide-sm" role="img" aria-label={`Last ${checks.length} checks: ${checks.filter((c) => c !== "ok").length} raised`}>
            {checks.map((check, index) => <i key={index} className={check === "bad" ? "b" : check === "warn" ? "w" : undefined} />)}
          </span>
        ) : null}
      </div>
      {loading ? (
        <div className="watch-row"><Skeleton width={16} /><Skeleton width="60%" /><span /><span /><span /></div>
      ) : missing ? (
        <PartialNotice>Couldn&apos;t load the watchdog. Open items may be missing; the rest of the page is current.</PartialNotice>
      ) : sorted.length === 0 ? (
        <div className="watch-quiet"><span className="sev-glyph ok"><Icon name="checkCircle" /></span>Nothing needs a look. The watchdog checks every few minutes.</div>
      ) : (
        <ul style={{ listStyle: "none", margin: 0, padding: 0 }}>
          {sorted.map((incident) => {
            const p1 = incident.level === "P1";
            const body = (
              <>
                <span className={`sev-glyph ${p1 ? "bad" : "warn"}`}><Icon name={p1 ? "failed" : "warning"} /></span>
                <span className="t"><b>{incident.title}</b><span>{incident.detail}</span></span>
                <time className="age" dateTime={incident.openedAt}>{relativeAge(incident.openedAt, now)}</time>
                <SevPill level={incident.level} />
                {incident.userId ? <span className="btn go">Open</span> : <span className="go" />}
              </>
            );
            return (
              <li key={incident.id}>
                {incident.userId ? <a className="watch-row" href={personHref(incident.userId)}>{body}</a> : <div className="watch-row">{body}</div>}
              </li>
            );
          })}
        </ul>
      )}
      <SourceNote freshness={freshness} />
    </section>
  );
}

// ---------- People ----------

const SURFACE: Record<NonNullable<McPersonRow["surface"]>, { label: string; icon: IconName }> = {
  mac: { label: "Mac", icon: "monitor" },
  phone: { label: "iPhone", icon: "phone" },
  work: { label: "Work", icon: "briefcase" },
  web: { label: "Web", icon: "globe" },
};

function Avatar({ text, active }: { text: string | null; active?: boolean | undefined }) {
  return (
    <span className="av" aria-hidden>
      {initials(text)}
      {active ? <span className="pres" /> : null}
    </span>
  );
}

function AssistantStack({ assistants }: { assistants: McAssistant[] }) {
  if (assistants.length === 0) return <span className="muted">—</span>;
  const shown = assistants.slice(0, 4);
  return (
    <span className="stack">
      {shown.map((assistant) => {
        const status = ASSISTANT_STATUS[assistant.status];
        const tone = assistant.status === "up" ? "var(--ok)" : assistant.status === "restarting" ? "var(--warn)" : assistant.status === "down" ? "var(--danger)" : null;
        return (
          <span key={assistant.id} className="av sm agent" title={`${assistant.name} · ${status.label}`} aria-label={`${assistant.name}, ${status.label}`}>
            {initials(assistant.name)}
            {tone ? <span className="st" data-status={assistant.status} style={{ background: tone }} /> : null}
          </span>
        );
      })}
      {assistants.length > shown.length ? <span className="muted" style={{ marginLeft: 6, font: "var(--t-caption)" }}>+{assistants.length - shown.length}</span> : null}
    </span>
  );
}

function NeedsALook({ person, now }: { person: McPersonRow; now: number }) {
  if (person.lastFailure) {
    return (
      <span className="fail" title={`${person.lastFailure.label} (${person.lastFailure.code})`}>
        {person.lastFailure.label} <span>· <time dateTime={person.lastFailure.at}>{whenShort(person.lastFailure.at, now)}</time></span>
      </span>
    );
  }
  const reached = ONBOARDING_STEPS.findIndex((step) => step.key === person.onboarding);
  const next = ONBOARDING_STEPS[reached + 1];
  if (!person.stuck || !next) return null;
  return (
    <span className="stage" title={`Stuck before ${next.label}`}>
      <span className="steps" aria-hidden>
        {ONBOARDING_STEPS.map((step, index) => <i key={step.key} className={index <= reached ? "on" : index === reached + 1 ? "stuck" : undefined} />)}
      </span>
      No {next.label.toLowerCase()} yet
    </span>
  );
}

export function PersonRow({ person, now, turnsSeries }: { person: McPersonRow; now: number; turnsSeries?: number[] | undefined }) {
  const display = person.name ?? (person.handle ? `@${person.handle}` : "Unnamed");
  const second = [person.handle ? `@${person.handle}` : "no handle yet", person.email].filter(Boolean).join(" · ");
  return (
    <a className="prow" href={personHref(person.userId)} data-person={person.userId} role="row">
      <span className="person" role="cell">
        <Avatar text={person.name ?? person.handle} active={person.activeNow} />
        <span className="nm">
          <b>{display}</b>
          <span>{second}</span>
        </span>
        {person.activeNow ? <span className="sr-only">, active now</span> : null}
      </span>
      <span className="when c-when" role="cell">
        <b>
          {person.activeNow ? <span className="dot ok" aria-hidden style={{ width: 6, height: 6 }} /> : null}
          {person.lastActiveAt ? <time dateTime={person.lastActiveAt}>{relativeAge(person.lastActiveAt, now)}</time> : <span className="muted">never</span>}
        </b>
        <span>joined {sameLocalDay(person.joinedAt, now) ? "today" : <time dateTime={person.joinedAt}>{dayLabel(person.joinedAt)}</time>}</span>
      </span>
      <span className="chips c-dev" role="cell">
        {person.surface ? <span className="chip"><Icon name={SURFACE[person.surface].icon} />{SURFACE[person.surface].label}</span> : <span className="muted">—</span>}
      </span>
      <span className="c-ag" role="cell"><AssistantStack assistants={person.assistants} /></span>
      <span className="turns c-turns" role="cell">
        {turnsSeries && turnsSeries.length > 1 ? <Sparkline values={turnsSeries} /> : null}
        <span className="num">{fmtInt(person.turnsToday)}</span>
      </span>
      <span className="c-fail" role="cell"><NeedsALook person={person} now={now} /></span>
      <span className="money r c-money" role="cell">
        <b className="num">{fmtInt(person.protons.balance)}</b>
        <span className="num">{person.protons.spent7d > 0 ? `${fmtInt(-person.protons.spent7d)} · 7d` : "no use · 7d"}</span>
      </span>
    </a>
  );
}

const SORT_LABEL: Record<McSort, string> = { name: "Person", last_active: "Last active", joined: "Joined", turns_today: "Turns today", protons: "Protons" };

function SortHead({ sort, current, onSort, className }: { sort: McSort; current: McSort; onSort?: ((sort: McSort) => void) | undefined; className?: string | undefined }) {
  const active = sort === current;
  if (!onSort) return <span className={className} role="columnheader">{SORT_LABEL[sort]}</span>;
  return (
    <span className={className} role="columnheader" aria-sort={active ? (sort === "name" ? "ascending" : "descending") : undefined}>
      <button type="button" aria-pressed={active} onClick={() => onSort(sort)}>
        {SORT_LABEL[sort]}{active ? (sort === "name" ? " ↑" : " ↓") : ""}
      </button>
    </span>
  );
}

export function PeopleTable({ rows, now, sort, onSort, loading }: {
  rows: McPersonRow[];
  now: number;
  sort: McSort;
  onSort?: ((sort: McSort) => void) | undefined;
  loading?: boolean | undefined;
}) {
  return (
    <div className="ptable" role="table" aria-label="People">
      <div className="prow head" role="row">
        <SortHead sort="name" current={sort} onSort={onSort} />
        <SortHead sort="last_active" current={sort} onSort={onSort} className="c-when" />
        <span className="c-dev" role="columnheader">On</span>
        <span className="c-ag" role="columnheader">Assistants</span>
        <SortHead sort="turns_today" current={sort} onSort={onSort} className="r c-turns" />
        <span className="c-fail" role="columnheader">Needs a look</span>
        <SortHead sort="protons" current={sort} onSort={onSort} className="r c-money" />
      </div>
      {loading ? Array.from({ length: 5 }, (_, index) => (
        <div className="prow" key={index} aria-hidden>
          <span className="person"><span className="av" /><Skeleton width={140} /></span>
          <Skeleton width={70} /><Skeleton width={50} /><Skeleton width={40} /><Skeleton width={60} /><Skeleton width={90} /><Skeleton width={60} />
        </div>
      )) : rows.map((person) => <PersonRow key={person.userId} person={person} now={now} />)}
    </div>
  );
}

// ---------- Activity ----------

type ActivityView = "all" | "problems" | "money";

const ACTIVITY_VIEWS: { key: ActivityView; label: string; keep: (event: McEvent) => boolean }[] = [
  { key: "all", label: "All", keep: () => true },
  { key: "problems", label: "Problems", keep: (event) => event.problem },
  { key: "money", label: "Money", keep: (event) => event.money },
];

const KIND_ICON: Record<McEventKind, IconName> = {
  signed_up: "userPlus", picked_handle: "user", first_answer: "chat", turn_failed: "failed",
  topup_paid: "card", topup_pending: "card", topup_not_credited: "warning",
  app_opened: "app", google_connected: "plug", google_expired: "plug",
  mac_connected: "monitor", assistant_moved: "move", assistant_restarted: "refresh",
};

function eventTone(event: McEvent): "bad" | "warn" | null {
  if (event.kind === "turn_failed") return "bad";
  if (event.problem) return "warn";
  return null;
}

function ActivityItem({ event, fresh }: { event: McEvent; fresh: boolean }) {
  const tone = eventTone(event);
  const detail = event.app?.name ?? event.detail;
  const body = (
    <>
      <span className={`ic${tone ? ` ${tone}` : ""}`}><Icon name={KIND_ICON[event.kind] ?? "pulse"} /></span>
      <span className="txt">
        <b>{event.personName ?? "Someone"}</b> {EVENT_LABELS[event.kind] ?? event.kind}
        {detail ? <div className={event.problem ? "bad" : undefined}>{detail}</div> : null}
      </span>
      <time dateTime={event.at}>{clock(event.at)}</time>
    </>
  );
  const className = `act${fresh ? " new" : ""}`;
  return event.userId
    ? <a className={className} href={personHref(event.userId)} data-fresh={fresh || undefined} data-event={event.id}>{body}</a>
    : <div className={className} data-fresh={fresh || undefined} data-event={event.id}>{body}</div>;
}

export function ActivityStream({ events, fresh, freshness, note, loading, flow = true }: {
  events: McEvent[];
  fresh: Set<string>;
  freshness: Freshness;
  note?: ReactNode | undefined;
  loading?: boolean | undefined;
  flow?: boolean | undefined;
}) {
  const now = useNow();
  const [view, setView] = useState<ActivityView>("all");
  const keep = ACTIVITY_VIEWS.find((v) => v.key === view)!.keep;
  const shown = events.filter(keep);
  const recent = shown.filter((event) => now - Date.parse(event.at) < 30 * 60_000);
  const today = shown.filter((event) => now - Date.parse(event.at) >= 30 * 60_000 && sameLocalDay(event.at, now));
  const older = shown.filter((event) => now - Date.parse(event.at) >= 30 * 60_000 && !sameLocalDay(event.at, now));
  const groups: [string, McEvent[]][] = [["Now", recent], ["Earlier today", today], ["Before today", older]];
  return (
    <section className="card" aria-label="Activity" data-stale={freshness.stale || freshness.unavailable || undefined} style={{ paddingBottom: 12 }}>
      <div className="sec-head">
        <h2>Activity</h2>
        {freshness.stale ? null : <span className="livepill"><span className="dot live" aria-hidden />streaming</span>}
        <AsOf freshness={freshness} />
        <span className="spacer" />
        <Seg label="Activity filter" value={view} onChange={setView} options={ACTIVITY_VIEWS.map((v) => ({ key: v.key, label: v.label }))} />
      </div>
      {note}
      {loading ? (
        <div style={{ padding: "8px 20px", display: "grid", gap: 12 }}><Skeleton width="70%" /><Skeleton width="50%" /><Skeleton width="60%" /></div>
      ) : shown.length === 0 ? (
        note ? null : <EmptyState title={view === "all" ? "No activity yet" : `No ${view} in the latest events`}>Events appear here within 15 seconds.</EmptyState>
      ) : (
        <div className={`act-list${flow ? " flow" : ""}`}>
          {groups.map(([label, list]) => list.length === 0 ? null : (
            <div key={label}>
              <div className="act-group">{label}</div>
              {list.map((event) => <ActivityItem key={event.id} event={event} fresh={fresh.has(event.id)} />)}
            </div>
          ))}
        </div>
      )}
      <SourceNote freshness={freshness} />
    </section>
  );
}
