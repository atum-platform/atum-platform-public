import "server-only";

import { IntroductionDecisionRequestSchema, IntroductionDecisionResponseSchema } from "@atum/protocol";
import { NextResponse } from "next/server";

import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export async function POST(request: Request, context: { params: Promise<{ introductionId: string }> }) {
  const { introductionId } = await context.params;
  if (!UUID_PATTERN.test(introductionId)) return NextResponse.json({ error: "invalid_introduction" }, { status: 400 });
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const parsed = IntroductionDecisionRequestSchema.safeParse(await request.json().catch(() => null));
  if (!parsed.success) return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  const { data, error } = await service.schema("atum").rpc("decide_introduction", {
    target_introduction_id: introductionId,
    target_user_id: user.id,
    target_decision: parsed.data.decision,
    share_memory: parsed.data.share_memory,
  });
  if (error) return NextResponse.json({ error: "introduction_update_failed" }, { status: 400 });
  const response = IntroductionDecisionResponseSchema.safeParse(data);
  if (!response.success) return NextResponse.json({ error: "introduction_not_found" }, { status: 404 });
  return NextResponse.json(response.data);
}
