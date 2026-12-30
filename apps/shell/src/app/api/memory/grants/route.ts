import "server-only";

import { SetMemoryGrantRequestSchema } from "@atum/protocol";
import { NextResponse } from "next/server";

import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export async function POST(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const parsed = SetMemoryGrantRequestSchema.safeParse(await request.json().catch(() => null));
  if (!parsed.success) return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  const { data, error } = await service.schema("atum").rpc("set_app_memory_grant", {
    owner_id: user.id,
    target_app_slug: parsed.data.specialist,
    target_category: parsed.data.category,
    target_ceiling: parsed.data.sensitivity_ceiling,
  });
  if (error) return NextResponse.json({ error: "grant_update_failed" }, { status: 400 });
  return NextResponse.json({ grant: data });
}
