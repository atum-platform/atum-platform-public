import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { InviteRedeemer } from "./redeemer";

export default async function InvitePage({ params }: { params: Promise<{ token: string }> }) {
  const { token } = await params;
  const auth = await createClient();
  const { data: { user } } = auth ? await auth.auth.getUser() : { data: { user: null } };
  if (!user) redirect(`/login?invite=${encodeURIComponent(token)}`);
  return <InviteRedeemer token={token} />;
}
