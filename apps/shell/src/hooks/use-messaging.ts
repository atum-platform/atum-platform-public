"use client";

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import type { RealtimeChannel } from "@supabase/supabase-js";
import { createClient } from "@/lib/supabase/client";
import { anonymousMessageToChat, anonymousReplyToQuote, type AnonymousMessageWire } from "@/lib/anonymous-transport";

type ConversationRow = {
  id: string;
  updated_at: string;
};

export type ParticipantRow = {
  id: string;
  conversation_id: string;
  participant_type: "user" | "specialist";
  user_id: string | null;
  specialist: string | null;
  display_name: string | null;
  read_at: string | null;
  archived_at: string | null;
};

export type ConversationSummary = {
  id: string;
  updatedAt: string;
  kind: "user" | "specialist";
  mode: "normal" | "anonymous";
  specialistId: string | null;
  counterpartUserId: string | null;
  ownSenderKey: string | null;
  canSend: boolean;
  anonymousSourceLabel: string | null;
  anonymousRoomCode: string | null;
  name: string;
  initials: string;
  counterpartReadAt: string | null;
  archivedAt: string | null;
  unreadCount: number;
  lastMessagePreview: string | null;
};

type AnonymousConversationApi = {
  id: string;
  mode: "anonymous";
  updated_at: string;
  own_sender_key: string;
  can_send: boolean;
  unread_count: number;
  last_message_preview: string | null;
  presentation: {
    alias_label: string;
    room_code: string;
    source_label: string;
  };
};

export type ChatMessage = {
  id: string;
  conversation_id: string;
  sender_type: "user" | "specialist" | "assistant" | "human";
  sender_id: string;
  content: string;
  kind: "text" | "progress";
  payload: ProgressPayload | null;
  metadata: Record<string, unknown>;
  created_at: string;
  recalled_at: string | null;
  reply_to_message_id: string | null;
  forwarded_from_message_id: string | null;
  deliveryState?: "pending" | "failed";
  localId?: string;
};

export type ProgressPayload = {
  label: string;
  detail?: string;
  state: "running" | "done" | "failed";
  progress_id: string;
};

export type MessageReaction = {
  id: string;
  message_id: string;
  user_id: string;
  emoji: string;
  created_at: string;
  optimistic?: boolean;
};

type MessageCursor = Pick<ChatMessage, "created_at" | "id">;
type MessageQuote = Pick<ChatMessage, "id" | "sender_id" | "content" | "recalled_at">;

const MESSAGE_PAGE_SIZE = 50;
const messageColumns = "id, conversation_id, sender_type, sender_id, content, kind, payload, metadata, created_at, recalled_at, reply_to_message_id, forwarded_from_message_id";
const reactionColumns = "id, message_id, user_id, emoji, created_at";

function compareMessages(left: MessageCursor, right: MessageCursor) {
  const createdAtOrder = left.created_at.localeCompare(right.created_at);
  return createdAtOrder || left.id.localeCompare(right.id);
}

function mergeMessages(current: ChatMessage[], incoming: ChatMessage[]) {
  const byId = new Map(current.map((message) => [message.id, message]));
  for (const message of incoming) byId.set(message.id, message);
  return [...byId.values()].sort(compareMessages);
}

function mergeProgressMessages(current: ChatMessage[], incoming: ChatMessage[]) {
  return mergeMessages(current, incoming.filter((message) => message.kind === "progress")).reverse();
}

function mergeReactions(current: MessageReaction[], incoming: MessageReaction[]) {
  const byId = new Map(current.map((reaction) => [reaction.id, reaction]));
  for (const reaction of incoming) {
    for (const [id, existing] of byId) {
      if (
        existing.optimistic &&
        existing.message_id === reaction.message_id &&
        existing.user_id === reaction.user_id &&
        existing.emoji === reaction.emoji
      ) byId.delete(id);
    }
    byId.set(reaction.id, reaction);
  }
  return [...byId.values()];
}

function sortConversations(conversations: ConversationSummary[]) {
  return [...conversations].sort((left, right) => right.updatedAt.localeCompare(left.updatedAt));
}

function initialsFor(name: string) {
  return name
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((part) => part[0]?.toUpperCase() ?? "")
    .join("");
}

