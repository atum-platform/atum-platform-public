import "server-only";

import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export async function POST(request: Request, context: { params: Promise<{ conversationId: string }> }) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const { conversationId } = await context.params;
  if (!UUID_PATTERN.test(conversationId)) return NextResponse.json({ error: "invalid_conversation" }, { status: 400 });

  const body = await request.json().catch(() => null) as {
    action?: unknown;
    archived?: unknown;
    muted?: unknown;
  } | null;
  const now = new Date().toISOString();
  const participantUpdate = body?.action === "read"
    ? { read_at: now }
    : body?.action === "archive" && typeof body.archived === "boolean"
      ? { archived_at: body.archived ? now : null }
      : null;
  const settingsUpdate = body?.action === "mute" && typeof body.muted === "boolean"
    ? { muted_at: body.muted ? now : null }
    : body?.action === "clear"
      ? { cleared_at: now }
      : null;
  if (!participantUpdate && !settingsUpdate) {
    return NextResponse.json({ error: "invalid_state_change" }, { status: 400 });
  }

  const atum = service.schema("atum");
  const [{ data: membership }, { data: conversation }] = await Promise.all([
    atum.from("conversation_participants").select("id")
      .eq("conversation_id", conversationId)
      .eq("participant_type", "user")
      .eq("user_id", user.id).is("left_at", null)
      .maybeSingle(),
    atum.from("conversations").select("mode, kind").eq("id", conversationId).maybeSingle(),
  ]);
  if (!membership || !conversation) return NextResponse.json({ error: "forbidden" }, { status: 403 });

  if (conversation.kind === "group") return NextResponse.json({ error: "feature_unavailable" }, { status: 409 });

  if (participantUpdate) {
    const { data, error } = await atum.from("conversation_participants")
      .update(participantUpdate)
      .eq("conversation_id", conversationId)
      .eq("participant_type", "user")
      .eq("user_id", user.id).is("left_at", null)
      .select("read_at, archived_at")
      .maybeSingle();
    if (error || !data) return NextResponse.json({ error: "state_change_failed" }, { status: 500 });
    return NextResponse.json(data);
  }

  const { data: existing, error: settingsLoadError } = await atum
    .from("conversation_participant_settings")
    .select("anon_key")
    .eq("conversation_id", conversationId)
    .eq("user_id", user.id)
    .maybeSingle();
  if (settingsLoadError || (conversation.mode === "anonymous" && !existing?.anon_key)) {
    return NextResponse.json({ error: "state_change_failed" }, { status: 500 });
  }

  const mutation = existing
    ? atum.from("conversation_participant_settings")
      .update(settingsUpdate!)
      .eq("conversation_id", conversationId)
      .eq("user_id", user.id)
    : atum.from("conversation_participant_settings")
      .insert({ conversation_id: conversationId, user_id: user.id, ...settingsUpdate! });
  const { data, error } = await mutation.select("muted_at, cleared_at").single();
  if (error || !data) return NextResponse.json({ error: "state_change_failed" }, { status: 500 });
  return NextResponse.json(data);
}
