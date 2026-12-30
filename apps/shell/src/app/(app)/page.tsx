import { ShellLayout } from "@/components/shell-layout";
import { AccountIdentityGate } from "@/components/account-identity-gate";
import { MoonConnectCard } from "@/components/moon-connect-card";
import { createWorkspaceCapabilitySnapshot } from "@/lib/specialists/capabilities";
import { specialistRoster } from "@/lib/specialists/config";
import { appMatchEnabled } from "@/lib/app-match";
import { createClient } from "@/lib/supabase/server";

export default async function HomePage() {
  const auth = await createClient();
  const { data: { user } } = auth ? await auth.auth.getUser() : { data: { user: null } };
  const capabilitySnapshots = Object.fromEntries(
    specialistRoster.map((specialist) => [specialist.id, createWorkspaceCapabilitySnapshot(specialist, { actionsEnabled: false })]),
  );
  return (
    <AccountIdentityGate>
      <>
        <MoonConnectCard enabled={appMatchEnabled(process.env, user?.id)} />
        <ShellLayout capabilitySnapshots={capabilitySnapshots} />
      </>
    </AccountIdentityGate>
  );
}
