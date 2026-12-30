export type AnonymousMessageWire = {
  id: string;
  conversation_id: string;
  sender_key: string;
  is_self?: boolean;
  content: string;
  kind: "text";
  created_at: string;
  recalled_at: string | null;
  reply_to_message_id: string | null;
  reply?: {
    id: string;
    sender_key: string;
    is_self: boolean;
    content: string;
    recalled_at: string | null;
  } | null;
};

export type AnonymousChatMessage = {
  id: string;
  conversation_id: string;
  sender_type: "human";
  sender_id: string;
  content: string;
  kind: "text";
  payload: null;
  metadata: Record<string, never>;
  created_at: string;
  recalled_at: string | null;
  reply_to_message_id: string | null;
  forwarded_from_message_id: null;
};

export function anonymousMessageToChat(
  message: AnonymousMessageWire,
  viewerUserId: string,
  ownSenderKey: string,
): AnonymousChatMessage {
  return {
    id: message.id,
    conversation_id: message.conversation_id,
    sender_type: "human",
    sender_id: (message.is_self ?? message.sender_key === ownSenderKey) ? viewerUserId : message.sender_key,
    content: message.content,
    kind: "text",
    payload: null,
    metadata: {},
    created_at: message.created_at,
    recalled_at: message.recalled_at,
    reply_to_message_id: message.reply_to_message_id,
    forwarded_from_message_id: null,
  };
}

export function anonymousReplyToQuote(
  message: AnonymousMessageWire,
  viewerUserId: string,
  ownSenderKey: string,
) {
  if (!message.reply) return null;
  return {
    id: message.reply.id,
    sender_id: message.reply.is_self || message.reply.sender_key === ownSenderKey
      ? viewerUserId
      : message.reply.sender_key,
    content: message.reply.content,
    recalled_at: message.reply.recalled_at,
  };
}
