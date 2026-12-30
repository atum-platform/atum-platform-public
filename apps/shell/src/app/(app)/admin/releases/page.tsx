import { ReleasesBody } from "@/components/admin-v2/pages";
import { AdminShell, AutoRefresh } from "@/components/admin-v2/shell";
import { releasesView } from "@/lib/admin-v2-adapter";
import { loadFrame, openConsole } from "@/lib/admin-v2-server";
import { signOutAdmin, switchAdminAccount } from "@/app/admin/sign-in/actions";

export const dynamic = "force-dynamic";
export const metadata = { title: "Releases · Atum owner" };

export default async function ReleasesPage() {
  const { actor, service } = await openConsole();
  const { snapshot, frame } = await loadFrame(service);
  return (
    <AdminShell current="releases" title="Releases" accountLabel={actor.label}
      status={{ kind: "static", at: frame.generatedAt, note: "refreshes every minute" }} reconciliation={frame.reconciliation}
      navCounts={frame.navCounts} watch={frame.watch} renderedAt={Date.parse(frame.generatedAt)}
      signOutAction={signOutAdmin} switchAccountAction={switchAdminAccount}>
      <AutoRefresh />
      <ReleasesBody view={releasesView(snapshot)} />
    </AdminShell>
  );
}
