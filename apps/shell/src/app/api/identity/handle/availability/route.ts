import "server-only";

import { NextResponse } from "next/server";
import { consumeHandleAvailability } from "@/lib/rate-limit";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const HANDLE_PATTERN = /^[a-z0-9][a-z0-9-]{2,31}$/;

export async function GET(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const limit = await consumeHandleAvailability(service, user.id).catch(() => null);
  if (!limit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503 });
  if (!limit.allowed) return NextResponse.json({ error: "rate_limited" }, {
    status: 429, headers: { "retry-after": String(limit.retryAfterSeconds) },
  });

  const handle = new URL(request.url).searchParams.get("handle") ?? "";
  if (!HANDLE_PATTERN.test(handle)) return NextResponse.json({ available: false, reason: "invalid" });
  const atum = service.schema("atum");
  const [{ data: reserved, error: reservedError }, { data: owner, error: ownerError }] = await Promise.all([
    atum.from("reserved_handles").select("handle").eq("handle", handle).maybeSingle(),
    atum.from("handles").select("handle_customized,last_handle_change_at").eq("user_id", user.id).single(),
  ]);
  if (reservedError || ownerError) return NextResponse.json({ error: "availability_failed" }, { status: 500 });
  if (reserved) return NextResponse.json({ available: false, reason: "reserved" });
  if (owner.handle_customized && owner.last_handle_change_at
    && Date.parse(owner.last_handle_change_at) > Date.now() - 30 * 24 * 60 * 60 * 1000) {
    return NextResponse.json({ available: false, reason: "cooldown" });
  }
  const { data: existing, error } = await atum.from("handles").select("user_id").eq("handle", handle).maybeSingle();
  if (error) return NextResponse.json({ error: "availability_failed" }, { status: 500 });
  return NextResponse.json(existing ? { available: false, reason: "taken" } : { available: true });
}
