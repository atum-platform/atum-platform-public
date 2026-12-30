import "server-only";

import { NextResponse } from "next/server";
import { accountMembershipEnabled, ensureAccountMembership, membershipErrorStatus } from "@/lib/account-membership";
import { ensureIdentity } from "@/lib/identity";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export async function POST() {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  let membership = null;
  if (accountMembershipEnabled()) {
    const membershipResult = await ensureAccountMembership(user, service);
    if ("error" in membershipResult) {
      return NextResponse.json(
        { error: membershipResult.error },
        { status: membershipErrorStatus(membershipResult.error) },
      );
    }
    membership = membershipResult.membership;
  }
  const result = await ensureIdentity(user, service);
  return "error" in result
    ? NextResponse.json(result, { status: 500 })
    : NextResponse.json({ ...result, ...(membership ? { membership } : {}) }, { status: 200 });
}
