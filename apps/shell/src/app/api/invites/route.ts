import "server-only";

import { randomBytes } from "node:crypto";
import { NextResponse } from "next/server";
import { ensureIdentity } from "@/lib/identity";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { consumeInviteCreate } from "@/lib/rate-limit";

async function context() {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return null;
  const { data: { user } } = await auth.auth.getUser();
  return user ? { service, user } : null;
}

export async function GET(request: Request) {
  const current = await context();
  if (!current) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const { data, error } = await current.service.schema("atum").from("invites")
    .select("id, token, max_uses, use_count, expires_at, created_at")
    .eq("inviter_user_id", current.user.id).order("created_at", { ascending: false }).limit(20);
  if (error) return NextResponse.json({ error: "invite_load_failed" }, { status: 500 });
  const now = Date.now();
  const invite = (data ?? []).find((item) => (!item.expires_at || Date.parse(item.expires_at) > now) && (item.max_uses === 0 || item.use_count < item.max_uses));
  return NextResponse.json({ invite: invite ?? null, url: invite ? `${new URL(request.url).origin}/invite/${invite.token}` : null });
}

export async function POST(request: Request) {
  const current = await context();
  if (!current) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const { service, user } = current;
  const limit = await consumeInviteCreate(service, user.id).catch(() => null);
  if (!limit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503 });
  if (!limit.allowed) return NextResponse.json({ error: "rate_limited" }, {
    status: 429, headers: { "retry-after": String(limit.retryAfterSeconds) },
  });
  const identity = await ensureIdentity(user, service);
  if ("error" in identity) return NextResponse.json(identity, { status: 500 });
  const body = await request.json().catch(() => ({})) as { max_uses?: unknown; expires_at?: unknown };
  const maxUses = typeof body.max_uses === "number" && Number.isInteger(body.max_uses) && body.max_uses >= 0 ? body.max_uses : 0;
  const expiresAt = typeof body.expires_at === "string" && !Number.isNaN(Date.parse(body.expires_at)) ? body.expires_at : null;
  const token = randomBytes(32).toString("base64url");
  const { data, error } = await service.schema("atum").from("invites")
    .insert({ inviter_user_id: user.id, token, max_uses: maxUses, expires_at: expiresAt })
    .select("id, token, max_uses, use_count, expires_at, created_at").single();
  if (error) return NextResponse.json({ error: "invite_create_failed" }, { status: 500 });
  return NextResponse.json({ invite: data, url: `${new URL(request.url).origin}/invite/${token}` }, { status: 201 });
}
