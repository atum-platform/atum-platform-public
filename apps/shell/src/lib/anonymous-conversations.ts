export type AnonymousParticipantSource = {
  user_id: string;
  anon_key: string | null;
};

export type AnonymousMessageSource = {
  id: string;
  conversation_id: string;
  sender_type: "user" | "specialist" | "assistant" | "human";
  sender_id: string;
  content: string;
  kind: string;
  payload: unknown;
  metadata: Record<string, unknown>;
  created_at: string;
  recalled_at: string | null;
  reply_to_message_id: string | null;
  forwarded_from_message_id: string | null;
};

export type AnonymousMessage = {
  id: string;
  conversation_id: string;
  sender_key: string;
  is_self: boolean;
  content: string;
  kind: "text";
  created_at: string;
  recalled_at: string | null;
  reply_to_message_id: string | null;
};

export type AnonymousConversationSource = {
  id: string;
  mode: "anonymous";
  policy_id: string;
  created_at: string;
  updated_at: string;
};

export type AnonymousViewerState = {
  muted_at: string | null;
  cleared_at: string | null;
  blocked_by_viewer: boolean;
  has_any_block: boolean;
};

function participantKey(
  participants: AnonymousParticipantSource[],
  senderId: string,
) {
  const matches = participants.filter((participant) => participant.user_id === senderId);
  const match = matches[0];
  if (matches.length !== 1 || !match?.anon_key) {
    throw new Error("invalid_anonymous_participant");
  }
  return match.anon_key;
}

/**
 * The only supported anonymous-message wire projection.
 *
 * This is an allowlist construction on purpose: never spread a database row
 * here. sender_id, participant UUIDs, handles, display identity, assistant
 * metadata, payloads, and provenance must remain server-only.
 */
export function serializeAnonymousMessage(
  message: AnonymousMessageSource,
  viewerUserId: string,
  participants: AnonymousParticipantSource[],
): AnonymousMessage {
  if (message.sender_type !== "user"
    || message.kind !== "text"
    || message.payload !== null
    || message.forwarded_from_message_id !== null) {
    throw new Error("invalid_anonymous_message");
  }

  return {
    id: message.id,
    conversation_id: message.conversation_id,
    sender_key: participantKey(participants, message.sender_id),
    is_self: message.sender_id === viewerUserId,
    content: message.recalled_at ? "" : message.content,
    kind: "text",
    created_at: message.created_at,
    recalled_at: message.recalled_at,
    reply_to_message_id: message.reply_to_message_id,
  };
}

export function serializeAnonymousConversation(input: {
  conversation: AnonymousConversationSource;
  viewerUserId: string;
  participants: AnonymousParticipantSource[];
  messages: AnonymousMessageSource[];
  viewerState: AnonymousViewerState;
}) {
  const { conversation, viewerUserId, participants, viewerState } = input;
  if (conversation.mode !== "anonymous" || participants.length !== 2) {
    throw new Error("invalid_anonymous_conversation");
  }
  const viewerParticipant = participants.find((participant) => participant.user_id === viewerUserId);
  if (!viewerParticipant?.anon_key) throw new Error("invalid_anonymous_viewer");

  const clearedAt = viewerState.cleared_at ? Date.parse(viewerState.cleared_at) : Number.NEGATIVE_INFINITY;
  const messages = input.messages
    .filter((message) => Date.parse(message.created_at) > clearedAt)
    .map((message) => serializeAnonymousMessage(message, viewerUserId, participants))
    .sort((left, right) => left.created_at.localeCompare(right.created_at) || left.id.localeCompare(right.id));

  return {
    conversation: {
      id: conversation.id,
      mode: "anonymous" as const,
      policy_id: conversation.policy_id,
      label: "anonymous",
      created_at: conversation.created_at,
      updated_at: conversation.updated_at,
    },
    participants: participants.map((participant) => ({
      sender_key: participant.anon_key!,
      is_self: participant.user_id === viewerUserId,
      label: "anonymous",
    })),
    state: {
      muted: viewerState.muted_at !== null,
      cleared_at: viewerState.cleared_at,
      blocked_by_me: viewerState.blocked_by_viewer,
      can_send: !viewerState.has_any_block,
    },
    messages,
  };
}
