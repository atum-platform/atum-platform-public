// @vitest-environment node
// Renders every owner console v2 page from SAMPLE fixtures to static HTML files for design
// review and screenshots. Not part of the default suite: run with
//   ADMIN_V2_SCREENS_OUT=<dir> npx vitest run --config vitest.admin-v2-screens.config.ts
// then open the files in a browser (they inline the console stylesheet).
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { describe, expect, it, vi } from "vitest";

vi.mock("next/navigation", () => ({ useRouter: () => ({ refresh: () => undefined }) }));

import { MissionControlLive, PeopleDirectoryLive } from "@/components/admin-v2/mission-control";
import { FunnelBody, MoneyBody, PeopleSummary, ReleasesBody, ReportsBody, SystemBody } from "@/components/admin-v2/pages";
import { AdminShell, type Theme } from "@/components/admin-v2/shell";
import { DASHBOARD_FIXTURE, REPORTS_FIXTURE, V2_FRESHNESS, v1Snapshot, v2Snapshot } from "@/lib/__fixtures__/admin-v2";
import { MC_FIXTURE_NOW } from "@/lib/__fixtures__/mission-control";
import { consoleFrame, mcFreshness, releasesView, reportFreshness, type V2Snapshot } from "@/lib/admin-v2-adapter";
import { PEOPLE_TABS, peopleTabHref, type AdminPageKey, type PeopleTab } from "@/lib/admin-v2-view";

const OUT = process.env.ADMIN_V2_SCREENS_OUT;
const CSS = readFileSync(join(__dirname, "../../src/components/admin-v2/admin-v2.css"), "utf8");
const query = { filter: "all" as const, search: "", sort: "last_active" as const, cursor: null };

function page(name: string, title: string, current: AdminPageKey, theme: Theme, snapshot: V2Snapshot, body: ReactNode, tab?: PeopleTab) {
  const frame = consoleFrame(snapshot);
  const html = renderToStaticMarkup(
    <AdminShell current={current} peopleTab={tab} title={title} accountLabel="@minh" renderedAt={MC_FIXTURE_NOW}
      status={{ kind: current === "mission-control" ? "live" : "static", at: frame.generatedAt, note: current === "mission-control" ? null : "refreshes every minute" }}
      reconciliation={frame.reconciliation} navCounts={frame.navCounts} watch={frame.watch} openReports={2}
      initialTheme={theme} initialSources={false}>
      {body}
    </AdminShell>,
  );
  const doc = `<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>${title} · sample</title><style>body{margin:0}${CSS}</style></head><body>${html}</body></html>`;
  writeFileSync(join(OUT!, `${name}-${theme}.html`), doc);
  return html;
}

const peopleTabs = (tab: PeopleTab) => (
  <nav className="card tabs" aria-label="People views" role="tablist">
    {PEOPLE_TABS.map((t) => <a key={t.key} role="tab" href={peopleTabHref(t.key)} aria-selected={t.key === tab}>{t.label}{t.key === "reports" ? <span className="pill bad">2</span> : null}</a>)}
  </nav>
);

describe.skipIf(!OUT)("admin v2 screens (sample data)", () => {
  it("writes every page in light and dark", () => {
    mkdirSync(OUT!, { recursive: true });
    const snap = v2Snapshot();
    const summary = (s: V2Snapshot) => (
      <PeopleSummary partial={s.partial} counts={s.counts} page={s.people} countsFreshness={mcFreshness(s, "counts")} peopleFreshness={mcFreshness(s, "people")}
        openReports={{ count: 2, oldestAt: REPORTS_FIXTURE.ok ? REPORTS_FIXTURE.reports[0]!.createdAt : null }} reportsFreshness={mcFreshness(s, "counts")} />
    );
    const sections = [
      { name: "Live counts", freshness: mcFreshness(snap, "counts") }, { name: "People", freshness: mcFreshness(snap, "people") },
      { name: "Activity", freshness: mcFreshness(snap, "activity") }, { name: "Watchdog", freshness: mcFreshness(snap, "incidents") },
      { name: "Downloads", freshness: releasesView(snap).downloads }, { name: "Installs", freshness: releasesView(snap).installations },
      { name: "Crash-free", freshness: releasesView(snap).crashFreeFreshness }, { name: "Money report", freshness: reportFreshness(DASHBOARD_FIXTURE, "money") },
    ];
    for (const theme of ["light", "dark"] as const) {
      page("mission", "Mission control", "mission-control", theme, snap, <MissionControlLive initial={snap} initialQuery={query} />);
      page("people", "People", "people", theme, snap, <>{summary(snap)}{peopleTabs("directory")}<PeopleDirectoryLive initial={snap.people} initialQuery={query} initialFreshness={mcFreshness(snap, "people")} /></>, "directory");
      page("people-funnel", "People", "people", theme, snap, <>{summary(snap)}{peopleTabs("funnel")}<FunnelBody dashboard={DASHBOARD_FIXTURE} page={snap.people} peopleFreshness={mcFreshness(snap, "people")} /></>, "funnel");
      page("people-reports", "People", "people", theme, snap, <>{summary(snap)}{peopleTabs("reports")}<ReportsBody result={REPORTS_FIXTURE} /></>, "reports");
      page("releases", "Releases", "releases", theme, snap, <ReleasesBody view={releasesView(snap)} />);
      page("money", "Money", "money", theme, snap, <MoneyBody dashboard={DASHBOARD_FIXTURE} topups={DASHBOARD_FIXTURE.money.ok ? { asOf: DASHBOARD_FIXTURE.generatedAt, days: DASHBOARD_FIXTURE.money.data.days } : null} usage={snap.counts.protonsUsed7d} usageFreshness={mcFreshness(snap, "counts")} />);
      page("system", "System", "system", theme, snap, <SystemBody dashboard={DASHBOARD_FIXTURE}
        links={{ sentry: "https://sentry.io/", posthog: "https://us.posthog.com/", cloudwatch: "https://console.aws.amazon.com/cloudwatch/" }}
        reconciliation={consoleFrame(snap).reconciliation} sections={sections} />);
    }
    // States: stale + mismatch, partial (sources down), empty (pre-0567 loader, no one yet).
    const stale = v2Snapshot({}, {
      freshness: { ...V2_FRESHNESS, counts: { ...V2_FRESHNESS.counts, status: "stale", asOf: new Date(MC_FIXTURE_NOW - 3 * 3_600_000).toISOString() } },
      reconciliation: {
        checkedAt: new Date(MC_FIXTURE_NOW).toISOString(),
        metrics: [{ name: "Active today", classification: "independent", checkedAt: new Date(MC_FIXTURE_NOW).toISOString(), computed: 512, independent: 509, tolerance: 0, ok: false }],
      },
    });
    page("mission-stale", "Mission control", "mission-control", "light", stale, <MissionControlLive initial={stale} initialQuery={query} />);
    const partial = v2Snapshot({}, { partial: ["activity", "incidents", "email"], activity: [], incidents: [], releases: null });
    page("mission-partial", "Mission control", "mission-control", "light", partial, <MissionControlLive initial={partial} initialQuery={query} />);
    const empty = v1Snapshot({ search: "nobody" }, { incidents: [], activity: [] });
    page("mission-empty", "Mission control", "mission-control", "light", empty, <MissionControlLive initial={empty} initialQuery={query} />);
    page("releases-missing", "Releases", "releases", "light", empty, <ReleasesBody view={releasesView(empty)} />);
    expect(readFileSync(join(OUT!, "system-light.html"), "utf8")).toContain("DMG fetches");
  });
});
