import { PeopleDirectoryLive } from "@/components/admin-v2/mission-control";
import { FunnelBody, PeopleSummary, ReportsBody } from "@/components/admin-v2/pages";
import { AdminShell, AutoRefresh } from "@/components/admin-v2/shell";
import { loadAdminDashboard } from "@/lib/admin-dashboard";
import { parseMcQuery } from "@/lib/admin-mission-control-view";
import { loadAdminReports } from "@/lib/admin-reports";
import { mcFreshness } from "@/lib/admin-v2-adapter";
import { loadFrame, openConsole } from "@/lib/admin-v2-server";
import { PEOPLE_TABS, parsePeopleTab, peopleTabHref, type Freshness } from "@/lib/admin-v2-view";
import { signOutAdmin, switchAdminAccount } from "@/app/admin/sign-in/actions";

export const dynamic = "force-dynamic";
export const metadata = { title: "People · Atum owner" };

// People: summary strip, then Directory · Sign-up funnel · Reports. Reports moved here
// from /admin/reports so it uses the console gate (no second sign-in).
export default async function AdminPeoplePage({ searchParams }: {
  searchParams: Promise<Record<string, string | string[] | undefined>>;
}) {
  const { actor, service, raw } = await openConsole();
  const params = await searchParams;
  const tab = parsePeopleTab(params.tab);
  const query = parseMcQuery(params);
  const [{ snapshot, frame }, reports, dashboard] = await Promise.all([
    loadFrame(service, query),
    loadAdminReports(raw, tab === "reports"),
    tab === "funnel" ? loadAdminDashboard(service) : Promise.resolve(null),
  ]);
  const reportsFreshness: Freshness = {
    asOf: reports.readAt, source: "atum.reports (legacy moderation table)", stale: false,
    unavailable: !reports.ok, staleReason: null, coverageFrom: null, sampled: false,
  };
  const openReports = reports.ok ? { count: reports.count, oldestAt: reports.oldestAt } : null;
  return (
    <AdminShell current="people" peopleTab={tab} title="People" accountLabel={actor.label}
      status={{ kind: tab === "directory" ? "live" : "static", at: frame.generatedAt, note: tab === "directory" ? null : "refreshes every minute" }}
      reconciliation={frame.reconciliation} navCounts={frame.navCounts} watch={frame.watch} openReports={openReports?.count ?? null}
      renderedAt={Date.parse(frame.generatedAt)} signOutAction={signOutAdmin} switchAccountAction={switchAdminAccount}>
      {tab === "directory" ? null : <AutoRefresh />}
      <PeopleSummary partial={snapshot.partial} counts={snapshot.counts} page={snapshot.people} countsFreshness={mcFreshness(snapshot, "counts")}
        peopleFreshness={mcFreshness(snapshot, "people")} openReports={openReports} reportsFreshness={reportsFreshness} />
      <nav className="card tabs" aria-label="People views" role="tablist">
        {PEOPLE_TABS.map((t) => (
          <a key={t.key} role="tab" href={peopleTabHref(t.key)} aria-selected={t.key === tab}>
            {t.label}
            {t.key === "reports" && openReports?.count ? <span className="pill bad">{openReports.count}</span> : null}
          </a>
        ))}
      </nav>
      {tab === "directory" ? (
        <PeopleDirectoryLive initial={snapshot.people} initialQuery={query} initialFreshness={mcFreshness(snapshot, "people")} />
      ) : tab === "funnel" && dashboard ? (
        <FunnelBody dashboard={dashboard} page={snapshot.people} peopleFreshness={mcFreshness(snapshot, "people")} />
      ) : (
        <ReportsBody result={reports} />
      )}
    </AdminShell>
  );
}
