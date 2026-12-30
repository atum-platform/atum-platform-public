import "server-only";

import { NextResponse } from "next/server";

import { claimSpecialistTurnJob, processSpecialistTurnJob } from "@/lib/specialists/dispatch";
import { resolveAppRegistration } from "@/lib/app-registration";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export const runtime = "nodejs";
export const maxDuration = 180;

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export async function POST(request: Request, context: { params: Promise<{ specialist: string }> }) {
  const { specialist: rawSpecialist } = await context.params;
  const specialist = rawSpecialist.toLowerCase();

  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const registration = await resolveAppRegistration(specialist, service);
  if (registration.status !== "ready") return NextResponse.json({ error: registration.status }, { status: registration.status === "temporarily_unavailable" ? 503 : 403 });
  if (!registration.registration.ordinaryProfile) return NextResponse.json({ error: "specialist_unavailable" }, { status: 403 });

  const body = await request.json().catch(() => null) as { message_id?: unknown; retry?: unknown } | null;
  const messageId = typeof body?.message_id === "string" ? body.message_id : "";
  if (!UUID_PATTERN.test(messageId) || (body?.retry !== undefined && typeof body.retry !== "boolean")) {
    return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  }

  const atum = service.schema("atum");
  const { data: source } = await atum.from("messages")
    .select("id, sender_type, sender_id, metadata").eq("id", messageId).maybeSingle();
  const dispatch = source?.metadata?.specialist_dispatch as { specialist?: unknown } | undefined;
  if (source?.sender_type !== "user" || source.sender_id !== user.id || dispatch?.specialist !== specialist) {
    return NextResponse.json({ error: "forbidden" }, { status: 403 });
  }

  if (body?.retry === true) {
    const { data: retried, error } = await atum.rpc("retry_specialist_turn_job", {
      target_message_id: messageId,
      target_specialist: specialist,
    });
    if (error) return NextResponse.json({ error: "dispatch_unavailable" }, { status: 503 });
    if (retried !== true) return NextResponse.json({ error: "retry_not_available" }, { status: 409 });
  }
  let job;
  try {
    job = await claimSpecialistTurnJob(service, messageId, specialist);
  } catch {
    return NextResponse.json({ error: "dispatch_unavailable" }, { status: 503 });
  }
  if (!job) return NextResponse.json({ state: "already_claimed" }, { status: 202 });

  const state = await processSpecialistTurnJob(service, job);
  return NextResponse.json({ state }, { status: state === "completed" ? 200 : 202 });
}
