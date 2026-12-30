import "server-only";

import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const REPORT_REASONS = new Set(["harassment", "spam", "unsafe", "other"]);

type SafetyRequest = {
  action?: unknown;
  blocked?: unknown;
  client_report_id?: unknown;
  reason?: unknown;
  note?: unknown;
  message_id?: unknown;
  auto_block?: unknown;
};

export async function POST(request: Request, context: { params: Promise<{ conversationId: string }> }) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const { conversationId } = await context.params;
  if (!UUID_PATTERN.test(conversationId)) {
    return NextResponse.json({ error: "invalid_conversation" }, { status: 400 });
  }
  const body = await request.json().catch(() => null) as SafetyRequest | null;
  const atum = service.schema("atum");

  if (body?.action === "block" && typeof body.blocked === "boolean") {
    const { data, error } = await atum.rpc("set_conversation_block", {
      actor_user_id: user.id,
      target_conversation_id: conversationId,
      should_block: body.blocked,
    });
    if (error) return NextResponse.json({ error: "safety_change_failed" }, { status: 500 });
    if (!data) return NextResponse.json({ error: "forbidden" }, { status: 403 });
    await atum.rpc("broadcast_anonymous_safety_state", {
      target_conversation_id: conversationId,
    });
    return NextResponse.json(data);
  }

  if (body?.action === "report") {
    const clientReportId = typeof body.client_report_id === "string" ? body.client_report_id : "";
    const reason = typeof body.reason === "string" ? body.reason : "";
    const note = body.note === undefined || body.note === null
      ? null
      : typeof body.note === "string" ? body.note.trim() || null : "";
    const messageId = body.message_id === undefined || body.message_id === null
      ? null
      : typeof body.message_id === "string" ? body.message_id : "";
    const autoBlock = body.auto_block === undefined ? true : body.auto_block;
    if (!UUID_PATTERN.test(clientReportId)
      || !REPORT_REASONS.has(reason)
      || note === ""
      || (note !== null && note.length > 2000)
      || (messageId !== null && !UUID_PATTERN.test(messageId))
      || typeof autoBlock !== "boolean") {
      return NextResponse.json({ error: "invalid_report" }, { status: 400 });
    }

    const { data, error } = await atum.rpc("report_conversation", {
      actor_user_id: user.id,
      target_conversation_id: conversationId,
      requested_report_id: clientReportId,
      report_reason: reason,
      report_note: note,
      target_message_id: messageId,
      auto_block: autoBlock,
    });
    if (error?.code === "23505" || error?.message?.includes("report_idempotency_conflict")) {
      return NextResponse.json({ error: "idempotency_conflict" }, { status: 409 });
    }
    if (error?.message?.includes("invalid_report")) {
      return NextResponse.json({ error: "invalid_report" }, { status: 400 });
    }
    if (error) return NextResponse.json({ error: "report_failed" }, { status: 500 });
    if (!data) return NextResponse.json({ error: "forbidden" }, { status: 403 });
    await atum.rpc("broadcast_anonymous_safety_state", {
      target_conversation_id: conversationId,
    });
    return NextResponse.json(data, { status: 201 });
  }

  return NextResponse.json({ error: "invalid_safety_change" }, { status: 400 });
}
