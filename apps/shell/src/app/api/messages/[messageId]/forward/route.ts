import "server-only";

import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";

export async function POST(request: Request, { params }: { params: Promise<{ messageId: string }> }) {
  const authClient = await createClient();
  const serviceClient = createServiceRoleClient();
  if (!authClient || !serviceClient) {
    return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  }

  const { data: authData } = await authClient.auth.getUser();
  const user = authData.user;
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const body = await request.json().catch(() => null) as { conversationId?: unknown } | null;
  if (typeof body?.conversationId !== "string") {
    return NextResponse.json({ error: "invalid_conversation" }, { status: 400 });
  }

  const { messageId } = await params;
  const targetConversationId = body.conversationId;
  const atum = serviceClient.schema("atum");
  const [{ data: source }, { data: memberships }] = await Promise.all([
    atum.from("messages").select("id, conversation_id, content, recalled_at").eq("id", messageId).maybeSingle(),
    atum
      .from("conversation_participants")
      .select("conversation_id")
      .eq("user_id", user.id).is("left_at", null)
      .in("conversation_id", [targetConversationId]),
  ]);

  const targetAllowed = (memberships ?? []).some((membership) => membership.conversation_id === targetConversationId);
  if (!source || !targetAllowed) return NextResponse.json({ error: "forbidden" }, { status: 403 });
  if (source.conversation_id === targetConversationId) {
    return NextResponse.json({ error: "same_conversation" }, { status: 409 });
  }

  const { data: sourceMembership } = await atum
    .from("conversation_participants")
    .select("id")
    .eq("conversation_id", source.conversation_id)
    .eq("user_id", user.id).is("left_at", null)
    .maybeSingle();
  if (!sourceMembership) return NextResponse.json({ error: "forbidden" }, { status: 403 });
  const { data: conversations } = await atum
    .from("conversations")
    .select("id, mode, kind")
    .in("id", [source.conversation_id, targetConversationId]);
  if ((conversations ?? []).length !== 2) return NextResponse.json({ error: "forbidden" }, { status: 403 });
  if (conversations?.some((conversation) => conversation.mode === "anonymous" || conversation.kind === "group")) {
    return NextResponse.json({ error: "feature_unavailable" }, { status: 409 });
  }
  if (source.recalled_at) return NextResponse.json({ error: "message_recalled" }, { status: 409 });

  const { data: forwarded, error: insertError } = await atum
    .from("messages")
    .insert({
      conversation_id: targetConversationId,
      sender_type: "user",
      sender_id: user.id,
      content: source.content,
      forwarded_from_message_id: source.id,
    })
    .select("id, conversation_id, sender_type, sender_id, content, kind, payload, created_at, recalled_at, reply_to_message_id, forwarded_from_message_id")
    .single();

  if (insertError) return NextResponse.json({ error: "forward_failed" }, { status: 500 });
  return NextResponse.json({ message: forwarded }, { status: 201 });
}
