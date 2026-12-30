import { MissionControlLive } from "@/components/admin-v2/mission-control";
import { AdminShell } from "@/components/admin-v2/shell";
import { missionControlStatus } from "@/lib/admin-v2-view";
import { parseMcQuery } from "@/lib/admin-mission-control-view";
import { loadFrame, openConsole } from "@/lib/admin-v2-server";
import { signOutAdmin, switchAdminAccount } from "@/app/admin/sign-in/actions";

export const dynamic = "force-dynamic";
export const metadata = { title: "Mission control · Atum owner" };

// The owner console's landing page. Same gate as the rest of /admin, rechecked per
// request; anyone else gets the same content-free 404 before any data is read.
export default async function MissionControlPage({ searchParams }: {
  searchParams: Promise<Record<string, string | string[] | undefined>>;
}) {
  const { actor, service } = await openConsole();
  const query = parseMcQuery(await searchParams);
  const { snapshot, frame } = await loadFrame(service, query);
  return (
    <AdminShell current="mission-control" title="Mission control" accountLabel={actor.label}
      status={missionControlStatus(frame.generatedAt, snapshot.freshness?.activity?.status, false)} reconciliation={frame.reconciliation}
      navCounts={frame.navCounts} watch={frame.watch} renderedAt={Date.parse(frame.generatedAt)}
      signOutAction={signOutAdmin} switchAccountAction={switchAdminAccount}>
      <MissionControlLive initial={snapshot} initialQuery={query} />
    </AdminShell>
  );
}
