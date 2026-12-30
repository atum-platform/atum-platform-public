"use client";

// Page bodies for Releases, Money, System and People (summary strip, Sign-up funnel,
// Reports). Every block shows its freshness and, with "Show sources", its source.
// Numbers that no source reports yet render the designed missing state, never zero.
import { BarChart, StackedBarChart } from "@/components/admin-v2/charts";
import { personHref } from "@/components/admin-v2/blocks";
import { Icon } from "@/components/admin-v2/icons";
import {
  DataTable, EmptyState, FunnelRow, KpiRow, KpiTile, PartialNotice, SectionCard, ServiceCard,
  StatStrip, StatusPill, stamp, useNow, type PillTone,
} from "@/components/admin-v2/primitives";
import type { AdminDashboard, AdminToolLinks } from "@/lib/admin-dashboard";
import type { AdminReportsResult } from "@/lib/admin-reports";
import { lastDays, reportFreshness, sum, type ReleasesView } from "@/lib/admin-v2-adapter";
import type { McTopupsIct } from "@/lib/admin-mission-control";
import type { McCounts, McPeoplePage, McReconciliation } from "@/lib/admin-mission-control-types";
import {
  compact, deltaPct, freshness, fmtInt, fmtPct, fmtSeconds, fmtVnd, relativeAge, summariseChecks, type Freshness,
} from "@/lib/admin-v2-view";

const dash = <span className="muted">—</span>;

// ---------- Releases ----------

