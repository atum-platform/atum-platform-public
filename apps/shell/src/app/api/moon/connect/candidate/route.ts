import "server-only";

import { NextResponse } from "next/server";
import { appMatchEnabled, discoverExistingAppAccount } from "@/lib/app-match";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const headers = { "cache-control": "private, no-store" };

export async function POST() {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503, headers });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401, headers });
  if (!appMatchEnabled(process.env, user.id)) {
    return NextResponse.json({ error: "disabled" }, { status: 404, headers });
  }

  const result = await discoverExistingAppAccount({ user, service });
  if ("error" in result) {
    const status = result.error === "membership_inactive" ? 403 : 503;
    return NextResponse.json({ error: "match_unavailable" }, { status, headers });
  }
  return NextResponse.json(result, { headers });
}