export function useMessaging() {
  const supabase = useMemo(() => createClient(), []);
  const [userId, setUserId] = useState<string | null>(null);
  const [conversations, setConversations] = useState<ConversationSummary[]>([]);
  const [participants, setParticipants] = useState<ParticipantRow[]>([]);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [chatMessages, setChatMessages] = useState<ChatMessage[]>([]);
  const [progressMessages, setProgressMessages] = useState<ChatMessage[]>([]);
  const [messageQuotes, setMessageQuotes] = useState<Record<string, MessageQuote>>({});
  const [reactions, setReactions] = useState<MessageReaction[]>([]);
  const [loading, setLoading] = useState(Boolean(supabase));
  const [loadingMessages, setLoadingMessages] = useState(false);
  const [loadingProgress, setLoadingProgress] = useState(false);
  const [loadingOlderMessages, setLoadingOlderMessages] = useState(false);
  const [hasOlderMessages, setHasOlderMessages] = useState(false);
  const [loadFailed, setLoadFailed] = useState(false);
  const [messageLoadFailed, setMessageLoadFailed] = useState(false);
  const [sendFailed, setSendFailed] = useState(false);
  const [sending, setSending] = useState(false);
  const [counterpartTyping, setCounterpartTyping] = useState(false);
  const liveChannelRef = useRef<RealtimeChannel | null>(null);
  const typingTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const selectedIdRef = useRef(selectedId);
  const chatMessagesRef = useRef(chatMessages);
  const lastSeenRef = useRef(new Map<string, MessageCursor>());
  const oldestLoadedRef = useRef(new Map<string, MessageCursor>());
  const ownReadAtRef = useRef(new Map<string, string | null>());
  const pendingMessageIdsRef = useRef(new Set<string>());
  const loadedReactionMessageIdsRef = useRef(new Set<string>());
  selectedIdRef.current = selectedId;
  chatMessagesRef.current = chatMessages;
  const selectedConversation = conversations.find((conversation) => conversation.id === selectedId) ?? null;
  const selectedMode = selectedConversation?.mode ?? null;
  const selectedOwnSenderKey = selectedConversation?.ownSenderKey ?? null;
  const anonymousRosterKey = conversations
    .filter((conversation) => conversation.mode === "anonymous")
    .map((conversation) => `${conversation.id}:${conversation.ownSenderKey ?? ""}`)
    .sort()
    .join(",");

  useEffect(() => {
    if (!supabase) return;
    const client = supabase;
    let active = true;
    void client.auth.getSession().then(({ data }) => {
      if (active) void client.realtime.setAuth(data.session?.access_token ?? null);
    });
    const { data: { subscription } } = client.auth.onAuthStateChange((_event, session) => {
      void client.realtime.setAuth(session?.access_token ?? null);
    });
    return () => {
      active = false;
      subscription.unsubscribe();
    };
  }, [supabase]);

  const mergeServerMessages = useCallback((conversationId: string, incoming: ChatMessage[]) => {
    if (incoming.length === 0) return;

    const latest = incoming.reduce((current, message) => compareMessages(message, current) > 0 ? message : current);
    const lastSeen = lastSeenRef.current.get(conversationId);
    if (!lastSeen || compareMessages(latest, lastSeen) > 0) {
      lastSeenRef.current.set(conversationId, { created_at: latest.created_at, id: latest.id });
    }

    let resolvedPending = false;
    for (const message of incoming) {
      if (pendingMessageIdsRef.current.delete(message.id)) resolvedPending = true;
    }
    if (resolvedPending) {
      setSending(pendingMessageIdsRef.current.size > 0);
      setSendFailed(false);
    }

    if (selectedIdRef.current === conversationId) {
      setChatMessages((current) => mergeMessages(current, incoming));
      setProgressMessages((current) => mergeProgressMessages(current, incoming));
    }
  }, []);

  const markRead = useCallback(async (conversationId: string) => {
    if (!supabase || !userId) return;
    const optimisticReadAt = new Date().toISOString();
    ownReadAtRef.current.set(conversationId, optimisticReadAt);
    setConversations((current) => current.map((conversation) =>
      conversation.id === conversationId ? { ...conversation, unreadCount: 0 } : conversation,
    ));
    const response = await fetch(`/api/conversations/${conversationId}/state`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ action: "read" }),
    }).catch(() => null);
    const body = response?.ok ? await response.json().catch(() => null) as { read_at?: unknown } | null : null;
    if (typeof body?.read_at === "string") ownReadAtRef.current.set(conversationId, body.read_at);
  }, [supabase, userId]);

  const unreadCountFor = useCallback(async (conversationId: string, readAt: string | null, currentUserId: string) => {
    if (!supabase) return 0;
    let query = supabase
      .schema("atum")
      .from("messages")
      .select("id", { count: "exact", head: true })
      .eq("conversation_id", conversationId)
      .neq("sender_id", currentUserId);
    if (readAt) query = query.gt("created_at", readAt);
    const { count } = await query;
    return count ?? 0;
  }, [supabase]);

  const lastMessagePreviewFor = useCallback(async (conversationId: string) => {
    if (!supabase) return null;
    const { data } = await supabase
      .schema("atum")
      .from("messages")
      .select("content, recalled_at")
      .eq("conversation_id", conversationId)
      .order("created_at", { ascending: false })
      .order("id", { ascending: false })
      .limit(1)
      .maybeSingle();
    if (!data) return null;
    return data.recalled_at ? null : data.content;
  }, [supabase]);

  useEffect(() => {
    if (!supabase) return;
    const client = supabase;

    let active = true;
    async function loadConversations() {
      const { data: authData, error: authError } = await client.auth.getUser();
      const currentUserId = authData.user?.id;
      if (!active) return;
      if (authError || !currentUserId) {
        setLoadFailed(true);
        setLoading(false);
        return;
      }
      setUserId(currentUserId);

      const atum = client.schema("atum");
      const { data: conversationData, error: conversationError } = await atum
        .from("conversations")
        .select("id, updated_at")
        .order("updated_at", { ascending: false });

      if (!active) return;
      if (conversationError) {
        setLoadFailed(true);
        setLoading(false);
        return;
      }

      const rows = (conversationData ?? []) as ConversationRow[];
      const participantResult = rows.length > 0
        ? await atum
          .from("conversation_participants")
          .select("id, conversation_id, participant_type, user_id, specialist, display_name, read_at, archived_at")
          .in("conversation_id", rows.map((row) => row.id))
        : { data: [], error: null };
      const { data: participantData, error: participantError } = participantResult;

      if (!active) return;
      if (participantError) {
        setLoadFailed(true);
        setLoading(false);
        return;
      }

      const participants = (participantData ?? []) as ParticipantRow[];
      setParticipants(participants);
      const summaries = await Promise.all(rows.map(async (conversation): Promise<ConversationSummary | null> => {
        const conversationParticipants = participants.filter((participant) => participant.conversation_id === conversation.id);
        const ownParticipant = conversationParticipants.find((participant) => participant.user_id === currentUserId);
        const counterpart =
          conversationParticipants.find((participant) => participant.participant_type === "specialist") ??
          conversationParticipants.find((participant) => participant.participant_type === "user" && participant.user_id !== currentUserId);

        if (!counterpart) return null;
        ownReadAtRef.current.set(conversation.id, ownParticipant?.read_at ?? null);
        const fallbackName = counterpart.specialist ?? "Atum";
        const name = counterpart.display_name?.trim() || fallbackName;
        return {
          id: conversation.id,
          updatedAt: conversation.updated_at,
          kind: counterpart.participant_type,
          mode: "normal",
          specialistId: counterpart.specialist,
          counterpartUserId: counterpart.user_id,
          ownSenderKey: null,
          canSend: true,
          anonymousSourceLabel: null,
          anonymousRoomCode: null,
          name,
          initials: initialsFor(name) || "A",
          counterpartReadAt: counterpart.read_at,
          archivedAt: ownParticipant?.archived_at ?? null,
          unreadCount: await unreadCountFor(conversation.id, ownParticipant?.read_at ?? null, currentUserId),
          lastMessagePreview: await lastMessagePreviewFor(conversation.id),
        };
      }));

      const anonymousResponse = await fetch("/api/conversations", { cache: "no-store" }).catch(() => null);
      const anonymousBody = anonymousResponse?.ok
        ? await anonymousResponse.json().catch(() => null) as { conversations?: unknown } | null
        : null;
      if (!active) return;
      const anonymousRows = Array.isArray(anonymousBody?.conversations)
        ? anonymousBody.conversations as AnonymousConversationApi[]
        : [];
      const anonymousSummaries: ConversationSummary[] = anonymousRows.map((conversation) => ({
        id: conversation.id,
        updatedAt: conversation.updated_at,
        kind: "user",
        mode: "anonymous",
        specialistId: null,
        counterpartUserId: null,
        ownSenderKey: conversation.own_sender_key,
        canSend: conversation.can_send,
        anonymousSourceLabel: conversation.presentation.source_label,
        anonymousRoomCode: conversation.presentation.room_code,
        name: `${conversation.presentation.alias_label} · ${conversation.presentation.room_code}`,
        initials: initialsFor(conversation.presentation.alias_label) || "A",
        counterpartReadAt: null,
        archivedAt: null,
        unreadCount: conversation.unread_count,
        lastMessagePreview: conversation.last_message_preview,
      }));
      const visibleSummaries = [
        ...summaries.filter((summary): summary is ConversationSummary => Boolean(summary)),
        ...anonymousSummaries,
      ];
      setConversations(sortConversations(visibleSummaries));
      const requested = new URLSearchParams(window.location.search).get("conversation");
      setSelectedId((current) => {
        if (requested && visibleSummaries.some((conversation) => conversation.id === requested)) return requested;
        return current && visibleSummaries.some((conversation) => conversation.id === current)
          ? current
          : visibleSummaries[0]?.id ?? null;
      });
      setLoadFailed(false);
      setLoading(false);
    }

    void loadConversations();
    return () => {
      active = false;
    };
  }, [lastMessagePreviewFor, supabase, unreadCountFor]);

  const registerSpecialistConversation = useCallback((conversationId: string, specialistId: string, name: string, select = true) => {
    const summary: ConversationSummary = {
      id: conversationId,
      updatedAt: new Date().toISOString(),
      kind: "specialist",
      mode: "normal",
      specialistId,
      counterpartUserId: null,
      ownSenderKey: null,
      canSend: true,
      anonymousSourceLabel: null,
      anonymousRoomCode: null,
      name,
      initials: initialsFor(name) || "A",
      counterpartReadAt: null,
      archivedAt: null,
      unreadCount: 0,
      lastMessagePreview: null,
    };
    setConversations((current) => current.some((conversation) => conversation.id === conversationId)
      ? current
      : [summary, ...current]);
    if (select) setSelectedId(conversationId);
  }, []);

  useEffect(() => {
    if (!supabase || !userId || loading) return;
    const client = supabase;
    const channel = client
      .channel(`messaging-roster:${userId}`)
      .on("postgres_changes", { event: "INSERT", schema: "atum", table: "messages" }, (payload) => {
        const incoming = payload.new as ChatMessage;
        if (incoming.sender_id === userId) return;
        if (selectedIdRef.current === incoming.conversation_id && document.visibilityState === "visible") {
          void markRead(incoming.conversation_id);
        } else {
          setConversations((current) => sortConversations(current.map((conversation) =>
            conversation.id === incoming.conversation_id
              ? { ...conversation, unreadCount: conversation.unreadCount + 1, lastMessagePreview: incoming.recalled_at ? null : incoming.content, updatedAt: incoming.created_at }
              : conversation,
          )));
        }
      })
      .on("postgres_changes", { event: "UPDATE", schema: "atum", table: "conversation_participants" }, (payload) => {
        const participant = payload.new as ParticipantRow;
        setConversations((current) => current.map((conversation) => {
          if (conversation.id !== participant.conversation_id) return conversation;
          if (participant.user_id === userId) {
            ownReadAtRef.current.set(participant.conversation_id, participant.read_at);
            return { ...conversation, unreadCount: 0, archivedAt: participant.archived_at };
          }
          return { ...conversation, counterpartReadAt: participant.read_at };
        }));
      })
      .subscribe(async (status) => {
        if (status !== "SUBSCRIBED") return;
        const atum = client.schema("atum");
        const { data } = await atum
          .from("conversation_participants")
          .select("conversation_id, read_at")
          .eq("user_id", userId);
        const readByConversation = new Map((data ?? []).map((row) => [row.conversation_id, row.read_at]));
        const snapshot = await Promise.all(conversations
          .filter((conversation) => conversation.mode === "normal")
          .map(async (conversation) => {
          const readAt = readByConversation.get(conversation.id) ?? null;
          return {
            id: conversation.id,
            readAt,
            unreadCount: await unreadCountFor(conversation.id, readAt, userId),
          };
        }));
        for (const item of snapshot) {
          const currentReadAt = ownReadAtRef.current.get(item.id);
          if (currentReadAt === undefined || (item.readAt && (!currentReadAt || item.readAt > currentReadAt))) {
            ownReadAtRef.current.set(item.id, item.readAt);
          }
        }
        const counts = new Map(snapshot
          .filter((item) => ownReadAtRef.current.get(item.id) === item.readAt)
          .map((item) => [item.id, item.unreadCount]));
        setConversations((current) => current.map((conversation) => counts.has(conversation.id)
          ? { ...conversation, unreadCount: counts.get(conversation.id)! }
          : conversation));
      });

    return () => {
      void client.removeChannel(channel);
    };
  }, [conversations.length, loading, markRead, supabase, unreadCountFor, userId]);

  useEffect(() => {
    if (!supabase || !userId || loading || !anonymousRosterKey) return;
    const client = supabase;
    const anonymousConversations = conversations.filter((conversation) =>
      conversation.mode === "anonymous" && conversation.ownSenderKey);
    // One channel owns each anonymous topic for both roster and active-chat
    // state. Keeping selection out of channel ownership avoids async
    // unsubscribe/resubscribe races when users switch rooms quickly.
    const refreshAnonymousSafety = async (conversationId: string) => {
      const response = await fetch("/api/conversations", { cache: "no-store" }).catch(() => null);
      const body = response?.ok
        ? await response.json().catch(() => null) as { conversations?: unknown } | null
        : null;
      if (!Array.isArray(body?.conversations)) return;
      const refreshed = (body.conversations as AnonymousConversationApi[])
        .find((item) => item.id === conversationId);
      if (!refreshed) return;
      setConversations((current) => current.map((item) => item.id === conversationId
        ? { ...item, canSend: refreshed.can_send }
        : item));
    };
    const channels = anonymousConversations.map((conversation) => client
      .channel(`conversation:${conversation.id}:anonymous`, {
        config: { private: true, broadcast: { self: false } },
      })
      .on("broadcast", { event: "message_created" }, ({ payload }) => {
        const incoming = anonymousMessageToChat(
          payload as AnonymousMessageWire,
          userId,
          conversation.ownSenderKey!,
        );
        mergeServerMessages(conversation.id, [incoming]);
        if (selectedIdRef.current === conversation.id
          && incoming.sender_id !== userId
          && document.visibilityState === "visible") {
          void markRead(conversation.id);
        }
        setConversations((current) => sortConversations(current.map((item) =>
          item.id === conversation.id
            ? {
              ...item,
              updatedAt: incoming.created_at,
              lastMessagePreview: incoming.recalled_at ? null : incoming.content,
              unreadCount: incoming.sender_id === userId
                || (selectedIdRef.current === conversation.id && document.visibilityState === "visible")
                ? item.unreadCount
                : item.unreadCount + 1,
            }
            : item,
        )));
      })
      .on("broadcast", { event: "message_updated" }, ({ payload }) => {
        const updated = anonymousMessageToChat(
          payload as AnonymousMessageWire,
          userId,
          conversation.ownSenderKey!,
        );
        mergeServerMessages(conversation.id, [updated]);
        setMessageQuotes((current) => current[updated.id]
          ? { ...current, [updated.id]: updated }
          : current);
      })
      .subscribe());
    const safetyChannels = anonymousConversations.map((conversation) => client
      .channel(`conversation:${conversation.id}:safety`, {
        config: { private: true, broadcast: { self: false } },
      })
      .on("broadcast", { event: "safety_changed" }, () => {
        void refreshAnonymousSafety(conversation.id);
      })
      .subscribe());
    return () => {
      [...channels, ...safetyChannels].forEach((channel) => void client.removeChannel(channel));
    };
  }, [anonymousRosterKey, loading, markRead, mergeServerMessages, supabase, userId]);

  useEffect(() => {
    if (!supabase || !userId || !selectedId) {
      setChatMessages([]);
      setProgressMessages([]);
      setLoadingProgress(false);
      return;
    }
    const client = supabase;
    const conversationId = selectedId;

    let active = true;
    let initialLoadComplete = false;
    let subscribed = false;
    let backfillPromise: Promise<void> | null = null;
    let reconcilePromise: Promise<void> | null = null;
    setLoadingMessages(true);
    setLoadingProgress(true);
    setLoadingOlderMessages(false);
    setHasOlderMessages(false);
    setChatMessages([]);
    setProgressMessages([]);
    setMessageQuotes({});
    setReactions([]);
    loadedReactionMessageIdsRef.current.clear();
    setCounterpartTyping(false);
    setSendFailed(false);
    setMessageLoadFailed(false);
    void markRead(conversationId);

    if (selectedMode === "anonymous") {
      if (!selectedOwnSenderKey) {
        setMessageLoadFailed(true);
        setLoadingMessages(false);
        setLoadingProgress(false);
        return;
      }

      const loadAnonymousMessages = async () => {
        const response = await fetch(
          `/api/messages?conversation_id=${encodeURIComponent(conversationId)}&limit=${MESSAGE_PAGE_SIZE}`,
          { cache: "no-store" },
        ).catch(() => null);
        const body = response?.ok
          ? await response.json().catch(() => null) as { messages?: unknown; has_more?: unknown } | null
          : null;
        if (!active) return;
        if (!Array.isArray(body?.messages)) {
          setMessageLoadFailed(true);
        } else {
          const wireMessages = body.messages as AnonymousMessageWire[];
          const page = wireMessages.map((message) =>
            anonymousMessageToChat(message, userId, selectedOwnSenderKey));
          const quotes = wireMessages.flatMap((message) => {
            const quote = anonymousReplyToQuote(message, userId, selectedOwnSenderKey);
            return quote ? [[quote.id, quote] as const] : [];
          });
          if (quotes.length > 0) {
            setMessageQuotes((current) => ({ ...current, ...Object.fromEntries(quotes) }));
          }
          if (page[0]) oldestLoadedRef.current.set(conversationId, page[0]);
          else oldestLoadedRef.current.delete(conversationId);
          setHasOlderMessages(body.has_more === true);
          mergeServerMessages(conversationId, page);
          setMessageLoadFailed(false);
        }
        setLoadingMessages(false);
        setLoadingProgress(false);
      };

      void loadAnonymousMessages();
      const handleAnonymousVisibility = () => {
        if (document.visibilityState === "visible") {
          void loadAnonymousMessages();
          void markRead(conversationId);
        }
      };
      document.addEventListener("visibilitychange", handleAnonymousVisibility);
      return () => {
        active = false;
        document.removeEventListener("visibilitychange", handleAnonymousVisibility);
      };
    }

    async function backfillMessages() {
      const cursor = lastSeenRef.current.get(conversationId);
      if (!active || !cursor || backfillPromise) return backfillPromise;

      backfillPromise = (async () => {
        const { data, error } = await client
          .schema("atum")
          .from("messages")
          .select(messageColumns)
          .eq("conversation_id", conversationId)
          .or(`created_at.gt.${cursor.created_at},and(created_at.eq.${cursor.created_at},id.gt.${cursor.id})`)
          .order("created_at", { ascending: true })
          .order("id", { ascending: true });

        if (active && !error) mergeServerMessages(conversationId, (data ?? []) as ChatMessage[]);
      })().finally(() => {
        backfillPromise = null;
      });

      return backfillPromise;
    }

    async function loadMessages() {
      const { data, error } = await client
        .schema("atum")
        .from("messages")
        .select(messageColumns)
        .eq("conversation_id", conversationId)
        .order("created_at", { ascending: false })
        .order("id", { ascending: false })
        .limit(MESSAGE_PAGE_SIZE);

      if (!active) return;
      initialLoadComplete = true;
      if (!error) {
        const page = [...((data ?? []) as ChatMessage[])].reverse();
        if (page[0]) oldestLoadedRef.current.set(conversationId, page[0]);
        else oldestLoadedRef.current.delete(conversationId);
        setHasOlderMessages(page.length === MESSAGE_PAGE_SIZE);
        mergeServerMessages(conversationId, page);
      }
      setMessageLoadFailed(Boolean(error));
      setLoadingMessages(false);
      if (!error) {
        if (subscribed) void backfillMessages();
      }
    }

    async function loadProgressMessages() {
      const { data, error } = await client
        .schema("atum")
        .from("messages")
        .select(messageColumns)
        .eq("conversation_id", conversationId)
        .eq("kind", "progress")
        .order("created_at", { ascending: false })
        .order("id", { ascending: false });
      if (!active) return;
      if (!error) setProgressMessages((data ?? []) as ChatMessage[]);
      setLoadingProgress(false);
    }

    async function reconcileLoadedMessages() {
      if (!active || reconcilePromise) return reconcilePromise;
      const ids = chatMessagesRef.current
        .filter((message) => message.conversation_id === conversationId && !message.deliveryState)
        .map((message) => message.id);
      if (ids.length === 0) return;

      reconcilePromise = (async () => {
        for (let offset = 0; offset < ids.length; offset += 100) {
          const { data, error } = await client
            .schema("atum")
            .from("messages")
            .select(messageColumns)
            .in("id", ids.slice(offset, offset + 100));
          if (!active || error) return;
          mergeServerMessages(conversationId, (data ?? []) as ChatMessage[]);
        }
      })().finally(() => {
        reconcilePromise = null;
      });
      return reconcilePromise;
    }

    void loadMessages();
    void loadProgressMessages();

    const messageChannel = client
      .channel(`conversation:${conversationId}`)
      .on(
        "postgres_changes",
        { event: "INSERT", schema: "atum", table: "messages", filter: `conversation_id=eq.${conversationId}` },
        (payload) => {
          const incoming = payload.new as ChatMessage;
          mergeServerMessages(conversationId, [incoming]);
          setSendFailed(false);
          if (incoming.sender_id !== userId && document.visibilityState === "visible") void markRead(conversationId);
        },
      )
      .on(
        "postgres_changes",
        { event: "UPDATE", schema: "atum", table: "messages", filter: `conversation_id=eq.${conversationId}` },
        (payload) => {
          const updated = payload.new as ChatMessage;
          mergeServerMessages(conversationId, [updated]);
          setMessageQuotes((current) => current[updated.id]
            ? { ...current, [updated.id]: updated }
            : current);
        },
      )
      .on("postgres_changes", { event: "*", schema: "atum", table: "message_reactions" }, (payload) => {
        if (payload.eventType === "DELETE") {
          const deleted = payload.old as MessageReaction;
          setReactions((current) => current.filter((reaction) => reaction.id !== deleted.id));
          return;
        }
        const incoming = payload.new as MessageReaction;
        if (chatMessagesRef.current.some((message) => message.id === incoming.message_id)) {
          setReactions((current) => mergeReactions(current, [incoming]));
        }
      })
      .subscribe((status) => {
        if (!active) return;
        subscribed = status === "SUBSCRIBED";
        if (subscribed && initialLoadComplete) {
          void backfillMessages();
          void reconcileLoadedMessages();
        }
      });

    const liveChannel = client
      .channel(`conversation:${conversationId}:live`, {
        config: { private: true, broadcast: { self: false } },
      })
      .on("broadcast", { event: "typing" }, ({ payload }) => {
        const typingPayload = payload as { typing?: boolean };
        setCounterpartTyping(typingPayload.typing === true);
      })
      .subscribe();

    liveChannelRef.current = liveChannel;
    const handleVisibilityChange = () => {
      if (document.visibilityState === "visible") {
        void backfillMessages();
        void reconcileLoadedMessages();
        void markRead(conversationId);
      }
    };
    document.addEventListener("visibilitychange", handleVisibilityChange);

    return () => {
      active = false;
      liveChannelRef.current = null;
      if (typingTimerRef.current) clearTimeout(typingTimerRef.current);
      document.removeEventListener("visibilitychange", handleVisibilityChange);
      void client.removeChannel(messageChannel);
      void client.removeChannel(liveChannel);
    };
  }, [markRead, mergeServerMessages, selectedId, selectedMode, selectedOwnSenderKey, supabase, userId]);

  const loadOlderMessages = useCallback(async () => {
    if (!supabase || !selectedId || loadingMessages || loadingOlderMessages || !hasOlderMessages) return false;
    const conversationId = selectedId;
    const cursor = oldestLoadedRef.current.get(conversationId);
    if (!cursor) return false;

    setLoadingOlderMessages(true);
    if (selectedMode === "anonymous") {
      if (!userId || !selectedOwnSenderKey) {
        setLoadingOlderMessages(false);
        return false;
      }
      const params = new URLSearchParams({
        conversation_id: conversationId,
        before_created_at: cursor.created_at,
        before_message_id: cursor.id,
        limit: String(MESSAGE_PAGE_SIZE),
      });
      const response = await fetch(`/api/messages?${params}`, { cache: "no-store" }).catch(() => null);
      const body = response?.ok
        ? await response.json().catch(() => null) as { messages?: unknown; has_more?: unknown } | null
        : null;
      if (selectedIdRef.current !== conversationId) {
        setLoadingOlderMessages(false);
        return false;
      }
      setLoadingOlderMessages(false);
      if (!Array.isArray(body?.messages)) {
        setMessageLoadFailed(true);
        return false;
      }
      const wireMessages = body.messages as AnonymousMessageWire[];
      const page = wireMessages.map((message) =>
        anonymousMessageToChat(message, userId, selectedOwnSenderKey));
      const quotes = wireMessages.flatMap((message) => {
        const quote = anonymousReplyToQuote(message, userId, selectedOwnSenderKey);
        return quote ? [[quote.id, quote] as const] : [];
      });
      if (quotes.length > 0) {
        setMessageQuotes((current) => ({ ...current, ...Object.fromEntries(quotes) }));
      }
      if (page[0]) oldestLoadedRef.current.set(conversationId, page[0]);
      setHasOlderMessages(body.has_more === true);
      setChatMessages((current) => mergeMessages(current, page));
      return page.length > 0;
    }

    const { data, error } = await supabase
      .schema("atum")
      .from("messages")
      .select(messageColumns)
      .eq("conversation_id", conversationId)
      .or(`created_at.lt.${cursor.created_at},and(created_at.eq.${cursor.created_at},id.lt.${cursor.id})`)
      .order("created_at", { ascending: false })
      .order("id", { ascending: false })
      .limit(MESSAGE_PAGE_SIZE);

    if (selectedIdRef.current !== conversationId) {
      setLoadingOlderMessages(false);
      return false;
    }
    setLoadingOlderMessages(false);
    if (error) {
      setMessageLoadFailed(true);
      return false;
    }

    const page = [...((data ?? []) as ChatMessage[])].reverse();
    if (page[0]) oldestLoadedRef.current.set(conversationId, page[0]);
    setHasOlderMessages(page.length === MESSAGE_PAGE_SIZE);
    setChatMessages((current) => mergeMessages(current, page));
    return page.length > 0;
  }, [hasOlderMessages, loadingMessages, loadingOlderMessages, selectedId, selectedMode, selectedOwnSenderKey, supabase, userId]);

  const loadMessageIntoView = useCallback(async (messageId: string) => {
    if (!supabase || !selectedId || loadingOlderMessages || selectedMode === "anonymous") return false;
    if (chatMessagesRef.current.some((message) => message.id === messageId)) return true;
    const conversationId = selectedId;
    let cursor = oldestLoadedRef.current.get(conversationId);
    if (!cursor) return false;

    const { data: target } = await supabase
      .schema("atum")
      .from("messages")
      .select("id, conversation_id, created_at")
      .eq("id", messageId)
      .eq("conversation_id", conversationId)
      .maybeSingle();
    if (!target || compareMessages(target, cursor) >= 0) return false;

    setLoadingOlderMessages(true);
    let accumulated: ChatMessage[] = [];
    let found = false;
    let hasMore = true;
    while (hasMore && !found && selectedIdRef.current === conversationId) {
      const { data, error } = await supabase
        .schema("atum")
        .from("messages")
        .select(messageColumns)
        .eq("conversation_id", conversationId)
        .or(`created_at.lt.${cursor.created_at},and(created_at.eq.${cursor.created_at},id.lt.${cursor.id})`)
        .order("created_at", { ascending: false })
        .order("id", { ascending: false })
        .limit(MESSAGE_PAGE_SIZE);
      if (error) {
        setMessageLoadFailed(true);
        break;
      }
      const page = [...((data ?? []) as ChatMessage[])].reverse();
      accumulated = mergeMessages(accumulated, page);
      found = page.some((message) => message.id === messageId);
      hasMore = page.length === MESSAGE_PAGE_SIZE;
      if (!page[0]) break;
      cursor = page[0];
    }

    if (selectedIdRef.current === conversationId) {
      oldestLoadedRef.current.set(conversationId, cursor);
      setHasOlderMessages(hasMore);
      setChatMessages((current) => mergeMessages(current, accumulated));
    }
    setLoadingOlderMessages(false);
    return found;
  }, [loadingOlderMessages, selectedId, selectedMode, supabase]);

  useEffect(() => {
    if (!supabase || chatMessages.length === 0 || selectedMode === "anonymous") return;
    const unloadedIds = chatMessages
      .map((message) => message.id)
      .filter((id) => !loadedReactionMessageIdsRef.current.has(id));
    if (unloadedIds.length === 0) return;
    unloadedIds.forEach((id) => loadedReactionMessageIdsRef.current.add(id));
    let active = true;
    void supabase
      .schema("atum")
      .from("message_reactions")
      .select(reactionColumns)
      .in("message_id", unloadedIds)
      .then(({ data, error }) => {
        if (!active) return;
        if (error) {
          unloadedIds.forEach((id) => loadedReactionMessageIdsRef.current.delete(id));
          return;
        }
        setReactions((current) => mergeReactions(current, (data ?? []) as MessageReaction[]));
      });
    return () => {
      active = false;
    };
  }, [chatMessages, selectedMode, supabase]);

  useEffect(() => {
    if (!supabase || chatMessages.length === 0 || selectedMode === "anonymous") return;
    const loadedMessageIds = new Set(chatMessages.map((message) => message.id));
    const quoteIds = [...new Set(chatMessages
      .map((message) => message.reply_to_message_id)
      .filter((id): id is string => Boolean(id)))]
      .filter((id) => !loadedMessageIds.has(id) && !messageQuotes[id]);
    if (quoteIds.length === 0) return;
    let active = true;
    void supabase
      .schema("atum")
      .from("messages")
      .select("id, sender_id, content, recalled_at")
      .in("id", quoteIds)
      .then(({ data }) => {
        if (!active || !data) return;
        setMessageQuotes((current) => ({
          ...current,
          ...Object.fromEntries((data as MessageQuote[]).map((message) => [message.id, message])),
        }));
      });
    return () => {
      active = false;
    };
  }, [chatMessages, messageQuotes, selectedMode, supabase]);

  const broadcastTyping = useCallback((typing: boolean) => {
    if (!liveChannelRef.current || !userId || selectedMode === "anonymous") return;
    void liveChannelRef.current.send({ type: "broadcast", event: "typing", payload: { typing } });
  }, [selectedMode, userId]);

  const setConversationArchived = useCallback(async (conversationId: string, archived: boolean) => {
    if (!supabase || !userId) return false;
    const previous = conversations.find((conversation) => conversation.id === conversationId)?.archivedAt ?? null;
    const archivedAt = archived ? new Date().toISOString() : null;
    setConversations((current) => current.map((conversation) =>
      conversation.id === conversationId ? { ...conversation, archivedAt } : conversation,
    ));
    const response = await fetch(`/api/conversations/${conversationId}/state`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ action: "archive", archived }),
    }).catch(() => null);
    if (response?.ok) {
      const body = await response.json().catch(() => null) as { archived_at?: unknown } | null;
      const canonical = typeof body?.archived_at === "string" ? body.archived_at : null;
      setConversations((current) => current.map((conversation) =>
        conversation.id === conversationId ? { ...conversation, archivedAt: canonical } : conversation,
      ));
      return true;
    }
    setConversations((current) => current.map((conversation) =>
      conversation.id === conversationId ? { ...conversation, archivedAt: previous } : conversation,
    ));
    return false;
  }, [conversations, supabase, userId]);

  const noteTyping = useCallback(() => {
    broadcastTyping(true);
    if (typingTimerRef.current) clearTimeout(typingTimerRef.current);
    typingTimerRef.current = setTimeout(() => broadcastTyping(false), 1_500);
  }, [broadcastTyping]);

  const persistMessage = useCallback(async (message: ChatMessage) => {
    if (!supabase || !message.localId) return null;

    let serverMessage: ChatMessage | null = null;
    const response = await fetch("/api/messages", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        conversation_id: message.conversation_id,
        client_message_id: message.localId,
        content: message.content,
        locale: message.metadata.locale,
        reply_to_message_id: message.reply_to_message_id,
      }),
    }).catch(() => null);
    const responseBody = response?.ok ? await response.json().catch(() => null) as { message?: unknown } | null : null;
    if (responseBody?.message && typeof responseBody.message === "object") {
      const conversation = conversations.find((item) => item.id === message.conversation_id);
      serverMessage = conversation?.mode === "anonymous" && conversation.ownSenderKey && userId
        ? anonymousMessageToChat(responseBody.message as AnonymousMessageWire, userId, conversation.ownSenderKey)
        : responseBody.message as ChatMessage;
    }

    const wasPending = pendingMessageIdsRef.current.delete(message.localId);
    setSending(pendingMessageIdsRef.current.size > 0);
    if (serverMessage) {
      setSendFailed(false);
      setChatMessages((current) => current.filter((currentMessage) => currentMessage.id !== message.localId));
      mergeServerMessages(message.conversation_id, [serverMessage]);
      return serverMessage;
    }
    if (!wasPending) return null;

    setSendFailed(true);
    if (selectedIdRef.current === message.conversation_id) {
      setChatMessages((current) => current.map((currentMessage) =>
        currentMessage.id === message.localId && currentMessage.deliveryState === "pending"
          ? { ...currentMessage, deliveryState: "failed" }
          : currentMessage,
      ));
    }
    return null;
  }, [conversations, mergeServerMessages, supabase, userId]);

  const sendMessage = useCallback(async (content: string, replyToMessageId: string | null = null, locale: "en" | "vi" = "vi") => {
    const selected = conversations.find((conversation) => conversation.id === selectedId);
    const trimmed = content.trim();
    if (!supabase || !userId || !selectedId || !selected || !selected.canSend || !trimmed) return null;

    const localId = crypto.randomUUID();
    const optimisticMessage: ChatMessage = {
      id: localId,
      localId,
      conversation_id: selectedId,
      sender_type: "user",
      sender_id: userId,
      content: trimmed,
      kind: "text",
      payload: null,
      metadata: { locale },
      created_at: new Date().toISOString(),
      recalled_at: null,
      reply_to_message_id: replyToMessageId,
      forwarded_from_message_id: null,
      deliveryState: "pending",
    };

    setSending(true);
    setSendFailed(false);
    pendingMessageIdsRef.current.add(localId);
    broadcastTyping(false);
    setChatMessages((current) => mergeMessages(current, [optimisticMessage]));
    setConversations((current) => current.map((conversation) => conversation.id === selectedId
      ? { ...conversation, lastMessagePreview: trimmed, updatedAt: optimisticMessage.created_at }
      : conversation));
    return persistMessage(optimisticMessage);
  }, [broadcastTyping, conversations, persistMessage, selectedId, supabase, userId]);

  const retry = useCallback(async (messageLocalId: string) => {
    const failedMessage = chatMessages.find((message) => message.localId === messageLocalId && message.deliveryState === "failed");
    if (!failedMessage) return null;

    const pendingMessage: ChatMessage = { ...failedMessage, deliveryState: "pending" };
    setSending(true);
    setSendFailed(false);
    pendingMessageIdsRef.current.add(messageLocalId);
    setChatMessages((current) => current.map((message) => message.id === messageLocalId ? pendingMessage : message));
    return persistMessage(pendingMessage);
  }, [chatMessages, persistMessage]);

  const recallMessage = useCallback(async (messageId: string) => {
    const original = chatMessagesRef.current.find((message) => message.id === messageId);
    if (!original || original.sender_type !== "user" || original.sender_id !== userId || original.deliveryState || original.recalled_at) return false;
    const recalledAt = new Date().toISOString();
    setChatMessages((current) => current.map((message) =>
      message.id === messageId ? { ...message, content: "", recalled_at: recalledAt } : message,
    ));
    setMessageQuotes((current) => current[messageId]
      ? { ...current, [messageId]: { ...current[messageId], content: "", recalled_at: recalledAt } }
      : current);

    const response = await fetch(`/api/messages/${messageId}/recall`, { method: "POST" });
    if (response.ok) return true;
    setChatMessages((current) => current.map((message) => message.id === messageId ? original : message));
    setMessageQuotes((current) => current[messageId] ? { ...current, [messageId]: original } : current);
    return false;
  }, [userId]);

  const forwardMessage = useCallback(async (messageId: string, conversationId: string) => {
    if (selectedMode === "anonymous") return false;
    const response = await fetch(`/api/messages/${messageId}/forward`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ conversationId }),
    });
    return response.ok;
  }, [selectedMode]);

  const toggleReaction = useCallback(async (messageId: string, emoji: string) => {
    if (!supabase || !userId || selectedMode === "anonymous") return false;
    const existing = reactions.find((reaction) =>
      reaction.message_id === messageId && reaction.user_id === userId && reaction.emoji === emoji,
    );

    if (existing) {
      setReactions((current) => current.filter((reaction) => reaction.id !== existing.id));
      const response = await fetch(`/api/messages/${messageId}/reactions`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ emoji }),
      }).catch(() => null);
      if (!response?.ok) setReactions((current) => mergeReactions(current, [existing]));
      return Boolean(response?.ok);
    }

    const optimistic: MessageReaction = {
      id: `optimistic:${userId}:${messageId}:${emoji}`,
      message_id: messageId,
      user_id: userId,
      emoji,
      created_at: new Date().toISOString(),
      optimistic: true,
    };
    setReactions((current) => mergeReactions(current, [optimistic]));
    const response = await fetch(`/api/messages/${messageId}/reactions`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ emoji }),
    }).catch(() => null);
    const body = response?.ok
      ? await response.json().catch(() => null) as { active?: unknown; reaction?: unknown } | null
      : null;
    if (!body?.active || !body.reaction || typeof body.reaction !== "object") {
      setReactions((current) => current.filter((reaction) => reaction.id !== optimistic.id));
      return false;
    }
    setReactions((current) => mergeReactions(current, [body.reaction as MessageReaction]));
    return true;
  }, [reactions, selectedMode, supabase, userId]);

  return {
    configured: Boolean(supabase),
    userId,
    conversations,
    participants,
    selectedId,
    selectConversation: setSelectedId,
    registerSpecialistConversation,
    selectedConversation,
    chatMessages,
    progressMessages,
    messageQuotes,
    reactions,
    loading,
    loadingMessages,
    loadingProgress,
    loadingOlderMessages,
    hasOlderMessages,
    loadFailed,
    messageLoadFailed,
    sendFailed,
    sending,
    counterpartTyping,
    noteTyping,
    setConversationArchived,
    sendMessage,
    retry,
    loadOlderMessages,
    loadMessageIntoView,
    recallMessage,
    forwardMessage,
    toggleReaction,
  };
}