export function ReleasesBody({ view }: { view: ReleasesView }) {
  const nothing = view.downloads.unavailable && view.installations.unavailable;
  return (
    <>
      {nothing ? (
        <PartialNotice>
          The release collector isn&apos;t reporting yet, so there are no download or install numbers. Each tile says which source it waits for; nothing here is estimated.
        </PartialNotice>
      ) : null}
      <KpiRow ariaLabel="Release numbers" count={5}>
        <KpiTile label="DMG fetches · 7 days" freshness={view.downloads}
          value={view.dmgFetches7d === null ? null : fmtInt(view.dmgFetches7d)}
          delta={view.dmgFetches7d === null ? null : deltaPct(view.dmgFetches7d, view.dmgFetchesPrevious7d)}
          spark={view.dailyFetches.slice(-14).map((d) => d.value)}
          sub={view.rangeRequests7d ? `+${fmtInt(view.rangeRequests7d)} partial (206), not counted` : "successful GETs (HTTP 200) of release files"}
          missingReason="Waits for the Cloudflare download collector" />
        <KpiTile label="First launches · 7 days" freshness={view.firstLaunches}
          value={view.firstLaunches7d === null ? null : fmtInt(view.firstLaunches7d)}
          delta={view.firstLaunches7d === null ? null : deltaPct(view.firstLaunches7d, view.firstLaunchesPrevious7d)}
          spark={view.dailyFirstLaunches.slice(-14).map((d) => d.value)}
          missingReason="Waits for install telemetry in the apps" />
        <KpiTile label="Active installs · 7 days" freshness={view.installations}
          value={view.activeInstalls7d === null ? null : fmtInt(view.activeInstalls7d)}
          missingReason="Waits for install telemetry in the apps" />
        <KpiTile label={view.latestVersion ? `On latest · ${view.latestVersion}` : "On latest"} freshness={view.installations}
          value={view.adoption ? fmtInt(Math.round(view.adoption.pct)) : null} unit={view.adoption ? "%" : undefined}
          sub={view.adoption ? `${fmtInt(view.adoption.count)} of ${fmtInt(view.adoption.eligible)} active installs` : undefined}
          adoption={view.adoption ? [view.adoption.pct, 100 - view.adoption.pct] : undefined}
          missingReason="Needs install version reports" />
        <KpiTile label={view.crashFree ? `Crash-free · ${view.crashFree.version}` : "Crash-free sessions"} freshness={view.crashFreeFreshness}
          value={view.crashFree ? view.crashFree.rate.toFixed(2) : null} unit={view.crashFree ? "%" : undefined}
          bad={view.crashFree ? view.crashFree.rate < 99 : false}
          missingReason="Waits for Sentry release health" />
      </KpiRow>

      <div className="two">
        <SectionCard title="DMG fetches per day" meta="Mac · successful GETs" freshness={view.downloads}>
          <div className="chart-card" style={{ paddingTop: 0 }}>
            {view.dailyFetches.length === 0 ? <EmptyState title="No download days yet" /> : <BarChart rows={view.dailyFetches} label="DMG fetches per day" />}
            {view.sampled ? <p className="muted" style={{ font: "var(--t-caption)", marginTop: 8 }}>Some days are Cloudflare-sampled estimates.</p> : null}
          </div>
        </SectionCard>
        <SectionCard title="First launches per day" meta="a new install opened the app" freshness={view.firstLaunches}>
          <div className="chart-card" style={{ paddingTop: 0 }}>
            {view.dailyFirstLaunches.length === 0 ? <EmptyState title="No install telemetry yet" /> : <BarChart rows={view.dailyFirstLaunches} label="First launches per day" tone="alt" />}
          </div>
        </SectionCard>
      </div>

      <SectionCard title="Active installs by version" meta="how fast an update lands" freshness={view.installations}>
        <div className="chart-card" style={{ paddingTop: 0 }}>
          {view.stacked.rows.length === 0 ? <EmptyState title="No version reports yet" /> : (
            <StackedBarChart rows={view.stacked.rows} series={view.stacked.series} label="Active installs by version" />
          )}
        </div>
      </SectionCard>

      <SectionCard title="Versions" meta="Mac" freshness={view.downloads}>
        <DataTable label="Versions" empty="No versions reported yet"
          columns={[
            { key: "v", label: "Version" }, { key: "dl", label: "Downloads · 7d", align: "right" },
            { key: "fl", label: "First launches · 7d", align: "right" }, { key: "ai", label: "Active installs", align: "right" },
            { key: "cf", label: "Crash-free", align: "right" },
          ]}
          rowKeys={view.versions.map((row) => `${row.platform}-${row.version}`)}
          rows={view.versions.map((row) => [
            <span key="v" className="mono"><b>{row.version}</b>{row.version === view.latestVersion ? <span className="pill" style={{ marginLeft: 8 }}>Latest</span> : null}</span>,
            row.dmgFetches7d === null ? dash : fmtInt(row.dmgFetches7d),
            row.firstLaunches7d === null ? dash : fmtInt(row.firstLaunches7d),
            row.activeInstalls7d === null ? dash : fmtInt(row.activeInstalls7d),
            row.crashFreeSessionRate === null ? dash : <span className={row.crashFreeSessionRate < 99 ? "bad-text" : undefined}>{fmtPct(row.crashFreeSessionRate, 2)}</span>,
          ])} />
      </SectionCard>
      <PartialNotice>Download source and platform breakdowns, iPhone releases, and historical adoption and crash-free comparisons are not collected yet.</PartialNotice>
    </>
  );
}

// ---------- Money ----------

const TOPUP_TONE: Record<string, PillTone> = { paid: "ok", credited: "ok", pending: "idle", created: "idle", failed: "bad", cancelled: "idle", refunded: "idle" };

