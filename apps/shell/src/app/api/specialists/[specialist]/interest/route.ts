import "server-only";

import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { getSpecialistConfig } from "@/lib/specialists/config";

type RouteContext = { params: Promise<{ specialist: string }> };

export async function POST(_request: Request, context: RouteContext) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const { specialist: requestedSpecialist } = await context.params;
  const specialist = getSpecialistConfig(requestedSpecialist);
  if (!specialist || specialist.status !== "coming_soon") {
    return NextResponse.json({ error: "invalid_specialist" }, { status: 400 });
  }

  const { error } = await service.schema("atum").from("specialist_interest").upsert(
    { user_id: user.id, specialist: specialist.id },
    { onConflict: "user_id,specialist", ignoreDuplicates: true },
  );
  if (error) return NextResponse.json({ error: "interest_record_failed" }, { status: 500 });
  return NextResponse.json({ recorded: true });
}
