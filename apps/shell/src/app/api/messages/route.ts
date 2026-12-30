import "server-only";

import { after, NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { createServiceRoleClient } from "@/lib/supabase/service";
import { dispatchSpecialistSourceMessage } from "@/lib/specialists/dispatch";
import { projectAnonymousHistory, type AnonymousHistoryRow } from "@/lib/anonymous-history";
import { findAssistantMention } from "@atum/troly-lite";
import { consumeMention } from "@/lib/rate-limit";
import { mentionsFitContent, parseAddressedMentions } from "@/lib/addressed-mentions";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const messageColumns = "id, conversation_id, sender_type, sender_id, content, kind, payload, metadata, created_at, recalled_at, reply_to_message_id, forwarded_from_message_id";

export const maxDuration = 180;

type MessageBody = {
  conversation_id?: unknown;
  client_message_id?: unknown;
  content?: unknown;
  locale?: unknown;
  reply_to_message_id?: unknown;
  mentions?: unknown;
  mention?: unknown;
};

type ExistingMessageRow = {
  id?: unknown;
  conversation_id?: unknown;
  content?: unknown;
  created_at?: unknown;
  reply_to_message_id?: unknown;
  metadata?: Record<string, unknown> | null;
  [key: string]: unknown;
};

export async function GET(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const params = new URL(request.url).searchParams;
  const conversationId = params.get("conversation_id") ?? "";
  const beforeCreatedAt = params.get("before_created_at");
  const beforeMessageId = params.get("before_message_id");
  const requestedLimit = Number(params.get("limit") ?? "50");
  if (!UUID_PATTERN.test(conversationId)
    || (beforeCreatedAt !== null) !== (beforeMessageId !== null)
    || (beforeMessageId !== null && !UUID_PATTERN.test(beforeMessageId))
    || (beforeCreatedAt !== null && Number.isNaN(Date.parse(beforeCreatedAt)))
    || !Number.isInteger(requestedLimit) || requestedLimit < 1 || requestedLimit > 100) {
    return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  }

  const { data, error } = await service.schema("atum").rpc("get_anonymous_conversation_history", {
    actor_user_id: user.id,
    target_conversation_id: conversationId,
    before_created_at: beforeCreatedAt,
    before_message_id: beforeMessageId,
    page_size: requestedLimit,
  });
  if (error?.message?.includes("not_conversation_participant")) {
    return NextResponse.json({ error: "forbidden" }, { status: 403 });
  }
  if (error) return NextResponse.json({ error: "messages_unavailable" }, { status: 503 });
  const descending = Array.isArray(data) ? data as AnonymousHistoryRow[] : [];
  return NextResponse.json({
    messages: projectAnonymousHistory(descending),
    has_more: descending.length === requestedLimit,
  });
}

export async function POST(request: Request) {
  const auth = await createClient();
  const service = createServiceRoleClient();
  if (!auth || !service) return NextResponse.json({ error: "server_not_configured" }, { status: 503 });
  const { data: { user } } = await auth.auth.getUser();
  if (!user) return NextResponse.json({ error: "unauthorized" }, { status: 401 });

  const body = await request.json().catch(() => null) as MessageBody | null;
  const rawConversationId = typeof body?.conversation_id === "string" ? body.conversation_id : "";
  const rawClientMessageId = typeof body?.client_message_id === "string" ? body.client_message_id : "";
  const content = typeof body?.content === "string" ? body.content.trim() : "";
  const locale = body?.locale === undefined ? "vi" : body.locale;
  const rawReplyToMessageId = body?.reply_to_message_id === null || body?.reply_to_message_id === undefined
    ? null
    : typeof body.reply_to_message_id === "string" ? body.reply_to_message_id : "";
  if (!UUID_PATTERN.test(rawConversationId) || !UUID_PATTERN.test(rawClientMessageId) || !content || content.length > 50_000
    || (locale !== "en" && locale !== "vi")
    || (rawReplyToMessageId !== null && !UUID_PATTERN.test(rawReplyToMessageId))) {
    return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  }
  const conversationId = rawConversationId.toLowerCase();
  const clientMessageId = rawClientMessageId.toLowerCase();
  const replyToMessageId = rawReplyToMessageId === null ? null : rawReplyToMessageId.toLowerCase();
  const hasMention = body?.mention !== undefined && body.mention !== null;
  const hasMentions = body?.mentions !== undefined && body.mentions !== null;
  if (hasMentions && hasMention) {
    return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  }
  const addressedMentions = hasMentions ? parseAddressedMentions(body?.mentions) : null;
  if (hasMentions && (!addressedMentions || !mentionsFitContent(addressedMentions, content))) {
    return NextResponse.json({ error: "invalid_request" }, { status: 400 });
  }

  const atum = service.schema("atum");
  const [{ data: membership, error: membershipError }, { data: conversation, error: conversationError }] = await Promise.all([
    atum.from("conversation_participants").select("id")
      .eq("conversation_id", conversationId).eq("participant_type", "user").eq("user_id", user.id).is("left_at", null).maybeSingle(),
    atum.from("conversations").select("mode, kind").eq("id", conversationId).maybeSingle(),
  ]);
  if (membershipError || conversationError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
  if (!membership) return NextResponse.json({ error: "forbidden" }, { status: 403 });
  if (!conversation) return NextResponse.json({ error: "forbidden" }, { status: 403 });
  if (conversation.kind === "group") return NextResponse.json({ error: "feature_unavailable" }, { status: 409 });
  const viewerUserId = user.id;
  const conversationMode = conversation.mode;

  const { data: hasBlock, error: blockError } = await atum.rpc("conversation_has_block", {
    target_conversation_id: conversationId,
    actor_user_id: viewerUserId,
  });
  if (blockError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
  if (hasBlock) return NextResponse.json({ error: "cannot_send" }, { status: 403 });

  if (conversationMode === "anonymous") {
    if (addressedMentions) return NextResponse.json({ error: "assistant_mentions_unavailable" }, { status: 409 });
    const { data, error } = await atum.rpc("send_anonymous_message", {
      actor_user_id: viewerUserId,
      message_id: clientMessageId,
      target_conversation_id: conversationId,
      message_content: content,
      reply_to_message_id: replyToMessageId,
    });
    if (!error && data) return NextResponse.json({ message: data }, { status: 201 });
    if (error?.message?.includes("message_idempotency_conflict")) {
      return NextResponse.json({ error: "idempotency_conflict" }, { status: 409 });
    }
    if (error?.message?.includes("rate_limit_exceeded")) {
      return NextResponse.json({ error: "rate_limited" }, { status: 429 });
    }
    if (error?.message?.includes("conversation_blocked")) {
      return NextResponse.json({ error: "cannot_send" }, { status: 403 });
    }
    return NextResponse.json({ error: "message_failed" }, { status: 500 });
  }

  if (replyToMessageId) {
    const { data: replyTarget, error: replyError } = await atum.from("messages").select("id")
      .eq("id", replyToMessageId).eq("conversation_id", conversationId).maybeSingle();
    if (replyError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
    if (!replyTarget) return NextResponse.json({ error: "invalid_reply_target" }, { status: 400 });
  }

  // A new client supplies selected target ids and Unicode-code-point spans as
  // durable bytes. Do not fall through to the legacy text parser: explicit
  // selection must either enqueue exactly those targets or fail as a whole.
  if (addressedMentions) {
    if (addressedMentions.targets.some((mention) => mention.target.type !== "assistant")) {
      return NextResponse.json({ error: "unsupported_target" }, { status: 400 });
    }
    const { data: enqueued, error: enqueueError } = await (atum as any).rpc("desktop_enqueue_addressed_message", {
      actor_user_id: user.id,
      target_message_id: clientMessageId,
      target_conversation_id: conversationId,
      target_content: content,
      target_locale: locale,
      target_mentions: addressedMentions,
      target_reply_to_message_id: replyToMessageId,
    });
    if (enqueueError?.message?.includes("message_idempotency_conflict")) {
      return NextResponse.json({ error: "idempotency_conflict" }, { status: 409 });
    }
    if (enqueueError?.message?.includes("forbidden") || enqueueError?.message?.includes("assistant_not_addressable")) {
      return NextResponse.json({ error: "assistant_not_addressable" }, { status: 403 });
    }
    if (enqueueError?.message?.includes("unsupported_target")) return NextResponse.json({ error: "unsupported_target" }, { status: 400 });
    if (enqueueError?.message?.includes("stale_assistant")) return NextResponse.json({ error: "stale_assistant" }, { status: 400 });
    if (enqueueError?.message?.includes("invalid_mention")) return NextResponse.json({ error: "invalid_request" }, { status: 400 });
    if (enqueueError?.message?.includes("rate_limited")) {
      return NextResponse.json({ error: "rate_limited" }, { status: 429, headers: { "retry-after": "3600" } });
    }
    if (enqueueError || !enqueued) return NextResponse.json({ error: "message_unavailable" }, { status: 503 });
    return NextResponse.json(enqueued, { status: enqueued.replayed === true ? 200 : 201 });
  }

  const idempotency = { client_message_id: clientMessageId };
  const metadata = { ...idempotency, locale };
  const findExisting = async () => {
    const exact = await atum.from("messages").select(messageColumns)
      .eq("conversation_id", conversationId)
      .eq("sender_type", "user").eq("sender_id", user.id)
      .contains("metadata", { client_message_id: rawClientMessageId }).maybeSingle();
    if (exact.error || exact.data || rawClientMessageId === clientMessageId) {
      return exact;
    }
    // Fall back to canonical lowercase for SQL RPC-inserted rows (legacy mentions) and post-upgrade writes.
    return atum.from("messages").select(messageColumns)
      .eq("conversation_id", conversationId)
      .eq("sender_type", "user").eq("sender_id", user.id)
      .contains("metadata", idempotency).maybeSingle();
  };
  const matchesRequest = (message: ExistingMessageRow | null) => typeof message?.conversation_id === "string"
    && message.conversation_id.toLowerCase() === conversationId
    && message.content === content
    && (message.reply_to_message_id === null
      ? replyToMessageId === null
      : typeof message.reply_to_message_id === "string" && message.reply_to_message_id.toLowerCase() === replyToMessageId)
    && (message.metadata?.locale ?? "vi") === locale;
  const respondWithExistingMessage = async (existing: ExistingMessageRow) => {
    if (!matchesRequest(existing)) {
      return NextResponse.json({ error: "idempotency_conflict" }, { status: 409 });
    }
    return NextResponse.json({ message: existing });
  };

  // Mention messages use one database RPC so the human message, parsed entity,
  // and durable specialist job cannot become partially visible.
  const { data: mentionParticipants, error: mentionParticipantsError } = await atum.from("conversation_participants")
    .select("participant_type, user_id, specialist").eq("conversation_id", conversationId);
  if (mentionParticipantsError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
  const humanIds = (mentionParticipants ?? []).flatMap((row) => row.participant_type === "user" && row.user_id ? [row.user_id] : []);
  if (humanIds.length >= 2 && !(mentionParticipants ?? []).some((row) => row.participant_type === "specialist")) {
    const { data: mentionHandles, error: mentionHandlesError } = await atum.from("handles")
      .select("user_id, assistant_name").in("user_id", humanIds);
    if (mentionHandlesError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
    for (const handle of mentionHandles ?? []) {
      const mention = findAssistantMention(content, handle.assistant_name);
      if (!mention?.addressed) continue;
      const { data: existingMention, error: existingMentionError } = await findExisting();
      if (existingMentionError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
      if (existingMention) {
        if (!matchesRequest(existingMention)) return NextResponse.json({ error: "idempotency_conflict" }, { status: 409 });
        if (typeof existingMention.id !== "string" || existingMention.id.toLowerCase() !== clientMessageId) {
          return NextResponse.json({ message: existingMention });
        }
      }
      if (!existingMention) {
        const limit = await consumeMention(service, user.id).catch(() => null);
        if (!limit) return NextResponse.json({ error: "rate_limit_unavailable" }, { status: 503 });
        if (!limit.allowed) return NextResponse.json({ error: "rate_limited" }, { status: 429, headers: { "retry-after": String(limit.retryAfterSeconds) } });
      }
      const { data: enqueued, error: enqueueError } = await (auth.schema("atum") as any).rpc("enqueue_mention_message", {
        target_message_id: clientMessageId,
        target_conversation_id: conversationId,
        target_content: content,
        target_locale: locale,
        target_mentioned_agent: "binh-minh",
        target_owner_user_id: handle.user_id,
        target_revision: 0,
        target_start_offset: mention.startOffset,
        target_end_offset: mention.endOffset,
        target_reply_to_message_id: replyToMessageId,
      });
      if (enqueueError?.message?.includes("message_idempotency_conflict")) return NextResponse.json({ error: "idempotency_conflict" }, { status: 409 });
      if (enqueueError || !enqueued) return NextResponse.json({ error: "message_failed" }, { status: 500 });
      let mentionMessage = existingMention
        && typeof enqueued.message_id === "string"
        && typeof existingMention.id === "string"
        && enqueued.message_id.toLowerCase() === existingMention.id.toLowerCase()
        ? existingMention
        : null;
      if (!mentionMessage) {
        const { data: readbackMessage, error: readbackError } = await atum.from("messages")
          .select(messageColumns).eq("id", enqueued.message_id).single();
        if (readbackError || !readbackMessage) return NextResponse.json({ error: "message_failed" }, { status: 500 });
        mentionMessage = readbackMessage;
      }
      return NextResponse.json({ message: mentionMessage, mention_job: { id: enqueued.job_id, state: "pending", agent: "binh-minh", revision: 0 } }, { status: enqueued.created ? 201 : 200 });
    }
  }

  const { data: existing, error: lookupError } = await findExisting();
  if (lookupError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
  if (existing) return respondWithExistingMessage(existing);

  const { data, error } = await atum.from("messages").insert({
    conversation_id: conversationId,
    sender_type: "user",
    sender_id: user.id,
    content,
    metadata,
    reply_to_message_id: replyToMessageId,
  }).select(messageColumns).single();
  if (!error && data) {
    const rawDispatch = data.metadata?.specialist_dispatch;
    const dispatch = rawDispatch && typeof rawDispatch === "object" && !Array.isArray(rawDispatch)
      ? rawDispatch as Record<string, unknown>
      : undefined;
    if (typeof dispatch?.specialist === "string") {
      const dispatchSpecialist = dispatch.specialist;
      const sourceMessageId = String(data.id);
      after(async () => {
        await dispatchSpecialistSourceMessage(service, sourceMessageId, dispatchSpecialist).catch(() => null);
      });
    }
    return NextResponse.json({ message: data }, { status: 201 });
  }
  if (error?.code === "23505") {
    const { data: raced, error: raceLookupError } = await findExisting();
    if (raceLookupError) return NextResponse.json({ error: "message_failed" }, { status: 500 });
    if (raced) return respondWithExistingMessage(raced);
  }
  if (error?.message?.includes("rate_limit_exceeded")) {
    return NextResponse.json({ error: "rate_limited" }, { status: 429 });
  }
  if (error?.message?.includes("interaction_blocked")) {
    return NextResponse.json({ error: "cannot_send" }, { status: 403 });
  }
  return NextResponse.json({ error: "message_failed" }, { status: 500 });
}