export function MoneyBody({ dashboard, topups, usage, usageFreshness }: {
  dashboard: AdminDashboard;
  topups: McTopupsIct | null;
  usage: McCounts["protonsUsed7d"];
  usageFreshness: Freshness;
}) {
  const f = reportFreshness(dashboard, "money");
  const money = dashboard.money.ok ? dashboard.money.data : null;
  const days = dashboard.days;
  const topupDays = topups?.days ?? [];
  const topupSource = "atum.admin_mc_topups_ict · Matrix and legacy paid orders (ICT days)";
  const topupFreshness = freshness({
    source: topupSource, status: topups ? "fresh" : "unavailable", asOf: topups?.asOf ?? null,
  }, { source: topupSource, asOf: null });
  const week = lastDays(topupDays, 7);
  const prevWeek = topupDays.slice(-14, -7);
  const weekVnd = sum(week.map((d) => Number(d.paid_vnd)));
  const prevVnd = sum(prevWeek.map((d) => Number(d.paid_vnd)));
  const granted = sum(lastDays(money?.days ?? [], 7).map((d) => Number(d.protons_granted)));
  const delta = (value: number, previous: number) => {
    if (prevWeek.length < 7 || previous <= 0) return null;
    const change = Math.round(((value - previous) / previous) * 100);
    return { text: `${change > 0 ? "+" : change < 0 ? "−" : "±"}${Math.abs(change)}%`, down: change < 0 };
  };
  const statuses = Object.entries(money?.topups.by_status ?? {}).sort(([a], [b]) => a.localeCompare(b));
  return (
    <>
      {!money ? <PartialNotice>Money numbers are unavailable right now (the money report didn&apos;t answer). Refresh in a minute.</PartialNotice> : null}
      <KpiRow ariaLabel="Money numbers" count={4}>
        <KpiTile label="Top-ups paid · 7 days" freshness={topupFreshness} value={topups ? compact(weekVnd).value : null} unit={topups ? `${compact(weekVnd).unit} ₫`.trim() : undefined}
          delta={delta(weekVnd, prevVnd)} sub={topups ? `${fmtInt(sum(week.map((d) => d.paid_orders)))} paid orders · ICT days` : undefined}
          spark={topupDays.map((d) => Number(d.paid_vnd))} missingReason="Top-up report unavailable" />
        <KpiTile label="Protons used · 7 days" freshness={usageFreshness}
          value={usage ? compact(usage.total).value : null} unit={usage ? compact(usage.total).unit : undefined}
          sub={usage ? `${fmtInt(usage.paid)} paid · ${fmtInt(usage.promo)} promo · ${fmtInt(usage.earned)} earned` : undefined}
          missingReason="Signed ledger usage unavailable" />
        <KpiTile label="Protons granted · 7 days" freshness={f} value={money ? compact(granted).value : null} unit={money ? compact(granted).unit : undefined}
          sub="starter and promo grants" spark={money?.days.map((d) => Number(d.protons_granted))} missingReason="Money report unavailable" />
        <KpiTile label={`Refunds · ${days} days`} freshness={f} value={money ? fmtInt(money.refunds.store_refunds + money.refunds.spend_refunds) : null}
          sub={money ? `${fmtInt(money.refunds.store_refunded_protons + money.refunds.spend_refunded_protons)} Protons returned` : undefined} missingReason="Money report unavailable" />
      </KpiRow>

      <div className="two">
        <SectionCard title="Legacy Proton spend per day" meta={`last ${days} days · UTC`} freshness={f}>
          {money ? <div className="chart-card" style={{ paddingTop: 0 }}><BarChart rows={money.days.map((d) => ({ day: d.day, value: Number(d.protons_consumed) }))} label="Legacy Proton spend per day" /></div>
            : <EmptyState title="Money report unavailable" />}
        </SectionCard>
        <SectionCard title="Top-ups paid per ICT day" meta="₫" freshness={topupFreshness}>
          {topups ? <div className="chart-card" style={{ paddingTop: 0 }}><BarChart rows={topupDays.map((d) => ({ day: d.day, value: Number(d.paid_vnd) }))} label="Top-ups paid per ICT day" tone="alt" unit=" ₫" /></div>
            : <EmptyState title="Top-up report unavailable" />}
        </SectionCard>
      </div>

      <div className="two">
        <SectionCard title="Top-up orders by status" meta="all time" freshness={f}>
          <DataTable label="Top-up orders by status" empty="No top-up orders in this window"
            columns={[{ key: "s", label: "Status" }, { key: "n", label: "Orders", align: "right" }]}
            rows={statuses.map(([status, count]) => [<StatusPill key="s" tone={TOPUP_TONE[status] ?? "idle"}>{status.replaceAll("_", " ")}</StatusPill>, fmtInt(count)])} />
          {money ? <div className="table-foot"><span>Paid total</span><span className="spacer" /><b className="num">{fmtVnd(money.topups.paid_vnd)}</b></div> : null}
        </SectionCard>
        <SectionCard title="Store purchases and hires" meta="all time" freshness={f}>
          <DataTable label="Store purchases" empty="No Store purchases in this window"
            columns={[{ key: "k", label: "Kind" }, { key: "s", label: "Status" }, { key: "n", label: "Count", align: "right" }, { key: "p", label: "Protons", align: "right" }]}
            rows={(money?.store.purchases_by_kind_status ?? []).map((row) => [row.kind, row.status, fmtInt(row.count), fmtInt(row.protons)])} />
        </SectionCard>
      </div>
      <PartialNotice>The recent top-up list and paid orders awaiting credit are not collected for this report yet.</PartialNotice>
    </>
  );
}

