import "server-only";

import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import {
  serializeAnonymousMessage,
  type AnonymousMessageSource,
  type AnonymousParticipantSource,
} from "@/lib/anonymous-conversations";

const DEFAULT_RECALL_WINDOW_HOURS = 24;

function recallWindowHours() {
  const configured = Number(process.env.MESSAGE_RECALL_WINDOW_HOURS);
  return Number.isFinite(configured) && configured > 0 ? configured : DEFAULT_RECALL_WINDOW_HOURS;
}

export async function POST(_request: Request, { params }: { params: Promise<{ messageId: string }> }) {
  const authClient = await createClient();
  const serviceClient = createServiceRoleClient();
  if (!authClient || !serviceClient) {
    return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  }

  const { data: authData } = await authClient.auth.getUser();
  const user = authData.user;
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const { messageId } = await params;
  const atum = serviceClient.schema("atum");
  const { data: message, error: loadError } = await atum
    .from("messages")
    .select("id, conversation_id, sender_type, sender_id, content, kind, payload, metadata, created_at, recalled_at, reply_to_message_id, forwarded_from_message_id")
    .eq("id", messageId)
    .maybeSingle();

  if (loadError) return NextResponse.json({ error: "recall_failed" }, { status: 500 });
  if (!message) return NextResponse.json({ error: "not_found" }, { status: 404 });
  if (message.sender_type !== "user" || message.sender_id !== user.id) {
    return NextResponse.json({ error: "forbidden" }, { status: 403 });
  }
  const viewerUserId = user.id;
  const conversationId = message.conversation_id;
  const { data: conversation, error: conversationError } = await atum.from("conversations").select("mode, kind")
    .eq("id", conversationId).maybeSingle();

  if (conversationError || !conversation) return NextResponse.json({ error: "recall_failed" }, { status: 500 });
  if (conversation.kind === "group") return NextResponse.json({ error: "feature_unavailable" }, { status: 409 });

  async function responseMessage(source: AnonymousMessageSource) {
    if (conversation?.mode !== "anonymous") return source;
    const { data: participantRows, error } = await atum.from("conversation_participant_settings")
      .select("user_id, anon_key")
      .eq("conversation_id", conversationId);
    if (error || participantRows?.length !== 2) throw new Error("invalid_anonymous_participants");
    return serializeAnonymousMessage(source, viewerUserId, participantRows as AnonymousParticipantSource[]);
  }

  if (message.recalled_at) {
    return NextResponse.json({ message: await responseMessage(message as AnonymousMessageSource) });
  }

  const expiresAt = new Date(message.created_at).getTime() + recallWindowHours() * 60 * 60 * 1_000;
  if (Date.now() > expiresAt) {
    return NextResponse.json({ error: "recall_window_expired" }, { status: 409 });
  }

  const { data: recalled, error: updateError } = await atum
    .from("messages")
    .update({ content: "", recalled_at: new Date().toISOString() })
    .eq("id", messageId)
    .eq("sender_id", user.id)
    .select("id, conversation_id, sender_type, sender_id, content, kind, payload, metadata, created_at, recalled_at, reply_to_message_id, forwarded_from_message_id")
    .single();

  if (updateError) return NextResponse.json({ error: "recall_failed" }, { status: 500 });
  return NextResponse.json({ message: await responseMessage(recalled as AnonymousMessageSource) });
}
