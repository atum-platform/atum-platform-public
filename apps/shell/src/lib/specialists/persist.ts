import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
export const specialistMessageColumns = "id, conversation_id, sender_type, sender_id, content, kind, payload, metadata, created_at, recalled_at, reply_to_message_id, forwarded_from_message_id";

export async function postPlatformSpecialistText(input: {
  service: SupabaseClient;
  conversationId: string;
  specialist: string;
  requestedMessageId: string;
  text: string;
  metadata?: Record<string, unknown>;
  replyToMessageId?: string | null;
}) {
  const id = UUID_PATTERN.test(input.requestedMessageId) ? input.requestedMessageId : crypto.randomUUID();
  const atum = input.service.schema("atum");
  const { data, error } = await atum.from("messages").insert({
    id,
    conversation_id: input.conversationId,
    sender_type: "specialist",
    sender_id: input.specialist,
    content: input.text,
    metadata: input.metadata ?? {},
    kind: "text",
    payload: null,
    reply_to_message_id: input.replyToMessageId ?? null,
  }).select(specialistMessageColumns).single();
  if (!error && data) return data;
  if (error?.code === "23505") {
    const { data: existing } = await atum.from("messages").select(specialistMessageColumns).eq("id", id).maybeSingle();
    if (existing?.conversation_id === input.conversationId && existing.sender_id === input.specialist) return existing;
    const turnId = typeof input.metadata?.turn_id === "string" ? input.metadata.turn_id : null;
    if (turnId) {
      const { data: existingTurn } = await atum.from("messages").select(specialistMessageColumns)
        .eq("conversation_id", input.conversationId).eq("sender_type", "specialist").eq("sender_id", input.specialist)
        .contains("metadata", { turn_id: turnId }).limit(1).maybeSingle();
      if (existingTurn) return existingTurn;
    }
    const mentionMessageId = typeof input.metadata?.mention_message_id === "string" ? input.metadata.mention_message_id : null;
    const assistantOf = typeof input.metadata?.assistant_of === "string" ? input.metadata.assistant_of : null;
    if (mentionMessageId && assistantOf) {
      const { data: existingMention } = await atum.from("messages").select(specialistMessageColumns)
        .eq("conversation_id", input.conversationId).eq("sender_type", "specialist").eq("sender_id", input.specialist)
        .contains("metadata", { assistant_of: assistantOf, mention_message_id: mentionMessageId }).limit(1).maybeSingle();
      if (existingMention) return existingMention;
    }
  }
  throw new Error("specialist_message_persist_failed", { cause: error });
}