// ---------- System ----------

function statusTone(state: string): PillTone {
  if (/^(failed|blocked|error|revoked|expired|down)/u.test(state)) return "bad";
  if (/^(pending|provisioning|restarting|degraded|awaiting|paused)/u.test(state)) return "warn";
  if (/^(active|ready|ok|healthy|running|answered|published|connected)/u.test(state)) return "ok";
  return "idle";
}

export function SystemBody({ dashboard, links, reconciliation, sections }: {
  dashboard: AdminDashboard;
  links: AdminToolLinks;
  reconciliation: McReconciliation | null;
  sections: { name: string; freshness: Freshness }[];
}) {
  const now = useNow();
  const af = reportFreshness(dashboard, "assistants");
  const hf = reportFreshness(dashboard, "health");
  const apf = reportFreshness(dashboard, "apps");
  const assistants = dashboard.assistants.ok ? dashboard.assistants.data : null;
  const health = dashboard.health.ok ? dashboard.health.data : null;
  const apps = dashboard.apps.ok ? dashboard.apps.data : null;
  const outcomes = Object.entries(health?.cloud_outcomes_window ?? {});
  const failedOutcomes = outcomes.filter(([key]) => /fail|uncertain|refused/u.test(key)).reduce((total, [, n]) => total + n, 0);
  const summary = summariseChecks(reconciliation, now);
  return (
    <>
      <KpiRow ariaLabel="System numbers" count={6} stripe>
        <KpiTile label="Assistants" freshness={af} value={assistants ? fmtInt(assistants.assistants.total) : null}
          sub={assistants ? Object.entries(assistants.assistants.by_status).map(([k, n]) => `${fmtInt(n)} ${k}`).join(" · ") : undefined} missingReason="Assistants report unavailable" />
        <KpiTile label="Cloud seats" freshness={af} value={assistants ? `${fmtInt(assistants.cloud.seats_used)} / ${fmtInt(assistants.cloud.seats_capacity)}` : null}
          sub={assistants ? `${fmtInt(assistants.cloud.enrollments_active)} enrollments active` : undefined} missingReason="Assistants report unavailable" />
        <KpiTile label="Turn latency p50" freshness={af}
          value={assistants && assistants.latency_seconds.samples > 0 ? fmtSeconds(assistants.latency_seconds.p50) : null}
          sub={assistants && assistants.latency_seconds.samples > 0 ? `p90 ${fmtSeconds(assistants.latency_seconds.p90) ?? "—"} · ${fmtInt(assistants.latency_seconds.samples)} samples` : undefined}
          missingReason={assistants ? "No cloud turns in the window" : "Assistants report unavailable"} />
        <KpiTile label={`Failed cloud turns · ${dashboard.days} d`} freshness={hf} value={health ? fmtInt(failedOutcomes) : null} bad={failedOutcomes > 0}
          sub={health ? `of ${fmtInt(outcomes.reduce((t, [, n]) => t + n, 0))} settled` : undefined} missingReason="Health report unavailable" />
        <KpiTile label="Watchdog events" freshness={hf} value={health ? fmtInt(health.watchdog_events_window) : null}
          sub={`last ${dashboard.days} days`} missingReason="Health report unavailable" />
        <KpiTile label="Drive provisioning" freshness={hf} value={health ? fmtInt(health.drive_provisioning.blocked) : null} bad={(health?.drive_provisioning.blocked ?? 0) > 0}
          sub={health ? `blocked · ${fmtInt(health.drive_provisioning.pending)} pending` : undefined} missingReason="Health report unavailable" />
      </KpiRow>

      <section className="card" id="data-checks" aria-label="Data checks">
        <div className="sec-head">
          <h2>Data checks</h2>
          <span className="meta">{summary.label}</span>
          <span className="spacer" />
        </div>
        {reconciliation?.metrics.length ? (
          <DataTable label="Reconciliation" columns={[
            { key: "r", label: "Result" }, { key: "m", label: "Metric" },
            { key: "k", label: "Check type" }, { key: "c", label: "Dashboard", align: "right" }, { key: "i", label: "Comparison", align: "right" },
            { key: "t", label: "Tolerance", align: "right" }, { key: "a", label: "Checked" },
          ]}
            rowKeys={reconciliation.metrics.map((check) => check.name)}
            rows={reconciliation.metrics.map((check) => [
              <StatusPill key="r" tone={check.ok ? "ok" : "warn"}>{check.ok ? "Matches" : "Mismatch"}</StatusPill>,
              check.name, check.classification === "independent" ? "Independent" : "Consistency", check.computed, check.independent, check.tolerance,
              <time key="a" dateTime={check.checkedAt} title={stamp(check.checkedAt)}>{relativeAge(check.checkedAt, now)}</time>,
            ])} />
        ) : <EmptyState title="No reconciliation result yet">Tiles show their own source and age.</EmptyState>}
        <DataTable label="Sources" columns={[{ key: "s", label: "Section" }, { key: "src", label: "Source" }, { key: "a", label: "As of" }, { key: "st", label: "State" }]}
          rows={sections.map(({ name, freshness }) => [
            name, <span key="src" className="muted">{freshness.source}</span>,
            freshness.asOf ? <time key="a" dateTime={freshness.asOf} title={stamp(freshness.asOf)}>{relativeAge(freshness.asOf, now)}</time> : dash,
            <StatusPill key="st" tone={freshness.unavailable || freshness.stale ? "warn" : "ok"}>{freshness.unavailable ? "Source not reporting" : freshness.stale ? "Stale" : "Fresh"}</StatusPill>,
          ])} />
      </section>

      <div className="three">
        <ServiceCard title="Cloud enrollments" freshness={af}
          rows={Object.entries(assistants?.cloud.enrollments_by_state ?? {}).map(([state, n]) => ({ name: state.replaceAll("_", " "), state: statusTone(state), detail: fmtInt(n) }))} />
        <ServiceCard title="Drive" freshness={hf}
          rows={[
            ...Object.entries(health?.drive_mappings ?? {}).map(([state, n]) => ({ name: `Mappings · ${state}`, state: statusTone(state), detail: fmtInt(n) })),
            ...Object.entries(health?.drive_provisioning.last_error_codes ?? {}).map(([code, n]) => ({ name: code, state: "bad" as const, detail: `${fmtInt(n)} errors` })),
          ]} />
        <ServiceCard title="App bots" freshness={apf}
          rows={(apps?.bots ?? []).map((bot) => ({ name: bot.slug, state: statusTone(bot.state), detail: `${bot.state}${bot.session_state ? ` · session ${bot.session_state}` : ""}` }))} />
      </div>

      <div className="two">
        <SectionCard title="Cloud turns per day" meta={`answered · stopped · failed · unknown`} freshness={af}>
          <DataTable label="Cloud turns per day" empty="No cloud turns in this window"
            columns={[{ key: "d", label: "Day" }, { key: "a", label: "Answered", align: "right" }, { key: "s", label: "Stopped", align: "right" }, { key: "f", label: "Failed", align: "right" }, { key: "u", label: "Unknown", align: "right" }]}
            rows={(assistants?.days ?? []).filter((d) => d.answered + d.stopped + d.failed + d.uncertain > 0).reverse()
              .map((d) => [d.day, fmtInt(d.answered), fmtInt(d.stopped), d.failed ? <span key="f" className="bad-text">{fmtInt(d.failed)}</span> : "0", fmtInt(d.uncertain)])} />
        </SectionCard>
        <SectionCard title="App failure classes" meta="raw codes" freshness={apf}>
          <DataTable label="App failure classes" empty="No failed app turns"
            columns={[{ key: "a", label: "App" }, { key: "s", label: "State" }, { key: "c", label: "Outcome code" }, { key: "n", label: "Count", align: "right" }]}
            rows={(apps?.failure_classes ?? []).map((row) => [row.slug, row.state, <span key="c" className="mono">{row.outcome_code || row.undeliverable_reason || "—"}</span>, fmtInt(row.count)])} />
        </SectionCard>
      </div>

      <PartialNotice>
        Not collected yet, so not shown: S2 agent containers, controller queue, Matrix sync latency and CloudWatch alarm states. Use the consoles below until the loader reports them.
      </PartialNotice>

      <section aria-label="Go deeper">
        <h2 className="group-label">Go deeper</h2>
        <div className="golinks">
          {([["Sentry", links.sentry], ["PostHog", links.posthog], ["CloudWatch", links.cloudwatch]] as const).map(([name, href]) => (
            <a key={name} className="btn" href={href} target="_blank" rel="noopener noreferrer">{name}<Icon name="external" /></a>
          ))}
        </div>
      </section>
    </>
  );
}

