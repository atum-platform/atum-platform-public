import "server-only";

import { NextResponse } from "next/server";

import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export async function DELETE(_request: Request, context: { params: Promise<{ memoryId: string }> }) {
  const { memoryId } = await context.params;
  if (!UUID_PATTERN.test(memoryId)) return NextResponse.json({ error: "invalid_memory" }, { status: 400 });
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const atum = service.schema("atum");
  const { data: memory } = await atum.from("memory_entries").select("id").eq("id", memoryId).eq("user_id", user.id).maybeSingle();
  if (!memory) return NextResponse.json({ error: "not_found" }, { status: 404 });
  const { error } = await atum.from("memory_entries").delete().eq("id", memoryId).eq("user_id", user.id);
  if (error) return NextResponse.json({ error: "memory_delete_failed" }, { status: 500 });
  return new NextResponse(null, { status: 204 });
}
