import "server-only";

import { NextResponse } from "next/server";

import { deliverMentionQueues } from "@/lib/specialists/mention-delivery";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const maxDuration = 180;

export async function POST(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const [{ data: { user } }, { data: { session } }] = await Promise.all([auth.auth.getUser(), auth.auth.getSession()]);
  if (!user || !session?.access_token) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const result = await deliverMentionQueues({
    actorUserId: user.id, accessToken: session.access_token, requestUrl: request.url, service, actor: auth,
  });
  if (result.unavailable) return NextResponse.json({ error: "mention_claim_failed" }, { status: 503 });
  return NextResponse.json({ claimed: result.claimed, completed: result.completed });
}