// ---------- People ----------

export function PeopleSummary({ counts, page, countsFreshness, peopleFreshness, openReports, reportsFreshness, partial }: {
  counts: McCounts;
  page: McPeoplePage;
  countsFreshness: Freshness;
  peopleFreshness: Freshness;
  openReports: { count: number; oldestAt: string | null } | null;
  reportsFreshness: Freshness;
  partial: string[];
}) {
  const now = useNow();
  const filterCounts = page.filterCounts as Record<string, number | undefined>;
  const paidSplit = filterCounts.paid_topup !== undefined;
  const paying = paidSplit ? filterCounts.paid_topup : filterCounts.spent_money;
  const countsMissing = partial.includes("counts");
  const peopleMissing = partial.includes("people");
  return (
    <StatStrip ariaLabel="People numbers">
      <KpiTile label="People" freshness={countsFreshness} value={countsMissing ? null : fmtInt(counts.people)} sub={`${fmtInt(counts.newToday)} new today`} missingReason="Counts unavailable" />
      <KpiTile label="Clients seen today" freshness={countsFreshness} value={countsMissing ? null : fmtInt(counts.activeToday)}
        sub="unique people since midnight (ICT)" missingReason="Counts unavailable" />
      <KpiTile label="Clients seen in the last 5 min" freshness={countsFreshness} value={countsMissing ? null : fmtInt(counts.activeNow)} missingReason="Counts unavailable" />
      <KpiTile label={paidSplit ? "Paid a top-up" : "Spent money"} freshness={peopleFreshness} value={peopleMissing || paying === undefined ? null : fmtInt(paying)}
        sub={paidSplit ? "ever, as buyer" : "top-up or Proton use in 7 days"} missingReason="People unavailable" />
      <KpiTile label="Stuck in set-up" freshness={peopleFreshness} value={peopleMissing ? null : fmtInt(filterCounts.stuck ?? 0)} sub="stopped before the next step" missingReason="People unavailable" />
      <KpiTile label="Open reports" freshness={reportsFreshness} value={openReports ? fmtInt(openReports.count) : null}
        bad={(openReports?.count ?? 0) > 0}
        sub={openReports?.oldestAt ? `oldest ${relativeAge(openReports.oldestAt, now)}` : openReports ? "queue empty" : undefined} missingReason="Reports unavailable" />
    </StatStrip>
  );
}

