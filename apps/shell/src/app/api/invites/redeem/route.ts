import "server-only";

import { NextResponse } from "next/server";
import { ensureIdentity } from "@/lib/identity";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export async function POST(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const body = await request.json().catch(() => null) as { token?: unknown } | null;
  if (typeof body?.token !== "string" || body.token.length < 32 || body.token.length > 128) {
    return NextResponse.json({ error: "invalid_token" }, { status: 400 });
  }
  const identity = await ensureIdentity(user, service);
  if ("error" in identity) return NextResponse.json(identity, { status: 500 });
  const { data, error } = await service.schema("atum").rpc("redeem_personal_invite", {
    invite_token: body.token,
    redeemer_id: user.id,
  });
  if (error) return NextResponse.json({ error: "redeem_failed" }, { status: 500 });
  const result = data?.[0] as { status: string; conversation_id: string | null } | undefined;
  if (!result) return NextResponse.json({ error: "redeem_failed" }, { status: 500 });
  const statusCode = result.status === "redeemed" ? 200 : result.status === "not_found" ? 404 : 409;
  return NextResponse.json(result, { status: statusCode });
}
