import { MoneyBody } from "@/components/admin-v2/pages";
import { AdminShell, AutoRefresh } from "@/components/admin-v2/shell";
import { mcFreshness } from "@/lib/admin-v2-adapter";
import { loadMissionControlTopups } from "@/lib/admin-mission-control";
import { loadAdminDashboard } from "@/lib/admin-dashboard";
import { loadFrame, openConsole } from "@/lib/admin-v2-server";
import { signOutAdmin, switchAdminAccount } from "@/app/admin/sign-in/actions";

export const dynamic = "force-dynamic";
export const metadata = { title: "Money · Atum owner" };

export default async function MoneyPage() {
  const { actor, service } = await openConsole();
  const [{ frame, snapshot }, dashboard, topups] = await Promise.all([
    loadFrame(service), loadAdminDashboard(service), loadMissionControlTopups(service),
  ]);
  return (
    <AdminShell current="money" title="Money" accountLabel={actor.label}
      status={{ kind: "static", at: dashboard.generatedAt, note: "refreshes every minute" }} reconciliation={frame.reconciliation}
      navCounts={frame.navCounts} watch={frame.watch} renderedAt={Date.parse(frame.generatedAt)}
      signOutAction={signOutAdmin} switchAccountAction={switchAdminAccount}>
      <AutoRefresh />
      <MoneyBody dashboard={dashboard} topups={topups} usage={snapshot.counts.protonsUsed7d} usageFreshness={mcFreshness(snapshot, "counts")} />
    </AdminShell>
  );
}