export function FunnelBody({ dashboard, page, peopleFreshness }: { dashboard: AdminDashboard; page: McPeoplePage; peopleFreshness: Freshness }) {
  const uf = reportFreshness(dashboard, "users");
  const users = dashboard.users.ok ? dashboard.users.data : null;
  const filterCounts = page.filterCounts as Record<string, number | undefined>;
  const signups = users ? sum(users.days.map((d) => d.signups)) : null;
  return (
    <>
      <SectionCard title="Where sign-ups stop" meta="people stuck before their next step" freshness={peopleFreshness} label="Sign-up funnel">
        {signups === null && peopleFreshness.unavailable ? <EmptyState title="Funnel unavailable" /> : (
          <div style={{ paddingBottom: 12 }}>
            {signups !== null ? <FunnelRow label={`Signed up · ${dashboard.days} d`} count={signups} top={Math.max(signups, 1)} previous={null} /> : null}
            {peopleFreshness.unavailable ? <PartialNotice>Current stuck count unavailable.</PartialNotice>
              : <FunnelRow label="Stuck in set-up now" count={filterCounts.stuck ?? 0} top={Math.max(signups ?? 0, filterCounts.all ?? 0, 1)} previous={null} />}
            <p className="muted" style={{ padding: "8px 20px 0", font: "var(--t-callout)" }}>
              Per-step counts (handle → first answer → Google → top-up) aren&apos;t reported by the loader yet; open Directory › Stuck for the people behind this number.
            </p>
          </div>
        )}
      </SectionCard>
      {users ? (
        <div className="two">
          <SectionCard title="Sign-ups per day" meta={`last ${dashboard.days} days`} freshness={uf}>
            <div className="chart-card" style={{ paddingTop: 0 }}><BarChart rows={users.days.map((d) => ({ day: d.day, value: d.signups }))} label="Sign-ups per day" /></div>
          </SectionCard>
          <SectionCard title="Active people per day" meta="used an assistant or app" freshness={uf}>
            <div className="chart-card" style={{ paddingTop: 0 }}><BarChart rows={users.days.map((d) => ({ day: d.day, value: d.active }))} label="Active people per day" tone="alt" /></div>
          </SectionCard>
        </div>
      ) : <PartialNotice>Sign-up history is unavailable right now (the users report didn&apos;t answer).</PartialNotice>}
    </>
  );
}

