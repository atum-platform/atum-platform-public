import "server-only";

import { NextResponse } from "next/server";
import { consumeUserSearch } from "@/lib/rate-limit";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { normalizeExactPhoneQuery } from "@/lib/phone";

export async function POST(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const limit = await consumeUserSearch(service, user.id).catch(() => null);
  if (!limit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503 });
  if (!limit.allowed) {
    return NextResponse.json({ error: "rate_limited" }, { status: 429, headers: { "retry-after": String(limit.retryAfterSeconds) } });
  }
  const body = await request.json().catch(() => null) as { query?: unknown } | null;
  if (typeof body?.query !== "string" || !body.query.trim() || body.query.length > 80) {
    return NextResponse.json({ error: "invalid_query" }, { status: 400 });
  }
  const phone = normalizeExactPhoneQuery(body.query);
  const functionName = phone ? "lookup_phone" : "lookup_handle";
  const query = phone ?? body.query.trim().toLowerCase().replace(/^@/, "");
  const { data, error } = await service.schema("atum").rpc(functionName, { query });
  if (error) return NextResponse.json({ error: "search_failed" }, { status: 500 });
  const match = data?.[0];
  return NextResponse.json({ user: match ? { user_id: match.user_id, display_name: match.display_name, handle: match.handle } : null });
}
