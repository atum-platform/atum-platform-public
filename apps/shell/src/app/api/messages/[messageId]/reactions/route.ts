import "server-only";

import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const reactionColumns = "id, message_id, user_id, emoji, created_at";

export async function POST(request: Request, context: { params: Promise<{ messageId: string }> }) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });
  const { messageId } = await context.params;
  const body = await request.json().catch(() => null) as { emoji?: unknown } | null;
  const emoji = typeof body?.emoji === "string" ? body.emoji.trim() : "";
  if (!UUID_PATTERN.test(messageId) || !emoji || emoji.length > 16) {
    return NextResponse.json({ error: "invalid_reaction" }, { status: 400 });
  }

  const atum = service.schema("atum");
  const { data: message } = await atum.from("messages").select("conversation_id").eq("id", messageId).maybeSingle();
  if (!message) return NextResponse.json({ error: "not_found" }, { status: 404 });
  const { data: membership } = await atum.from("conversation_participants").select("id")
    .eq("conversation_id", message.conversation_id).eq("participant_type", "user").eq("user_id", user.id).is("left_at", null).maybeSingle();
  if (!membership) return NextResponse.json({ error: "forbidden" }, { status: 403 });
  const { data: conversation } = await atum.from("conversations").select("mode, kind")
    .eq("id", message.conversation_id).maybeSingle();
  if (conversation?.mode === "anonymous" || conversation?.kind === "group") {
    return NextResponse.json({ error: "feature_unavailable" }, { status: 409 });
  }

  const { data: existing } = await atum.from("message_reactions").select(reactionColumns)
    .eq("message_id", messageId).eq("user_id", user.id).eq("emoji", emoji).maybeSingle();
  if (existing) {
    const { error } = await atum.from("message_reactions").delete().eq("id", existing.id);
    if (error) return NextResponse.json({ error: "reaction_failed" }, { status: 500 });
    return NextResponse.json({ active: false, reaction: null });
  }

  const { data, error } = await atum.from("message_reactions")
    .insert({ message_id: messageId, user_id: user.id, emoji })
    .select(reactionColumns).single();
  if (error?.code === "23505") {
    const { data: raced } = await atum.from("message_reactions").select(reactionColumns)
      .eq("message_id", messageId).eq("user_id", user.id).eq("emoji", emoji).maybeSingle();
    if (raced) return NextResponse.json({ active: true, reaction: raced });
  }
  if (error || !data) return NextResponse.json({ error: "reaction_failed" }, { status: 500 });
  return NextResponse.json({ active: true, reaction: data }, { status: 201 });
}