export function ReportItem({ report }: { report: Extract<AdminReportsResult, { ok: true }>["reports"][number] }) {
  const now = useNow();
  return (
    <article className="report" data-report={report.id}>
      <div>
        <div style={{ display: "flex", gap: 8, alignItems: "center", flexWrap: "wrap" }}>
          <span className="pill bad">{report.reason}</span>
          {report.autoBlocked ? <span className="pill">auto-blocked</span> : null}
          <time className="muted" dateTime={report.createdAt} title={stamp(report.createdAt)} style={{ font: "var(--t-callout)" }}>{relativeAge(report.createdAt, now)}</time>
        </div>
        <div className="who">
          {report.reporterUserId ? <a href={personHref(report.reporterUserId)}>reporter <code>{report.reporterUserId.slice(0, 8)}</code></a> : "reporter deleted"}
          {" → "}
          {report.reportedUserId ? <a href={personHref(report.reportedUserId)}>reported <code>{report.reportedUserId.slice(0, 8)}</code></a> : "reported account deleted"}
          {" · "}{report.messageId ? <>message <code>{report.messageId.slice(0, 8)}</code></> : "whole conversation"}
          {report.conversationId ? <> in <code>{report.conversationId.slice(0, 8)}</code></> : null}
        </div>
        {report.note ? <p className="note"><b>Reporter note:</b> {report.note}</p> : null}
        {report.message ? (
          // Moderation evidence stays folded until the owner opens it; nothing else in the console shows content.
          <details>
            <summary>{report.message.recalled ? "Reported message (recalled)" : "Show reported message"}</summary>
            <q>{report.message.recalled ? "[recalled by the sender]" : report.message.content ?? ""}</q>
          </details>
        ) : null}
      </div>
      <div className="acts">
        {report.reportedUserId ? <a className="btn" href={personHref(report.reportedUserId)}>Open person</a> : null}
      </div>
    </article>
  );
}

export function ReportsBody({ result }: { result: AdminReportsResult }) {
  const freshness: Freshness = {
    asOf: result.ok ? result.readAt : null, source: "atum.reports + atum.messages (legacy moderation tables)", stale: false,
    unavailable: !result.ok, staleReason: null, coverageFrom: null, sampled: false,
  };
  return (
    <SectionCard title="Open reports" meta="oldest first · read-only" freshness={freshness} label="Reports">
      {!result.ok ? <PartialNotice>Couldn&apos;t load reports. Refresh in a minute.</PartialNotice>
        : result.reports.length === 0 ? <EmptyState title="No open reports">New reports from the apps show up here.</EmptyState>
          : result.reports.map((report) => <ReportItem key={report.id} report={report} />)}
      <div className="table-foot">
        {result.ok && result.count > result.reports.length ? <span>Showing the oldest {fmtInt(result.reports.length)} of {fmtInt(result.count)} open reports.</span> : null}
        <span>Status decisions stay a separate, reviewed operation.</span>
      </div>
    </SectionCard>
  );
}
