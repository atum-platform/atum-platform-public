import "server-only";

import { NextResponse } from "next/server";

import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export async function GET() {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const atum = service.schema("atum");
  const [{ data: entries, error: entryError }, { data: grants, error: grantError }, { data: accesses, error: accessError }, { data: apps, error: appError }] = await Promise.all([
    atum.from("memory_entries").select("id, content, category, sensitivity, source_app_id, source_specialist, source_kind, source_date, created_at")
      .eq("user_id", user.id).order("created_at", { ascending: false }).limit(200),
    atum.from("app_memory_grants").select("app_id, category, sensitivity_ceiling, grant_version, granted_at, revoked_at")
      .eq("user_id", user.id),
    atum.from("memory_accesses").select("entry_id, target_app_id, category, grant_version, read_at")
      .eq("user_id", user.id).order("read_at", { ascending: false }).limit(500),
    atum.from("apps").select("id, slug, display_name, verification_tier, status").neq("slug", "legacy"),
  ]);
  if (entryError || grantError || accessError || appError) {
    return NextResponse.json({ error: "memory_load_failed" }, { status: 500 });
  }
  return NextResponse.json({ entries: entries ?? [], grants: grants ?? [], accesses: accesses ?? [], apps: apps ?? [] });
}
