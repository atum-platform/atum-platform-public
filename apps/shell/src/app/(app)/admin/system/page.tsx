import { SystemBody } from "@/components/admin-v2/pages";
import { AdminShell, AutoRefresh } from "@/components/admin-v2/shell";
import { adminToolLinks, loadAdminDashboard } from "@/lib/admin-dashboard";
import { mcFreshness, releasesView, reportFreshness } from "@/lib/admin-v2-adapter";
import { loadFrame, openConsole } from "@/lib/admin-v2-server";
import { signOutAdmin, switchAdminAccount } from "@/app/admin/sign-in/actions";

export const dynamic = "force-dynamic";
export const metadata = { title: "System · Atum owner" };

export default async function SystemPage() {
  const { actor, service } = await openConsole();
  const [{ snapshot, frame }, dashboard] = await Promise.all([loadFrame(service), loadAdminDashboard(service)]);
  const releases = releasesView(snapshot);
  // Every source the console reads, with its age and state: the trust table.
  const sections = [
    { name: "Live counts", freshness: mcFreshness(snapshot, "counts") },
    { name: "People", freshness: mcFreshness(snapshot, "people") },
    { name: "Emails", freshness: mcFreshness(snapshot, "email") },
    { name: "Activity", freshness: mcFreshness(snapshot, "activity") },
    { name: "Watchdog", freshness: mcFreshness(snapshot, "incidents") },
    { name: "Downloads", freshness: releases.downloads },
    { name: "Installs", freshness: releases.installations },
    { name: "First launches", freshness: releases.firstLaunches },
    { name: "Crash-free", freshness: releases.crashFreeFreshness },
    { name: "Money report", freshness: reportFreshness(dashboard, "money") },
    { name: "Assistants report", freshness: reportFreshness(dashboard, "assistants") },
    { name: "Health report", freshness: reportFreshness(dashboard, "health") },
    { name: "Apps report", freshness: reportFreshness(dashboard, "apps") },
    { name: "Users report", freshness: reportFreshness(dashboard, "users") },
  ];
  return (
    <AdminShell current="system" title="System" accountLabel={actor.label}
      status={{ kind: "static", at: dashboard.generatedAt, note: "refreshes every minute" }} reconciliation={frame.reconciliation}
      navCounts={frame.navCounts} watch={frame.watch} renderedAt={Date.parse(frame.generatedAt)}
      signOutAction={signOutAdmin} switchAccountAction={switchAdminAccount}>
      <AutoRefresh />
      <SystemBody dashboard={dashboard} links={adminToolLinks()} reconciliation={frame.reconciliation} sections={sections} />
    </AdminShell>
  );
}
