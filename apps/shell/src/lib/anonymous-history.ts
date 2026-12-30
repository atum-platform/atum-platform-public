export type AnonymousHistoryRow = {
  id: string;
  conversation_id: string;
  sender_key: string;
  is_self: boolean;
  content: string;
  kind: "text";
  created_at: string;
  recalled_at: string | null;
  reply_to_message_id: string | null;
  reply_sender_key: string | null;
  reply_is_self: boolean | null;
  reply_content: string | null;
  reply_recalled_at: string | null;
};

export function projectAnonymousHistory(descending: AnonymousHistoryRow[]) {
  return descending.map((row) => ({
    id: row.id,
    conversation_id: row.conversation_id,
    sender_key: row.sender_key,
    is_self: row.is_self,
    content: row.content,
    kind: "text" as const,
    created_at: row.created_at,
    recalled_at: row.recalled_at,
    reply_to_message_id: row.reply_to_message_id,
    reply: row.reply_to_message_id && row.reply_sender_key && row.reply_content !== null
      ? {
        id: row.reply_to_message_id,
        sender_key: row.reply_sender_key,
        is_self: row.reply_is_self === true,
        content: row.reply_content,
        recalled_at: row.reply_recalled_at,
      }
      : null,
  })).reverse();
}
