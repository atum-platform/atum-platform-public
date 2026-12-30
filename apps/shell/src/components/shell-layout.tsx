"use client";

import {
  Fragment,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type FormEvent,
  type KeyboardEvent as ReactKeyboardEvent,
  type PointerEvent as ReactPointerEvent,
  type ReactNode,
} from "react";
import { messages, type Locale } from "@/i18n/messages";
import {
  type ChatMessage,
  type ConversationSummary,
  type MessageReaction,
  useMessaging,
} from "@/hooks/use-messaging";
import { type Contact, useContacts } from "@/hooks/use-contacts";
import { IntakeGate, INTAKE_REQUIRED_EVENT } from "@/components/intake-gate";
import { AssistantNamingGate } from "@/components/assistant-naming-gate";
import { MemoryPane } from "@/components/memory-pane";
import { GrantDeniedCard } from "@/components/grant-denied-card";
import { DeferredStatus } from "@/components/deferred-status";
import { Avatar, AssistantMark, CheckIcon, tint } from "@/components/identity";
import { getSpecialistConfig, specialistRoster, type SpecialistConfig } from "@/lib/specialists/config";
import { type WorkspaceCapabilitySnapshot } from "@/lib/specialists/capabilities";
import { parseMessageResourceRefs } from "@/lib/specialists/message-resource-refs";
// Andy canary render authority lives in its own byte-pinned module so ordinary shell UI edits here
// do not invalidate the I1A assembly lock. Do not inline these back into this file.
import { classifyAppTurnFailure, projectAndyMemory, turnFailureCopy } from "@/lib/specialists/andy-canary-render";

type WorkspaceResourcePresentationState = "loading" | "generating" | "ready" | "error";

type ShellCopy = (typeof messages)[Locale]["shell"];
type ScrollAnchor = { scrollHeight: number; scrollTop: number };
type RosterEntry = ConversationSummary & {
  rosterKey: string;
  conversationId: string | null;
  specialist: SpecialistConfig | null;
};

function initialsForName(name: string) {
  return name.split(/\s+/).filter(Boolean).slice(0, 2).map((part) => part[0]?.toUpperCase() ?? "").join("") || "A";
}

function ConversationIcon() {
  return <svg aria-hidden viewBox="0 0 16 16" className="h-[17px] w-[17px]" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinejoin="round"><path d="M13.5 8.6a2.4 2.4 0 0 1-2.4 2.4H6.4L3.6 13.2V11a2.4 2.4 0 0 1-1.1-2V4.9a2.4 2.4 0 0 1 2.4-2.4h6.2a2.4 2.4 0 0 1 2.4 2.4z" /></svg>;
}

function BackIcon() {
  return <svg aria-hidden viewBox="0 0 16 16" className="h-[17px] w-[17px]" fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round"><path d="m10.5 3.5-4.5 4.5 4.5 4.5" /></svg>;
}

function SettingsIcon() {
  return <svg aria-hidden viewBox="0 0 16 16" className="h-[17px] w-[17px]" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round"><path d="M2.5 5.2h11M2.5 10.8h11" /><circle cx="10.2" cy="5.2" r="1.9" fill="currentColor" stroke="none" /><circle cx="5.8" cy="10.8" r="1.9" fill="currentColor" stroke="none" /></svg>;
}

function ContactsIcon() {
  return <svg aria-hidden viewBox="0 0 16 16" className="h-[17px] w-[17px]" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" strokeLinejoin="round"><circle cx="6.4" cy="6" r="2.5" /><path d="M2 13.2a4.5 4.5 0 0 1 8.8 0" /><path d="M11 4.1a2.4 2.4 0 0 1 0 4.5M12.4 12.9a4 4 0 0 0-1-2.6" /></svg>;
}

function MemoryIcon() {
  return <svg aria-hidden viewBox="0 0 16 16" className="h-[17px] w-[17px]" fill="none" stroke="currentColor" strokeWidth="1.4"><circle cx="8" cy="8" r="5.4" /><circle cx="8" cy="8" r="2.4" fill="currentColor" stroke="none" /></svg>;
}

function QrIcon() {
  return <svg aria-hidden viewBox="0 0 16 16" className="h-[17px] w-[17px]" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinejoin="round"><rect x="2" y="2" width="5" height="5" rx="1.4" /><rect x="9" y="2" width="5" height="5" rx="1.4" /><rect x="2" y="9" width="5" height="5" rx="1.4" /><path d="M9.2 9.2h2M13.8 9.2v2M9.2 13.8h.02M13.8 13.8h.02M11.6 11.6h2.2" strokeLinecap="round" /></svg>;
}

/* The right-pane affordance: a pane with its side column marked. */
function PanelIcon() {
  return <svg aria-hidden viewBox="0 0 16 16" className="h-[17px] w-[17px]" fill="none" stroke="currentColor" strokeWidth="1.4"><rect x="2" y="3" width="12" height="10" rx="2.4" /><path d="M10 3v10" /></svg>;
}

/*
 * The mark never sits raw on a light surface — always inside a rounded square
 * of Nền tối, using the on-dark artwork. Brand rule + design document nav rail.
 */
function AtumTile({ size, radius, className = "" }: { size: number; radius: number; className?: string }) {
  return (
    <span className={`atum-tile ${className}`} style={{ height: size, width: size, borderRadius: radius }}>
      <img src="/brand/atum-mark-on-dark.svg" alt="Atum" style={{ height: Math.round(size * 0.7), width: Math.round(size * 0.7) }} />
    </span>
  );
}

export function requestWorkspaceHeadingFocus({
  workspaceVisible,
  phase,
  pending,
  setFocus,
  requestFrame,
}: {
  workspaceVisible: boolean;
  phase: "idle" | "entering" | "open" | "exiting";
  pending: { current: boolean };
  setFocus: (focus: boolean) => void;
  requestFrame: (callback: FrameRequestCallback) => number;
}) {
  setFocus(false);
  if (workspaceVisible && phase === "open") {
    pending.current = false;
    requestFrame(() => setFocus(true));
  } else {
    pending.current = true;
  }
}

export const FIRST_RUN_SEED_WAIT_MS = 5_000;

export function shouldGuardFirstRunEmptyState({ selectedSpecialistId, assistantProfileResolved, assistantNamingState, messageCount, waitExpired }: {
  selectedSpecialistId: string | null;
  assistantProfileResolved: boolean;
  assistantNamingState: string | null;
  messageCount: number;
  waitExpired: boolean;
}): boolean {
  return selectedSpecialistId === "troly"
    && assistantProfileResolved
    && assistantNamingState === "unprompted"
    && messageCount === 0
    && !waitExpired;
}

export function shouldSubmitComposerKey({ key, shiftKey, isComposing, keyCode }: {
  key: string;
  shiftKey: boolean;
  isComposing: boolean;
  keyCode?: number;
}): boolean {
  return key === "Enter" && !shiftKey && !isComposing && keyCode !== 229;
}

export function ShellLayout({ capabilitySnapshots: _capabilitySnapshots }: {
  capabilitySnapshots?: Record<string, WorkspaceCapabilitySnapshot>;
}) {
  const [workspaceOpen, setWorkspaceOpen] = useState(false);
  const [focusWorkspaceHeading, setFocusWorkspaceHeading] = useState(false);
  const [workspaceWidth, setWorkspaceWidth] = useState(420);
  const [workspaceMaxWidth, setWorkspaceMaxWidth] = useState(640);
  const [mobileRosterOpen, setMobileRosterOpen] = useState(true);
  const [archivedOpen, setArchivedOpen] = useState(false);
  const [rosterActionsId, setRosterActionsId] = useState<string | null>(null);
  const [conversationActionsOpen, setConversationActionsOpen] = useState(false);
  const [locale, setLocale] = useState<Locale>("vi");
  const [draft, setDraft] = useState("");
  const messageInputRef = useRef<HTMLTextAreaElement | null>(null);
  const [replyingTo, setReplyingTo] = useState<ChatMessage | null>(null);
  const [forwardingMessage, setForwardingMessage] = useState<ChatMessage | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [scrollTargetId, setScrollTargetId] = useState<string | null>(null);
  const [highlightedMessageId, setHighlightedMessageId] = useState<string | null>(null);
  const messaging = useMessaging();
  const contactBook = useContacts();
  const [contactsOpen, setContactsOpen] = useState(false);
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [memoryOpen, setMemoryOpen] = useState(false);
  const [memoryScopeRequest, setMemoryScopeRequest] = useState<{ appSlug: string; appName: string; requestId: number } | null>(null);
  const [memoryModalOpen, setMemoryModalOpen] = useState(false);
  const memoryTriggerRef = useRef<HTMLButtonElement | null>(null);
  const [selectedContact, setSelectedContact] = useState<Contact | null>(null);
  const [unlockedIntakes, setUnlockedIntakes] = useState<Set<string>>(() => new Set());
  const [assistantProfile, setAssistantProfile] = useState<{ name: string | null; handle: string | null; avatarSrc: string | null }>({ name: null, handle: null, avatarSrc: null });
  const [assistantNamed, setAssistantNamed] = useState(false);
  const [assistantProfileResolved, setAssistantProfileResolved] = useState(false);
  const [assistantNamingState, setAssistantNamingState] = useState<string | null>(null);
  const [firstRunSeedWaitExpired, setFirstRunSeedWaitExpired] = useState(false);
  const [selectedRosterKey, setSelectedRosterKey] = useState("specialist:troly");
  const selectedRosterKeyRef = useRef(selectedRosterKey);
  const [pendingSpecialists, setPendingSpecialists] = useState<Set<string>>(() => new Set());
  const creationRequestsRef = useRef(new Map<string, Promise<string | null>>());
  const workspaceTriggerRef = useRef<HTMLButtonElement | null>(null);
  const pendingWorkspaceHeadingFocusRef = useRef(false);
  const workspaceAsideRef = useRef<HTMLElement | null>(null);
  const copy = messages[locale];
  const t = copy.shell;
  useEffect(() => {
    const savedLocale = window.localStorage.getItem("atum.locale");
    if (savedLocale === "vi" || savedLocale === "en") setLocale(savedLocale);
  }, []);

  function updateLocale(nextLocale: Locale) {
    setLocale(nextLocale);
    window.localStorage.setItem("atum.locale", nextLocale);
  }

  useEffect(() => {
    if (!messaging.userId) {
      setAssistantProfileResolved(false);
      setAssistantNamingState(null);
      return;
    }
    setAssistantProfileResolved(false);
    let cancelled = false;
    void fetch("/api/assistant/profile", { cache: "no-store" })
      .then(async (response) => response.ok ? response.json() as Promise<{ assistant_name?: unknown; assistant_naming_state?: unknown }> : null)
      .then((profile) => {
        if (cancelled || !profile) return;
        const name = typeof profile.assistant_name === "string" ? profile.assistant_name : null;
        const namingState = typeof profile.assistant_naming_state === "string" ? profile.assistant_naming_state : null;
        setAssistantProfile((current) => ({ ...current, name }));
        setAssistantNamingState(namingState);
        setAssistantNamed(namingState === "done" || Boolean(name));
        setAssistantProfileResolved(true);
      })
      .catch(() => undefined);
    return () => { cancelled = true; };
  }, [messaging.userId]);
  const contactByUser = useMemo(() => new Map(contactBook.contacts.map((contact) => [contact.contact_user_id, contact])), [contactBook.contacts]);
  const realConversations = messaging.configured ? messaging.conversations.map((conversation) => {
    const contact = conversation.counterpartUserId ? contactByUser.get(conversation.counterpartUserId) : null;
    const name = contact?.alias || contact?.display_name || conversation.name;
    return { ...conversation, name, initials: initialsForName(name) };
  }) : [];
  const roster = useMemo<RosterEntry[]>(() => {
    const specialistEntries = specialistRoster.map((specialist): RosterEntry => {
      const conversation = realConversations.find((candidate) => candidate.specialistId === specialist.id);
      return {
        id: conversation?.id ?? `specialist:${specialist.id}`,
        updatedAt: conversation?.updatedAt ?? "",
        kind: "specialist",
        mode: "normal",
        specialistId: specialist.id,
        counterpartUserId: null,
        ownSenderKey: null,
        canSend: true,
        anonymousSourceLabel: null,
        anonymousRoomCode: null,
        // Trợ lý is the user's own assistant: once named, it answers to that name.
        name: specialist.id === "troly" && assistantProfile.name ? assistantProfile.name : specialist.name,
        initials: specialist.avatar ?? initialsForName(specialist.name),
        counterpartReadAt: conversation?.counterpartReadAt ?? null,
        archivedAt: conversation?.archivedAt ?? null,
        unreadCount: conversation?.unreadCount ?? 0,
        lastMessagePreview: conversation?.lastMessagePreview ?? null,
        rosterKey: `specialist:${specialist.id}`,
        conversationId: conversation?.id ?? null,
        specialist,
      };
    });
    const humanEntries = realConversations
      .filter((conversation) => conversation.kind === "user" && !conversation.archivedAt)
      .map((conversation): RosterEntry => ({
        ...conversation,
        rosterKey: conversation.id,
        conversationId: conversation.id,
        specialist: null,
      }));
    return [...specialistEntries, ...humanEntries];
  }, [realConversations, assistantProfile.name]);
  const archivedRoster = useMemo<RosterEntry[]>(() => realConversations
    .filter((conversation) => conversation.kind === "user" && Boolean(conversation.archivedAt))
    .map((conversation) => ({
      ...conversation,
      rosterKey: conversation.id,
      conversationId: conversation.id,
      specialist: null,
    })), [realConversations]);
  const allRoster = useMemo(() => [...roster, ...archivedRoster], [archivedRoster, roster]);
  const selectedConversation = allRoster.find((conversation) => conversation.rosterKey === selectedRosterKey) ?? roster[0] ?? null;
  const selectedSpecialist = getSpecialistConfig(selectedConversation?.specialistId);
  const intakeKey = selectedSpecialist?.intake ? `${messaging.userId ?? "anonymous"}:${selectedSpecialist.id}` : null;
  const intakeLocked = Boolean(intakeKey && !unlockedIntakes.has(intakeKey));
  // The naming gate blocks only Trợ lý's own pane, and only until answered.
  // Do not flash an empty naming gate while a saved profile is still loading.
  // A failed profile read also stays closed so the UI cannot overwrite an
  // existing name merely because its authoritative state was unavailable.
  const assistantNamingOpen = selectedSpecialist?.id === "troly" && assistantProfileResolved && !assistantNamed;
  // Anything that veils this pane's chat surface. Never veils the shell.
  const paneGated = intakeLocked || assistantNamingOpen;
  const selectedMembers = messaging.participants.filter((participant) => participant.conversation_id === selectedConversation?.conversationId && participant.user_id !== messaging.userId).map((participant) => {
    const contact = participant.user_id ? contactByUser.get(participant.user_id) : null;
    const name = contact?.alias || contact?.display_name || participant.display_name || participant.specialist || "Atum";
    return { id: participant.id, name, handle: contact?.handle ?? null };
  });
  const viewportRef = useRef<HTMLDivElement | null>(null);
  const messageElementsRef = useRef(new Map<string, HTMLDivElement>());
  const pendingAnchorRef = useRef<ScrollAnchor | null>(null);
  const nearBottomRef = useRef(true);
  const initialScrollRef = useRef(true);
  const previousSelectionRef = useRef<string | null>(null);
  const previousMessageCountRef = useRef(0);
  const forceBottomRef = useRef(false);
  selectedRosterKeyRef.current = selectedRosterKey;

  // Drives the header control: at ≥1280px the workspace is inline, below
  // that the same control opens it as a drawer. Presentation only.
  const [wideViewport, setWideViewport] = useState(false);
  const [mobileViewport, setMobileViewport] = useState(false);
  useEffect(() => {
    const wideQuery = window.matchMedia("(min-width: 1280px)");
    const mobileQuery = window.matchMedia("(max-width: 799px)");
    const sync = () => {
      setWideViewport(wideQuery.matches);
      setMobileViewport(mobileQuery.matches);
    };
    sync();
    wideQuery.addEventListener("change", sync);
    mobileQuery.addEventListener("change", sync);
    return () => {
      wideQuery.removeEventListener("change", sync);
      mobileQuery.removeEventListener("change", sync);
    };
  }, []);

  useEffect(() => {
    if (!workspaceOpen || !pendingWorkspaceHeadingFocusRef.current) return;
    pendingWorkspaceHeadingFocusRef.current = false;
    setFocusWorkspaceHeading(true);
  }, [workspaceOpen]);

  useEffect(() => {
    const intakeFailure = messaging.chatMessages.find((message) => {
      const dispatch = message.metadata.specialist_dispatch as {
        specialist?: unknown;
        state?: unknown;
        error_code?: unknown;
      } | undefined;
      return dispatch?.state === "failed"
        && dispatch.error_code === "intake_required"
        && typeof dispatch.specialist === "string";
    });
    const dispatch = intakeFailure?.metadata.specialist_dispatch as { specialist?: unknown } | undefined;
    if (typeof dispatch?.specialist !== "string") return;
    setUnlockedIntakes((current) => new Set(
      [...current].filter((key) => !key.endsWith(`:${dispatch.specialist}`)),
    ));
  }, [messaging.chatMessages]);

  useEffect(() => {
    if (messaging.loading) return;
    const requested = new URLSearchParams(window.location.search).get("conversation");
    if (!requested) return;
    const requestedEntry = allRoster.find((entry) => entry.conversationId === requested);
    if (!requestedEntry) return;
    setSelectedRosterKey(requestedEntry.rosterKey);
    // Consume the deep link once — leaving it in the URL makes this effect
    // re-assert the linked conversation on every roster identity change,
    // which pins selection and makes all other roster rows unclickable.
    window.history.replaceState(null, "", window.location.pathname);
  }, [allRoster, messaging.loading]);

  useEffect(() => {
    if (messaging.loading) return;
    const targetConversationId = selectedConversation?.conversationId ?? null;
    if (messaging.selectedId !== targetConversationId) messaging.selectConversation(targetConversationId);
  }, [messaging.loading, messaging.selectConversation, messaging.selectedId, selectedConversation?.conversationId]);

  async function selectRosterEntry(entry: RosterEntry) {
    setSelectedRosterKey(entry.rosterKey);
    setWorkspaceOpen(false);
    setMobileRosterOpen(false);
    if (entry.conversationId) {
      messaging.selectConversation(entry.conversationId);
      return;
    }
    if (!entry.specialist || !messaging.configured) return;

    const specialist = entry.specialist;
    let request = creationRequestsRef.current.get(specialist.id);
    if (!request) {
      setPendingSpecialists((current) => new Set(current).add(specialist.id));
      request = fetch("/api/conversations", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ specialist: specialist.id }),
      }).then(async (response) => {
        const body = await response.json().catch(() => null) as { conversation_id?: unknown } | null;
        return response.ok && typeof body?.conversation_id === "string" ? body.conversation_id : null;
      }).catch(() => null).finally(() => {
        creationRequestsRef.current.delete(specialist.id);
        setPendingSpecialists((current) => {
          const next = new Set(current);
          next.delete(specialist.id);
          return next;
        });
      });
      creationRequestsRef.current.set(specialist.id, request);
    }

    const conversationId = await request;
    if (!conversationId) {
      if (selectedRosterKeyRef.current === `specialist:${specialist.id}`) setNotice(t.conversationCreateFailed);
      return;
    }
    const stillSelected = selectedRosterKeyRef.current === `specialist:${specialist.id}`;
    messaging.registerSpecialistConversation(conversationId, specialist.id, specialist.name, stillSelected);
    // Deliberately no URL write here: ?conversation= is an inbound deep link
    // (invite redemption), consumed once by the effect above. Writing it on
    // ordinary selection re-pins the roster (2026-08-01 stuck-on-Andy bug).
  }

  async function updateArchive(entry: RosterEntry, archived: boolean) {
    if (!entry.conversationId || entry.kind !== "user") return;
    setRosterActionsId(null);
    setConversationActionsOpen(false);
    const succeeded = await messaging.setConversationArchived(entry.conversationId, archived);
    if (!succeeded) setNotice(t.archiveFailed);
  }

  const unlockSelectedIntake = useCallback(() => {
    if (!intakeKey) return;
    setUnlockedIntakes((current) => new Set(current).add(intakeKey));
  }, [intakeKey]);

  useEffect(() => {
    function requireIntake(event: Event) {
      const specialist = (event as CustomEvent<{ specialist?: string }>).detail?.specialist?.toLowerCase();
      if (!specialist) return;
      setUnlockedIntakes((current) => new Set([...current].filter((key) => !key.endsWith(`:${specialist}`))));
    }
    window.addEventListener(INTAKE_REQUIRED_EVENT, requireIntake);
    return () => window.removeEventListener(INTAKE_REQUIRED_EVENT, requireIntake);
  }, []);

  async function submitMessage(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    forceBottomRef.current = true;
    const submittedDraft = draft;
    const sentMessage = await messaging.sendMessage(submittedDraft, replyingTo?.id ?? null, locale);
    if (sentMessage) {
      setDraft("");
      setReplyingTo(null);
      window.requestAnimationFrame(() => messageInputRef.current?.focus());
    }
  }

  async function retrySpecialistDispatch(message: ChatMessage) {
    const dispatch = message.metadata.specialist_dispatch as { specialist?: unknown } | undefined;
    if (typeof dispatch?.specialist !== "string") return;
    await fetch(`/api/specialists/${encodeURIComponent(dispatch.specialist)}/turn`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ message_id: message.id, retry: true }),
    }).catch(() => null);
  }

  async function decideIntroduction(message: ChatMessage, decision: "accepted" | "declined", shareMemory: boolean) {
    const introduction = message.metadata.introduction as { introduction_id?: unknown; target?: unknown } | undefined;
    if (typeof introduction?.introduction_id !== "string") return false;
    const response = await fetch(`/api/introductions/${encodeURIComponent(introduction.introduction_id)}/decision`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ decision, share_memory: decision === "accepted" && shareMemory }),
    }).catch(() => null);
    const body = await response?.json().catch(() => null) as { conversation_id?: unknown } | null;
    if (!response?.ok) {
      setNotice(t.introductionFailed);
      return false;
    }
    if (decision === "accepted" && typeof body?.conversation_id === "string" && typeof introduction.target === "string") {
      const target = getSpecialistConfig(introduction.target);
      if (target) {
        messaging.registerSpecialistConversation(body.conversation_id, target.id, target.name, true);
        setSelectedRosterKey(`specialist:${target.id}`);
      }
    }
    return true;
  }

  const selectedComingSoon = selectedSpecialist?.status === "coming_soon";
  const selectedConversationPending = Boolean(selectedSpecialist && pendingSpecialists.has(selectedSpecialist.id));
  const canMessageConversation = Boolean(
    selectedConversation?.conversationId &&
    messaging.userId &&
    (!selectedSpecialist || selectedSpecialist.status === "live"),
  );
  const canSendConversation = canMessageConversation && Boolean(selectedConversation?.canSend);
  const firstRunSeedCandidate = shouldGuardFirstRunEmptyState({
    selectedSpecialistId: selectedSpecialist?.id ?? null,
    assistantProfileResolved,
    assistantNamingState,
    messageCount: messaging.chatMessages.length,
    waitExpired: false,
  });
  useEffect(() => {
    setFirstRunSeedWaitExpired(false);
    if (!firstRunSeedCandidate) return;
    const timer = window.setTimeout(() => setFirstRunSeedWaitExpired(true), FIRST_RUN_SEED_WAIT_MS);
    return () => window.clearTimeout(timer);
  }, [firstRunSeedCandidate, selectedConversation?.conversationId]);
  const firstRunSeedPending = shouldGuardFirstRunEmptyState({
    selectedSpecialistId: selectedSpecialist?.id ?? null,
    assistantProfileResolved,
    assistantNamingState,
    messageCount: messaging.chatMessages.length,
    waitExpired: firstRunSeedWaitExpired,
  });
  // Who the incoming bubbles belong to. Trợ lý shows its own (colourless)
  // face; specialists show their tinted avatar; humans show their initials.
  const bubbleSpeaker = selectedSpecialist?.id === "troly"
    ? { initials: "", accent: null, avatarSrc: assistantProfile.avatarSrc, assistant: true }
    : selectedSpecialist
      ? { initials: selectedSpecialist.avatar ?? initialsForName(selectedSpecialist.name), accent: selectedSpecialist.accent ?? null, avatarSrc: selectedSpecialist.avatarSrc ?? null }
      : selectedConversation
        ? { initials: selectedConversation.initials, accent: null, avatarSrc: null }
        : null;
  const lastOwnMessage = [...messaging.chatMessages].reverse().find((message) => isHumanOwnedMessage(message, messaging.userId));
  const isRead = Boolean(
    lastOwnMessage &&
    !lastOwnMessage.deliveryState &&
    selectedConversation?.counterpartReadAt &&
    new Date(selectedConversation.counterpartReadAt) >= new Date(lastOwnMessage.created_at),
  );

  useEffect(() => {
    setReplyingTo(null);
    setForwardingMessage(null);
    setNotice(null);
  }, [selectedRosterKey]);

  useLayoutEffect(() => {
    const viewport = viewportRef.current;
    if (!viewport) return;

    if (previousSelectionRef.current !== selectedRosterKey) {
      previousSelectionRef.current = selectedRosterKey;
      previousMessageCountRef.current = 0;
      pendingAnchorRef.current = null;
      initialScrollRef.current = true;
      nearBottomRef.current = true;
    }

    const anchor = pendingAnchorRef.current;
    if (anchor && !messaging.loadingOlderMessages) {
      viewport.scrollTop = anchor.scrollTop + viewport.scrollHeight - anchor.scrollHeight;
      pendingAnchorRef.current = null;
      previousMessageCountRef.current = messaging.chatMessages.length;
      return;
    }

    if (initialScrollRef.current && !messaging.loadingMessages) {
      viewport.scrollTop = viewport.scrollHeight;
      initialScrollRef.current = false;
      previousMessageCountRef.current = messaging.chatMessages.length;
      return;
    }

    if (
      messaging.chatMessages.length !== previousMessageCountRef.current &&
      (nearBottomRef.current || forceBottomRef.current)
    ) {
      viewport.scrollTop = viewport.scrollHeight;
      forceBottomRef.current = false;
    }
    previousMessageCountRef.current = messaging.chatMessages.length;
  }, [messaging.chatMessages.length, messaging.loadingMessages, messaging.loadingOlderMessages, selectedRosterKey]);

  useLayoutEffect(() => {
    if (!scrollTargetId) return;
    const target = messageElementsRef.current.get(scrollTargetId);
    if (!target) return;
    const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)").matches;
    target.scrollIntoView({ behavior: reducedMotion ? "auto" : "smooth", block: "center" });
    setHighlightedMessageId(scrollTargetId);
    setScrollTargetId(null);
    const timer = window.setTimeout(() => setHighlightedMessageId(null), reducedMotion ? 400 : 1_400);
    return () => window.clearTimeout(timer);
  }, [messaging.chatMessages.length, scrollTargetId]);

  function handleMessageScroll() {
    const viewport = viewportRef.current;
    if (!viewport) return;
    nearBottomRef.current = viewport.scrollHeight - viewport.scrollTop - viewport.clientHeight < 96;
    if (
      viewport.scrollTop <= 80 &&
      messaging.hasOlderMessages &&
      !messaging.loadingOlderMessages &&
      !pendingAnchorRef.current
    ) {
      pendingAnchorRef.current = { scrollHeight: viewport.scrollHeight, scrollTop: viewport.scrollTop };
      void messaging.loadOlderMessages();
    }
  }

  async function showOriginalMessage(messageId: string) {
    setScrollTargetId(messageId);
    if (!messageElementsRef.current.has(messageId)) {
      const found = await messaging.loadMessageIntoView(messageId);
      if (!found) setScrollTargetId(null);
    }
  }

  async function recallMessage(message: ChatMessage) {
    setNotice(null);
    if (!await messaging.recallMessage(message.id)) setNotice(t.recallFailed);
  }

  async function forwardTo(conversationId: string) {
    if (!forwardingMessage) return;
    const succeeded = await messaging.forwardMessage(forwardingMessage.id, conversationId);
    setNotice(succeeded ? t.forwardSucceeded : t.forwardFailed);
    if (succeeded) setForwardingMessage(null);
  }

  const workspaceVisible = workspaceOpen && selectedConversation?.kind === "user";
  const workspaceModal = workspaceVisible && !wideViewport;
  const workspaceDialog = workspaceModal && !mobileViewport;
  const hasConversationDetails = selectedConversation?.kind === "user";
  const hasActionSurface = hasConversationDetails;

  useEffect(() => {
    if (!memoryOpen) return;
    const closeMemory = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      event.preventDefault();
      setMemoryOpen(false);
      window.setTimeout(() => memoryTriggerRef.current?.focus(), 0);
    };
    document.addEventListener("keydown", closeMemory);
    return () => document.removeEventListener("keydown", closeMemory);
  }, [memoryOpen]);

  useEffect(() => {
    if (!workspaceModal) return;
    const trapFocus = (event: KeyboardEvent) => {
      if (event.key !== "Tab") return;
      const container = workspaceAsideRef.current;
      if (!container) return;
      const focusable = Array.from(container.querySelectorAll<HTMLElement>(
        'a[href], button:not([disabled]), iframe, [tabindex]:not([tabindex="-1"])',
      )).filter((element) => element.offsetParent !== null);
      if (focusable.length === 0) {
        event.preventDefault();
        return;
      }
      const first = focusable[0]!;
      const last = focusable[focusable.length - 1]!;
      const active = document.activeElement;
      if (event.shiftKey && (active === first || !container.contains(active))) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && (active === last || !container.contains(active))) {
        event.preventDefault();
        first.focus();
      }
    };
    document.addEventListener("keydown", trapFocus);
    return () => document.removeEventListener("keydown", trapFocus);
  }, [workspaceModal]);

  function updateMobileWorkspaceLocation(open: boolean, push = false) {
    if (window.innerWidth >= 800) return;
    const url = new URL(window.location.href);
    if (open) {
      url.searchParams.set("workspace", "details");
      if (selectedConversation?.conversationId) {
        url.searchParams.set("workspace_conversation", selectedConversation.conversationId);
        url.searchParams.delete("specialist");
      }
      url.searchParams.delete("resource");
    } else {
      url.searchParams.delete("workspace");
      url.searchParams.delete("resource");
      url.searchParams.delete("specialist");
      url.searchParams.delete("workspace_conversation");
    }
    window.history[push ? "pushState" : "replaceState"]({ atumWorkspace: open }, "", url);
  }

  function openWorkspace(explicit: boolean) {
    if (explicit) {
      requestWorkspaceHeadingFocus({
        workspaceVisible,
        phase: workspaceVisible ? "open" : "idle",
        pending: pendingWorkspaceHeadingFocusRef,
        setFocus: setFocusWorkspaceHeading,
        requestFrame: window.requestAnimationFrame,
      });
    } else {
      setFocusWorkspaceHeading(false);
      pendingWorkspaceHeadingFocusRef.current = false;
    }
    setWorkspaceOpen(true);
    updateMobileWorkspaceLocation(true, !workspaceVisible);
  }

  function closeWorkspace(restoreFocus = true) {
    const restoreTarget = workspaceTriggerRef.current;
    setWorkspaceOpen(false);
    pendingWorkspaceHeadingFocusRef.current = false;
    setFocusWorkspaceHeading(false);
    updateMobileWorkspaceLocation(false);
    if (restoreFocus) {
      if (workspaceAsideRef.current?.contains(document.activeElement)) restoreTarget?.focus();
      window.requestAnimationFrame(() => restoreTarget?.focus());
    }
  }

  useEffect(() => {
    const syncFromLocation = () => {
      if (window.innerWidth >= 800) return;
      const params = new URLSearchParams(window.location.search);
      const tool = params.get("workspace");
      if (!tool) {
        setWorkspaceOpen(false);
        return;
      }
      const workspaceConversationId = params.get("workspace_conversation");
      const requestedEntry = workspaceConversationId
        ? allRoster.find((entry) => entry.conversationId === workspaceConversationId)
        : null;
      if (requestedEntry && requestedEntry.rosterKey !== selectedRosterKey) {
        setSelectedRosterKey(requestedEntry.rosterKey);
        setMobileRosterOpen(false);
        return;
      }
      if (tool === "details" && hasConversationDetails) {
        setWorkspaceOpen(true);
      }
    };
    syncFromLocation();
    window.addEventListener("popstate", syncFromLocation);
    return () => window.removeEventListener("popstate", syncFromLocation);
  }, [allRoster, hasConversationDetails, selectedRosterKey]);

  useEffect(() => {
    const saved = Number(window.localStorage.getItem("atum.action-workspace.width"));
    if (Number.isFinite(saved)) setWorkspaceWidth(clampWorkspaceWidth(saved));
  }, []);

  useEffect(() => {
    const syncMaximum = () => {
      const maximum = Math.max(360, Math.min(640, window.innerWidth - 776));
      setWorkspaceMaxWidth(maximum);
      setWorkspaceWidth((current) => Math.min(current, maximum));
    };
    syncMaximum();
    window.addEventListener("resize", syncMaximum);
    return () => window.removeEventListener("resize", syncMaximum);
  }, []);

  function clampWorkspaceWidth(value: number) {
    const viewportMaximum = Math.max(360, Math.min(640, window.innerWidth - 776));
    return Math.max(360, Math.min(viewportMaximum, value));
  }

  function saveWorkspaceWidth(value: number) {
    const next = clampWorkspaceWidth(value);
    setWorkspaceWidth(next);
    window.localStorage.setItem("atum.action-workspace.width", String(next));
  }

  function startWorkspaceResize(event: ReactPointerEvent<HTMLDivElement>) {
    if (!wideViewport) return;
    event.preventDefault();
    const startX = event.clientX;
    const startWidth = workspaceWidth;
    const move = (moveEvent: PointerEvent) => saveWorkspaceWidth(startWidth + startX - moveEvent.clientX);
    const stop = () => {
      window.removeEventListener("pointermove", move);
      window.removeEventListener("pointerup", stop);
    };
    window.addEventListener("pointermove", move);
    window.addEventListener("pointerup", stop, { once: true });
  }

  function resizeWorkspaceWithKeyboard(event: ReactKeyboardEvent<HTMLDivElement>) {
    const next = event.key === "ArrowLeft" ? workspaceWidth + 16
      : event.key === "ArrowRight" ? workspaceWidth - 16
        : event.key === "Home" ? 360
          : event.key === "End" ? 640
            : null;
    if (next === null) return;
    event.preventDefault();
    saveWorkspaceWidth(next);
  }

  return (
    <main aria-hidden={memoryModalOpen || undefined} inert={memoryModalOpen || undefined} className="app-shell-root flex h-dvh min-h-[520px] gap-2.5 overflow-hidden bg-desk p-2.5 text-ink">
      {/*
        The rail is bare on the desk — no plate, no hairline. Only the logo
        tile and the icon buttons carry surface. (Design document, Lượt 2 2a.)
      */}
      <nav aria-label={t.primaryNavigation} aria-hidden={workspaceModal || undefined} inert={workspaceModal || undefined} className="flex w-[52px] shrink-0 flex-col items-center gap-1.5 py-1.5">
        <AtumTile size={30} radius={9} />
        <div className="mt-[18px] flex flex-col gap-1">
          <button
            onClick={() => { setMemoryOpen(false); setMobileRosterOpen(true); }}
            aria-label={t.conversationsAction}
            className="grid h-8 w-8 place-items-center rounded-[10px] border border-line-card bg-card text-ink shadow-[var(--shadow-card)] hover:bg-panel"
          >
            <ConversationIcon />
          </button>
          <button
            ref={memoryTriggerRef}
            type="button"
            onClick={() => { setMemoryScopeRequest(null); setMemoryOpen((current) => !current); setMobileRosterOpen(true); }}
            aria-label={t.sharedMemory}
            title={t.sharedMemory}
            aria-pressed={memoryOpen}
            className="icon-button h-8 w-8 rounded-[10px]"
          >
            <MemoryIcon />
          </button>
          {/* Contacts, directly above settings, per the founder's placement. */}
          <button type="button" onClick={() => setContactsOpen(true)} aria-label={t.contacts} title={t.contacts} className="icon-button h-8 w-8 rounded-[10px]">
            <ContactsIcon />
          </button>
          <button type="button" onClick={() => setSettingsOpen(true)} aria-label={t.settingsAction} className="icon-button h-8 w-8 rounded-[10px]">
            <SettingsIcon />
          </button>
        </div>
        {/* Account area at the foot of the rail — where the design document
            puts the user's own chip. The QR code is the user's identity. */}
        <a href="/qr" aria-label={t.myQr} title={t.myQr} className="icon-button mt-auto h-8 w-8 rounded-[10px]">
          <QrIcon />
        </a>
      </nav>

      <aside aria-hidden={workspaceModal || undefined} inert={workspaceModal || undefined} className={`shell-surface fixed inset-y-2.5 left-[72px] z-20 w-[calc(100%-82px)] shrink-0 overflow-y-auto rounded-[var(--r-surface)] border border-line bg-panel shadow-[var(--lifted-shadow)] transition-transform duration-300 ease-[var(--ease)] motion-reduce:transition-none min-[800px]:static min-[800px]:w-[274px] min-[800px]:translate-x-0 min-[800px]:shadow-[var(--shadow-panel)] ${mobileRosterOpen ? "translate-x-0" : "-translate-x-[calc(100%+16px)]"}`}>
        {memoryOpen ? <MemoryPane copy={t} locale={locale} scopeRequest={memoryScopeRequest} onModalChange={setMemoryModalOpen} onClose={() => { setMemoryOpen(false); memoryTriggerRef.current?.focus(); }} onReturnToConversation={() => { setMemoryOpen(false); setMobileRosterOpen(false); window.requestAnimationFrame(() => document.getElementById("message")?.focus()); }} /> : <>
        {/*
          The roster is a list of conversations and nothing else. "Liên hệ" and
          "Mã QR" moved to the nav rail — they are account actions, not
          conversations, and the design document's roster header carries only
          the title.
        */}
        <header className="px-[18px] pb-2.5 pt-[18px]">
          <h1 className="text-base font-semibold tracking-[-0.02em]">{t.conversations}</h1>
        </header>
        {!messaging.loading && messaging.loadFailed ? <p role="status" className="px-[18px] py-3 text-xs text-ink-muted">{t.loadFailed}</p> : null}
        <ul className="flex flex-col gap-px px-2.5 pb-2.5">
          {roster.map((conversation) => {
            const selected = conversation.rosterKey === selectedConversation?.rosterKey;
            const specialist = conversation.specialist;
            const muted = specialist?.status === "coming_soon";
            const preview = conversation.lastMessagePreview
              || (specialist?.subtitle ? specialist.subtitle[locale] : null)
              || (conversation.kind === "user" ? t.humanConversation : "");
            return (
              <li key={conversation.rosterKey} className="relative">
                <button
                  onClick={() => void selectRosterEntry(conversation)}
                  aria-current={selected ? "page" : undefined}
                  onContextMenu={(event) => {
                    if (conversation.kind !== "user") return;
                    event.preventDefault();
                    setRosterActionsId(conversation.rosterKey);
                  }}
                  className={`roster-row flex min-h-[52px] w-full items-center gap-[11px] rounded-[var(--r-row)] px-2.5 py-[9px] text-left ${selected ? "roster-row-selected" : "hover:bg-hover"} ${muted ? "opacity-60 hover:opacity-80" : ""}`}
                >
                  <span onClick={(event) => { const contact = conversation.counterpartUserId ? contactByUser.get(conversation.counterpartUserId) : null; if (contact) { event.stopPropagation(); setSelectedContact(contact); } }}>
                    <Avatar
                      size={34}
                      round={conversation.kind === "user"}
                      accent={specialist?.accent ?? null}
                      src={specialist?.id === "troly" ? assistantProfile.avatarSrc : specialist?.avatarSrc ?? null}
                      glyph={specialist?.avatar ?? null}
                      initials={conversation.initials}
                      assistant={specialist?.id === "troly"}
                      verifiedLabel={specialist?.verified ? t.verified : null}
                      presence={conversation.kind === "user"}
                      ringClass={selected ? "ring-card" : "ring-panel"}
                    />
                  </span>
                  <span className="min-w-0 flex-1">
                    {/* Name stays in ink; the accent lives on the avatar. */}
                    <span className="flex items-center gap-1.5 text-sm font-medium tracking-[-0.01em]">
                      <span className="truncate">{conversation.name}</span>
                    </span>
                    {preview ? <span className={`block truncate text-[11px] text-ink-muted ${specialist && !conversation.lastMessagePreview ? "italic" : ""}`}>{preview}</span> : null}
                  </span>
                  {conversation.unreadCount > 0 ? (
                    <span className="flex shrink-0 items-center gap-1">
                      <span
                        aria-label={t.unreadMessages(conversation.unreadCount)}
                        className="unread-badge grid h-[18px] min-w-[18px] place-items-center rounded-full bg-ink px-1.5 text-[10px] font-semibold text-card"
                      >
                        {conversation.unreadCount > 99 ? "99+" : conversation.unreadCount}
                      </span>
                    </span>
                  ) : null}
                </button>
                {conversation.kind === "user" ? (
                  <button
                    type="button"
                    onClick={() => setRosterActionsId((current) => current === conversation.rosterKey ? null : conversation.rosterKey)}
                    aria-label={t.conversationActions}
                    className="absolute right-1.5 top-3 z-10 flex h-11 w-11 items-center justify-center rounded-lg text-lg text-ink-muted hover:bg-hover"
                  >⋮</button>
                ) : null}
                {rosterActionsId === conversation.rosterKey ? (
                  <div className="absolute right-2 top-14 z-30 min-w-36 rounded-lg border border-line bg-card p-1 shadow-[var(--shadow-card)]">
                    <button type="button" onClick={() => void updateArchive(conversation, true)} className="min-h-11 w-full rounded-md px-3 text-left text-sm hover:bg-hover">{t.archive}</button>
                  </div>
                ) : null}
              </li>
            );
          })}
        </ul>
        {archivedRoster.length > 0 ? (
          <section className="border-t border-line px-2 py-2">
            <button
              type="button"
              onClick={() => setArchivedOpen((open) => !open)}
              aria-expanded={archivedOpen}
              className="flex min-h-11 w-full items-center justify-between rounded-lg px-3 text-left text-xs font-semibold uppercase tracking-wide text-ink-muted hover:bg-hover"
            >
              <span>{t.archived}</span><span aria-hidden>{archivedOpen ? "−" : "+"}</span>
            </button>
            {archivedOpen ? (
              <ul className="space-y-1">
                {archivedRoster.map((conversation) => (
                  <li key={conversation.id} className="flex min-h-[60px] items-center rounded-xl hover:bg-hover">
                    <button type="button" onClick={() => void selectRosterEntry(conversation)} className="flex min-w-0 flex-1 items-center gap-3 px-3 py-2 text-left">
                      <span className="flex h-9 w-9 shrink-0 items-center justify-center rounded-full bg-avatar text-xs font-semibold">{conversation.initials}</span>
                      <span className="min-w-0 flex-1"><strong className="block truncate text-sm font-medium">{conversation.name}</strong><span className="block truncate text-xs text-ink-muted">{conversation.lastMessagePreview || t.humanConversation}</span></span>
                    </button>
                    <button type="button" onClick={() => void updateArchive(conversation, false)} className="mr-1 min-h-11 rounded-lg px-2 text-xs text-ink-soft hover:bg-hover">{t.unarchive}</button>
                  </li>
                ))}
              </ul>
            ) : null}
          </section>
        ) : null}
        {messaging.loading ? <ConversationSkeleton /> : null}
        {/* "Liên hệ đã lưu" removed — contacts live in their own modal, opened
            from the nav rail. The roster shows conversations only. */}
        </>}
      </aside>

      <section aria-hidden={workspaceModal || undefined} inert={workspaceModal || undefined} className="shell-surface chat-surface relative flex min-w-0 flex-1 flex-col overflow-hidden min-[1280px]:min-w-[420px]">
      {intakeLocked && selectedSpecialist ? (
        <IntakeGate
          key={intakeKey}
          specialist={selectedSpecialist}
          userId={messaging.userId}
          locale={locale}
          authConfigured={messaging.configured}
          onComplete={unlockSelectedIntake}
        />
      ) : null}
      {/*
        Trợ lý's first open: name + handle + avatar, pane-scoped exactly like
        the Moon gate (D4 amendment) but skippable.
      */}
      {assistantNamingOpen ? (
        <AssistantNamingGate
          locale={locale}
          defaultAvatar={<AssistantMark className="h-7 w-7" />}
          onComplete={(profile) => {
            setAssistantProfile(profile);
            setAssistantNamed(true);
          }}
        />
      ) : null}
        <header className="chat-header z-10 flex h-[60px] shrink-0 items-center justify-between gap-3 px-[18px] backdrop-blur-[20px] backdrop-saturate-[180%]">
          <div className="flex min-w-0 items-center gap-[11px]">
            <button type="button" onClick={() => { setMemoryOpen(false); setMobileRosterOpen(true); }} aria-label={t.backToConversations} title={t.backToConversations} className="icon-button relative h-[30px] w-[30px] min-[800px]:hidden">
              <BackIcon />
            </button>
            {selectedConversation ? (
              <Avatar
                size={30}
                round={selectedConversation.kind === "user"}
                accent={selectedSpecialist?.accent ?? null}
                src={selectedSpecialist?.id === "troly" ? assistantProfile.avatarSrc : selectedSpecialist?.avatarSrc ?? null}
                glyph={selectedSpecialist?.avatar ?? null}
                initials={selectedConversation.initials}
                assistant={selectedSpecialist?.id === "troly"}
                verifiedLabel={selectedSpecialist?.verified ? t.verified : null}
                ringClass="ring-chat"
              />
            ) : null}
            <div className="min-w-0">
            <div className="flex items-center gap-1.5">
              <h2 className="truncate text-sm font-semibold tracking-[-0.015em]">{selectedConversation?.name ?? t.conversations}</h2>
            </div>
            {selectedSpecialist?.subtitle ? <p className="truncate text-[11px] italic text-ink-muted">{selectedSpecialist.subtitle[locale]}</p> : selectedConversation?.kind === "user" ? (
              <p className="flex items-center gap-1.5 text-[11px] text-ink-muted">{selectedConversation.mode === "anonymous"
                ? selectedConversation.anonymousSourceLabel || t.anonymousConversation
                : messaging.counterpartTyping ? <><span>{t.typing}</span><span aria-hidden className="typing-dots"><i /><i /><i /></span></> : t.person}</p>
            ) : null}
            </div>
          </div>
          <div className="flex items-center gap-2">
            {selectedConversation?.kind === "user" && selectedConversation.mode === "normal" ? (
              <div className="relative">
                <button type="button" onClick={() => setConversationActionsOpen((open) => !open)} aria-label={t.conversationActions} aria-expanded={conversationActionsOpen} className="icon-button h-[30px] w-[30px] text-base">⋮</button>
                {conversationActionsOpen ? (
                  <div className="absolute right-0 top-10 z-30 min-w-40 rounded-lg border border-line bg-card p-1 shadow-[var(--shadow-card)]">
                    <button type="button" onClick={() => void updateArchive(selectedConversation, !selectedConversation.archivedAt)} className="min-h-11 w-full rounded-md px-3 text-left text-sm hover:bg-hover">{selectedConversation.archivedAt ? t.unarchive : t.archive}</button>
                  </div>
                ) : null}
              </div>
            ) : null}
            {hasActionSurface ? (
              <button
                ref={workspaceTriggerRef}
                type="button"
                onClick={() => workspaceVisible ? closeWorkspace(false) : openWorkspace(true)}
                aria-label={hasConversationDetails ? t.conversationDetails : t.screen}
                title={hasConversationDetails ? t.conversationDetails : t.screen}
                aria-expanded={workspaceVisible}
                aria-pressed={workspaceVisible}
                className="icon-button h-[30px] w-[30px]"
              >
                <PanelIcon />
              </button>
            ) : null}
          </div>
        </header>

        <div
          ref={viewportRef}
          onScroll={handleMessageScroll}
          aria-hidden={paneGated || undefined}
          inert={paneGated || undefined}
          className={`message-viewport flex-1 overflow-y-auto transition-[filter,opacity] duration-200 motion-reduce:transition-none ${paneGated ? "pointer-events-none select-none blur-[2px] opacity-50" : ""}`}
        >
          {selectedComingSoon && selectedSpecialist ? (
            <ComingSoonCard key={`${selectedSpecialist.id}:${locale}`} specialist={selectedSpecialist} locale={locale} copy={t} />
          ) : canMessageConversation ? (
            <div className="mx-auto flex min-h-full w-full max-w-[700px] flex-col justify-end gap-4 px-4 py-6 sm:px-7 sm:py-[26px]" aria-live="polite">
              {messaging.loadingMessages ? <MessageSkeleton /> : null}
              {messaging.loadingOlderMessages ? (
                <div className="history-loader" role="status">
                  <span className="history-loader-dot" aria-hidden />
                  <span>{t.loadingHistory}</span>
                </div>
              ) : null}
              {messaging.messageLoadFailed ? <p role="status" className="text-center text-xs text-ink-muted">{t.loadFailed}</p> : null}
              {!messaging.loadingMessages && messaging.chatMessages.length === 0 ? <FirstRunEmptyGuard active={firstRunSeedPending} status={t.firstRunPreparing}>{(
                <div className="my-auto flex flex-col items-center text-center">
                  <Avatar size={44} round={selectedConversation?.kind === "user"} accent={selectedSpecialist?.accent ?? null} src={selectedSpecialist?.id === "troly" ? assistantProfile.avatarSrc : selectedSpecialist?.avatarSrc ?? null} glyph={selectedSpecialist?.avatar ?? null} initials={selectedConversation?.initials ?? "A"} assistant={selectedSpecialist?.id === "troly"} verifiedLabel={selectedSpecialist?.verified ? t.verified : null} ringClass="ring-chat" />
                  <p className="mt-4 text-sm font-medium">{t.startConversation(selectedConversation?.name ?? "Atum")}</p>
                </div>
              )}</FirstRunEmptyGuard> : null}
              {messaging.chatMessages.map((message) => {
                const quote = message.reply_to_message_id
                  ? messaging.chatMessages.find((candidate) => candidate.id === message.reply_to_message_id) ?? messaging.messageQuotes[message.reply_to_message_id] ?? null
                  : null;
                return (
                  <Fragment key={message.id}>
                  <MessageBubble
                    elementRef={(element) => {
                      if (element) messageElementsRef.current.set(message.id, element);
                      else messageElementsRef.current.delete(message.id);
                    }}
                    highlighted={highlightedMessageId === message.id}
                    message={message}
                    quote={quote}
                    speaker={messageSpeaker(message, bubbleSpeaker)}
                    own={isHumanOwnedMessage(message, messaging.userId)}
                    userId={messaging.userId}
                    reactions={messaging.reactions.filter((reaction) => reaction.message_id === message.id)}
                    copy={t}
                    onReply={() => setReplyingTo(message)}
                    onRecall={() => void recallMessage(message)}
                    onForward={() => setForwardingMessage(message)}
                    allowReactions={selectedConversation?.mode !== "anonymous"}
                    allowForward={selectedConversation?.mode !== "anonymous"}
                    onToggleReaction={(emoji) => void messaging.toggleReaction(message.id, emoji)}
                    onShowOriginal={(id) => void showOriginalMessage(id)}
                    onRetry={() => messaging.retry(message.localId ?? message.id)}
                    onRetryDispatch={() => void retrySpecialistDispatch(message)}
                    onOpenMemorySettings={({ appSlug, appName }) => {
                      setMemoryScopeRequest((current) => ({ appSlug, appName, requestId: (current?.requestId ?? 0) + 1 }));
                      setMemoryOpen(true);
                      setMobileRosterOpen(true);
                    }}
                    onOpenResource={() => undefined}
                    panelOpenResourceId={null}
                    panelResourceStates={{}}
                    assistantName={assistantProfile.name}
                    onIntroductionDecision={(decision, shareMemory) => decideIntroduction(message, decision, shareMemory)}
                  />
                  </Fragment>
                );
              })}
              {lastOwnMessage && !lastOwnMessage.deliveryState && selectedConversation?.mode !== "anonymous" ? <p className="message-receipt self-end">{isRead ? t.read : t.delivered}</p> : null}
            </div>
          ) : (
            <div className="mx-auto flex h-full w-full max-w-[700px] flex-col justify-center px-4 sm:px-7"><FirstRunEmptyGuard active={firstRunSeedPending} status={t.firstRunPreparing}><div className="mx-auto flex max-w-sm flex-col items-center justify-center px-6 text-center">
              <Avatar size={44} round={selectedConversation?.kind === "user"} accent={selectedSpecialist?.accent ?? null} src={selectedSpecialist?.id === "troly" ? assistantProfile.avatarSrc : selectedSpecialist?.avatarSrc ?? null} glyph={selectedSpecialist?.avatar ?? null} initials={selectedConversation?.initials ?? "A"} assistant={selectedSpecialist?.id === "troly"} verifiedLabel={selectedSpecialist?.verified ? t.verified : null} ringClass="ring-chat" />
              <p className="mt-4 text-sm font-medium">{selectedConversationPending ? t.openingConversation : t.startConversation(selectedConversation?.name ?? "Atum")}</p>
              <p className="mt-1.5 text-[11px] leading-[1.55] text-ink-faint">{selectedConversationPending ? t.openingConversation : t.messagesAppear}</p>
            </div></FirstRunEmptyGuard></div>
          )}
        </div>

        {/*
          Complaint 2, composer. One finished block per the design document:
          a contextual status strip on top (reply target, in-flight send, or a
          notice), the writing row beneath, 18px corner, its own elevation.
          No control row is invented — it carries only real state.
        */}
        <div aria-hidden={paneGated || undefined} inert={paneGated || undefined} className={`shrink-0 px-4 pb-5 sm:px-7 transition-[filter,opacity] duration-200 motion-reduce:transition-none ${paneGated ? "pointer-events-none select-none blur-[2px] opacity-50" : ""}`}>
          <form onSubmit={submitMessage} className="composer">
            {!canSendConversation && canMessageConversation ? (
              <div className="composer-strip" role="status">
                <span className="min-w-0 flex-1 truncate">{t.cannotSendConversation}</span>
              </div>
            ) : replyingTo ? (
              <div className="composer-strip">
                <span aria-hidden className="h-[26px] w-0.5 flex-none rounded-full bg-ink-muted" />
                <span className="min-w-0 flex-1">
                  <span className="message-quote-label block text-ink-muted">{t.replyingTo}</span>
                  <span className="block truncate text-[12px] text-ink-soft">{replyingTo.recalled_at ? t.recalledMessage : replyingTo.content}</span>
                </span>
                <button type="button" onClick={() => setReplyingTo(null)} aria-label={t.cancelReply} className="icon-button h-6 w-6 text-[13px]">×</button>
              </div>
            ) : messaging.sending ? (
              <div className="composer-strip" role="status">
                <span aria-hidden className="progress-dot" />
                <span className="min-w-0 flex-1 truncate">{t.sendingMessage}</span>
                <span aria-hidden className="progress-spinner" />
              </div>
            ) : notice ? (
              <div className="composer-strip" role="status">
                <span className="min-w-0 flex-1 truncate">{notice}</span>
                <button type="button" onClick={() => setNotice(null)} aria-label={t.close} className="icon-button h-6 w-6 text-[13px]">×</button>
              </div>
            ) : null}
            <div className="composer-row">
              <label className="sr-only" htmlFor="message">{t.messageLabel}</label>
              <textarea
                ref={messageInputRef}
                id="message"
                rows={1}
                value={draft}
                onChange={(event) => {
                  setDraft(event.target.value);
                  if (event.target.value) messaging.noteTyping();
                }}
                onKeyDown={(event) => {
                  if (!shouldSubmitComposerKey({
                    key: event.key,
                    shiftKey: event.shiftKey,
                    isComposing: event.nativeEvent.isComposing,
                    keyCode: event.nativeEvent.keyCode,
                  })) return;
                  event.preventDefault();
                  event.currentTarget.form?.requestSubmit();
                }}
                disabled={!canSendConversation || paneGated || selectedComingSoon}
                placeholder={!canSendConversation && canMessageConversation ? t.cannotSendConversation : selectedComingSoon && selectedConversation ? t.specialistUnavailable(selectedConversation.name) : selectedConversationPending ? t.openingConversation : selectedConversation?.kind === "user" ? t.messagePerson(selectedConversation.name) : t.messageSpecialist(selectedConversation?.name ?? "Atum")}
                className="composer-input"
                aria-describedby="composer-keyboard-hint"
              />
              <span id="composer-keyboard-hint" className="sr-only">{t.composerHint}</span>
              <button
                type="submit"
                disabled={paneGated || !canSendConversation || selectedComingSoon || !draft.trim() || messaging.sending}
                aria-label={t.send}
                title={t.send}
                className="composer-send"
              >
                <svg aria-hidden viewBox="0 0 16 16" className="h-4 w-4" fill="none" stroke="currentColor" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round"><path d="M8 12.8V3.6M4.3 7.3 8 3.5l3.7 3.8" /></svg>
              </button>
            </div>
          </form>
        </div>
      </section>

      {workspaceVisible && !wideViewport ? (
        <button
          type="button"
          aria-label={t.close}
          className="dialog-backdrop fixed inset-0 z-20 cursor-default bg-ink-deep/25 backdrop-blur-[2px]"
          onClick={() => closeWorkspace()}
        />
      ) : null}

      {workspaceVisible ? (
        <aside
          ref={workspaceAsideRef}
          role={workspaceModal ? (workspaceDialog ? "dialog" : "region") : undefined}
          aria-modal={workspaceDialog || undefined}
          aria-label={t.conversationDetails}
          className="shell-surface fixed inset-y-2.5 left-[72px] right-2.5 z-30 min-w-0 overflow-hidden rounded-[var(--r-surface)] border border-line bg-panel shadow-[var(--lifted-shadow)] min-[800px]:left-auto min-[800px]:w-[min(560px,calc(100vw-94px))] min-[1280px]:static min-[1280px]:inset-auto min-[1280px]:z-auto min-[1280px]:h-auto min-[1280px]:shrink-0 min-[1280px]:shadow-[var(--shadow-panel)]"
          style={wideViewport ? { width: workspaceWidth, position: "relative" } : undefined}
        >
          {wideViewport ? (
            <div
              role="separator"
              tabIndex={0}
              aria-label={t.workspaceResize}
              aria-orientation="vertical"
              aria-valuemin={360}
              aria-valuemax={workspaceMaxWidth}
              aria-valuenow={workspaceWidth}
              onPointerDown={startWorkspaceResize}
              onKeyDown={resizeWorkspaceWithKeyboard}
              className="absolute inset-y-0 left-0 z-10 w-2 -translate-x-1/2 cursor-col-resize outline-none focus:bg-ink/10"
            />
          ) : null}
          <div className="h-full" style={wideViewport ? { width: workspaceWidth } : undefined}>
            <ConversationDetails
              title={t.conversationDetails}
              closeLabel={t.close}
              membersLabel={t.members}
              members={selectedMembers}
              focusHeading={focusWorkspaceHeading}
              onClose={() => { if (workspaceVisible) closeWorkspace(); }}
            />
          </div>
        </aside>
      ) : null}

      {forwardingMessage ? (
        <ForwardDialog
          copy={t}
          conversations={realConversations.filter((conversation) => conversation.id !== messaging.selectedId)}
          onForward={(conversationId) => void forwardTo(conversationId)}
          onClose={() => setForwardingMessage(null)}
        />
      ) : null}

      {contactsOpen ? <ContactsDialog copy={t} contacts={contactBook.contacts} onRefresh={contactBook.refresh} onClose={() => setContactsOpen(false)} onSelect={setSelectedContact} /> : null}
      {settingsOpen ? <SettingsDialog copy={t} locale={locale} onLocaleChange={updateLocale} onClose={() => setSettingsOpen(false)} /> : null}
      {selectedContact ? <ContactSheet copy={t} contact={selectedContact} onClose={() => setSelectedContact(null)} onRename={async (alias) => { const ok = await contactBook.rename(selectedContact.contact_user_id, alias); if (ok) setSelectedContact((current) => current ? { ...current, alias: alias.trim() || null } : null); return ok; }} /> : null}

    </main>
  );
}

function ConversationDetails({
  title,
  closeLabel,
  membersLabel,
  members,
  focusHeading,
  onClose,
}: {
  title: string;
  closeLabel: string;
  membersLabel: string;
  members: Array<{ id: string; name: string; handle: string | null }>;
  focusHeading: boolean;
  onClose: () => void;
}) {
  const headingRef = useRef<HTMLHeadingElement | null>(null);
  useEffect(() => {
    if (focusHeading) headingRef.current?.focus();
  }, [focusHeading]);
  useEffect(() => {
    const closeOnEscape = (event: KeyboardEvent) => {
      if (event.key === "Escape") onClose();
    };
    window.addEventListener("keydown", closeOnEscape);
    return () => window.removeEventListener("keydown", closeOnEscape);
  }, [onClose]);
  return (
    <div className="flex h-full min-w-0 flex-col gap-4 p-3.5">
      <div className="flex items-center gap-2">
        <h2 ref={headingRef} tabIndex={-1} className="min-w-0 flex-1 truncate text-sm font-semibold outline-none">{title}</h2>
        <button type="button" onClick={onClose} aria-label={closeLabel} className="icon-button h-8 w-8"><span aria-hidden>×</span></button>
      </div>
      <section className="dock-card">
        <div className="dock-card-head"><span className="label">{membersLabel}</span></div>
        <ul>
          {members.map((member) => (
            <li key={member.id} className="border-b border-line px-3 py-3 text-xs last:border-b-0">
              <strong className="block truncate font-medium">{member.name}</strong>
              {member.handle ? <span className="text-ink-muted">@{member.handle}</span> : null}
            </li>
          ))}
        </ul>
      </section>
    </div>
  );
}

function ComingSoonCard({ specialist, locale, copy }: { specialist: SpecialistConfig; locale: Locale; copy: ShellCopy }) {
  const [state, setState] = useState<"idle" | "saving" | "saved" | "failed">("idle");
  const bio = specialist.bio;
  if (!bio) return null;

  async function recordInterest() {
    if (state === "saving" || state === "saved") return;
    setState("saving");
    const response = await fetch(`/api/specialists/${encodeURIComponent(specialist.id)}/interest`, { method: "POST" }).catch(() => null);
    setState(response?.ok ? "saved" : "failed");
  }

  return (
    <div className="bio-card-stage flex min-h-full items-center justify-center bg-panel/45 px-6 py-8">
      <article className="bio-card w-full max-w-lg overflow-hidden rounded-[var(--r-surface)] border border-line bg-card shadow-[var(--lifted-shadow)]">
        <div className="p-7 sm:p-9">
          <span className="label inline-flex rounded-full bg-panel px-2.5 py-1">{copy.comingSoon}</span>
          <div className="mt-6 flex items-center gap-4">
            <Avatar size={56} accent={specialist.accent ?? null} src={specialist.avatarSrc ?? null} glyph={specialist.avatar ?? null} initials={initialsForName(specialist.name)} verifiedLabel={specialist.verified ? copy.verified : null} ringClass="ring-card" />
            <div className="min-w-0">
              <h2 className="text-xl font-semibold tracking-[-0.02em]">{specialist.name}</h2>
              {specialist.subtitle ? <p className="mt-0.5 text-[13px] italic text-ink-muted">{specialist.subtitle[locale]}</p> : null}
            </div>
          </div>
          <p className="mt-6 text-[13px] leading-[1.6] text-ink-soft">{bio.description[locale]}</p>
          <h3 className="label mt-6">{copy.willHelpWith}</h3>
          <ul className="mt-3 flex flex-col gap-2.5">
            {bio.capabilities.map((capability) => (
              <li key={capability[locale]} className="flex gap-2.5 text-[13px] leading-[1.5] text-ink">
                <span aria-hidden className="mt-[3px] grid h-4 w-4 shrink-0 place-items-center rounded-full" style={{ background: tint(specialist.accent, 0.14) ?? "var(--hover)", color: specialist.accent ?? "var(--ink-muted)" }}><CheckIcon className="h-2.5 w-2.5" /></span>
                <span>{capability[locale]}</span>
              </li>
            ))}
          </ul>
          <button type="button" disabled={state === "saving" || state === "saved"} onClick={() => void recordInterest()} className="mt-7 min-h-11 w-full rounded-[var(--r-control)] bg-ink px-4 text-[13px] font-semibold text-card shadow-[var(--shadow-tile)] hover:bg-ink-deep disabled:bg-avatar disabled:text-ink-faint disabled:shadow-none motion-reduce:transition-none">
            {state === "saved" ? copy.interestRecorded : copy.notifyAtLaunch}
          </button>
          {state === "failed" ? <p role="status" className="mt-2 text-center text-[11px] text-danger">{copy.interestFailed}</p> : null}
        </div>
      </article>
    </div>
  );
}

type BubbleSpeaker = { initials: string; accent: string | null; avatarSrc: string | null; glyph?: string | null; assistant?: boolean } | null;

type AssistantIdentitySnapshot = {
  avatar_url: string | null;
  id: string;
  display_name: string;
  avatar: string | null;
};

function assistantIdentitySnapshot(message: ChatMessage): AssistantIdentitySnapshot | null {
  if (message.sender_type !== "assistant") return null;
  const candidate = message.metadata.assistant_identity;
  if (!candidate || typeof candidate !== "object" || Array.isArray(candidate)) return null;
  const identity = candidate as Record<string, unknown>;
  if (identity.id !== message.sender_id || typeof identity.owner_user_id !== "string" || !identity.owner_user_id
    || typeof identity.display_name !== "string" || !identity.display_name.trim()
    || !(identity.avatar === null || typeof identity.avatar === "string")
    || typeof identity.revision !== "number" || !Number.isSafeInteger(identity.revision) || identity.revision < 1) return null;
  return { id: identity.id, display_name: identity.display_name, avatar: identity.avatar,
    avatar_url: typeof identity.avatar_url === "string" && identity.avatar_url.length <= 2048 && /^https:\/\//.test(identity.avatar_url) ? identity.avatar_url : null };
}

export function messageSpeaker(message: ChatMessage, fallback: BubbleSpeaker): BubbleSpeaker {
  const identity = assistantIdentitySnapshot(message);
  if (!identity) return fallback;
  return {
    initials: initialsForName(identity.display_name),
    accent: null,
    avatarSrc: identity.avatar_url,
    glyph: identity.avatar_url ? null : identity.avatar,
  };
}

/** A hosted assistant can share an owner, never that owner's mutation rights. */
export function isHumanOwnedMessage(message: ChatMessage, userId: string | null): boolean {
  return message.sender_type === "user" && userId !== null && message.sender_id === userId;
}

/** The source message retains each target's server-owned terminal state. */
export function pendingAddressedDispatchName(metadata: Record<string, unknown>): string | null {
  if (!Array.isArray(metadata.target_dispatches)) return null;
  const names = [...new Set(metadata.target_dispatches.flatMap((entry) => {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) return [];
    const dispatch = entry as Record<string, unknown>;
    return (dispatch.state === "pending" || dispatch.state === "processing")
      && typeof dispatch.display_name === "string" && dispatch.display_name.trim()
      ? [dispatch.display_name] : [];
  }))];
  return names.length > 0 ? names.slice(0, 3).join(", ") : null;
}

export function MessageBubble({
  message,
  quote,
  speaker,
  own,
  userId,
  reactions,
  copy,
  highlighted,
  elementRef,
  onReply,
  onRecall,
  onForward,
  allowReactions,
  allowForward,
  onToggleReaction,
  onShowOriginal,
  onRetry,
  onRetryDispatch,
  onOpenMemorySettings,
  onOpenResource,
  panelOpenResourceId,
  panelResourceStates,
  assistantName,
  onIntroductionDecision,
}: {
  message: ChatMessage;
  quote: Pick<ChatMessage, "id" | "sender_id" | "content" | "recalled_at"> | null;
  speaker: BubbleSpeaker;
  own: boolean;
  userId: string | null;
  reactions: MessageReaction[];
  copy: ShellCopy;
  highlighted: boolean;
  elementRef: (element: HTMLDivElement | null) => void;
  onReply: () => void;
  onRecall: () => void;
  onForward: () => void;
  allowReactions: boolean;
  allowForward: boolean;
  onToggleReaction: (emoji: string) => void;
  onShowOriginal: (id: string) => void;
  onRetry: () => void;
  onRetryDispatch: () => void;
  onOpenMemorySettings: (app: { appSlug: string; appName: string }) => void;
  onOpenResource: (resourceId: string, title: string) => void;
  panelOpenResourceId: string | null;
  panelResourceStates: Readonly<Record<string, WorkspaceResourcePresentationState>>;
  assistantName: string | null;
  onIntroductionDecision: (decision: "accepted" | "declined", shareMemory: boolean) => Promise<boolean>;
}) {
  const [actionsOpen, setActionsOpen] = useState(false);
  const [introductionPending, setIntroductionPending] = useState(false);
  const [shareIntroductionMemory, setShareIntroductionMemory] = useState(false);
  const [introductionFailed, setIntroductionFailed] = useState(false);
  const longPressTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const reactionGroups = useMemo(() => {
    const groups = new Map<string, { count: number; own: boolean }>();
    for (const reaction of reactions) {
      const group = groups.get(reaction.emoji) ?? { count: 0, own: false };
      group.count += 1;
      group.own ||= reaction.user_id === userId;
      groups.set(reaction.emoji, group);
    }
    return [...groups.entries()];
  }, [reactions, userId]);

  function startLongPress(event: ReactPointerEvent) {
    if (event.pointerType === "mouse") return;
    longPressTimerRef.current = setTimeout(() => setActionsOpen(true), 450);
  }

  function cancelLongPress() {
    if (longPressTimerRef.current) clearTimeout(longPressTimerRef.current);
    longPressTimerRef.current = null;
  }

  const interactive = !message.recalled_at && !message.deliveryState;
  const dispatch = message.metadata.specialist_dispatch as {
    specialist?: unknown;
    state?: unknown;
    error_code?: unknown;
  } | undefined;
  const turnFailure = classifyAppTurnFailure(dispatch);
  const memoryApp = !own && message.sender_type === "specialist"
    ? getSpecialistConfig(message.sender_id)
    : null;
  // provider_memory is the current generic server receipt. A present malformed
  // or null receipt must remain unconfirmed; only historical Andy messages may
  // use the legacy field when the generic receipt is absent entirely.
  const hasProviderMemory = Object.hasOwn(message.metadata, "provider_memory");
  const memoryReceipt = hasProviderMemory
    ? message.metadata.provider_memory
    : message.sender_id === "andy" ? message.metadata.andy_memory : undefined;
  const memoryProjection = projectAndyMemory(memoryReceipt);
  const appMemory = memoryApp && dispatch?.state !== "pending" && dispatch?.state !== "processing"
    ? hasProviderMemory && memoryProjection === null ? "unknown" : memoryProjection
    : null;
  const dispatchSpecialist = typeof dispatch?.specialist === "string"
    ? getSpecialistConfig(dispatch.specialist)?.name ?? dispatch.specialist
    : null;
  const addressedPendingName = pendingAddressedDispatchName(message.metadata);
  const introduction = message.metadata.introduction as {
    introduction_id?: unknown;
    target?: unknown;
    reason?: unknown;
    status?: unknown;
    requested_categories?: unknown;
  } | undefined;
  const introductionTarget = typeof introduction?.target === "string" ? getSpecialistConfig(introduction.target) : null;
  const introductionCategories = Array.isArray(introduction?.requested_categories)
    ? introduction.requested_categories.filter((category): category is string => typeof category === "string")
    : [];
  const parsedResources = !own ? parseMessageResourceRefs(message.metadata.resource_refs) : [];
  const linkedResource = parsedResources.at(-1) ?? null;
  const presentationResource = [...parsedResources].reverse()
    .find((resource) => resource.presentation?.intent === "open") ?? null;
  const resourceRefsSkewed = !own
    && Array.isArray(message.metadata.resource_refs)
    && message.metadata.resource_refs.length > 0
    && parsedResources.length === 0;
  const resourceAppName = message.sender_id === "troly" && assistantName
    ? assistantName
    : getSpecialistConfig(message.sender_id)?.name ?? dispatchSpecialist ?? "Atum";
  const reportedPresentationState = presentationResource
    ? panelResourceStates[presentationResource.resource_id]
    : undefined;
  const presentationState = presentationResource
    ? reportedPresentationState === "error"
      ? "error"
      : reportedPresentationState === "generating"
        ? "generating"
        : presentationResource.status === "generating" ? "generating" : "ready"
    : null;

  async function submitIntroduction(decision: "accepted" | "declined") {
    setIntroductionPending(true);
    setIntroductionFailed(false);
    const succeeded = await onIntroductionDecision(decision, shareIntroductionMemory);
    setIntroductionPending(false);
    setIntroductionFailed(!succeeded);
  }
  return (
    <div
      ref={elementRef}
      id={message.id}
      tabIndex={-1}
      className={`message-row flex max-w-[80%] items-end gap-[9px] ${own ? "ml-auto flex-row-reverse" : "mr-auto"} ${highlighted ? "message-highlight" : ""}`}
      onPointerDown={startLongPress}
      onPointerUp={cancelLongPress}
      onPointerCancel={cancelLongPress}
      onContextMenu={(event) => {
        event.preventDefault();
        setActionsOpen(true);
      }}
    >
      {/* Incoming messages carry their speaker; own messages do not. */}
      {!own && speaker ? (
        <Avatar size={26} round accent={speaker.accent} src={speaker.avatarSrc} glyph={speaker.glyph ?? null} initials={speaker.initials} assistant={speaker.assistant ?? false} ringClass="ring-chat" className="mb-px" />
      ) : null}
      <div className={`group relative flex min-w-0 flex-col ${own ? "items-end" : "items-start"}`}>
      {interactive ? (
        <div className={`message-actions ${actionsOpen ? "message-actions-open" : ""} ${own ? "right-0" : "left-0"}`}>
          {allowReactions ? <button type="button" onClick={() => setActionsOpen((open) => !open)} aria-label={copy.react}>☺</button> : null}
          <button type="button" onClick={onReply} aria-label={copy.reply}>↩</button>
          {allowForward ? <button type="button" onClick={onForward} aria-label={copy.forward}>↗</button> : null}
          {own ? <button type="button" onClick={onRecall} aria-label={copy.recall}>↶</button> : null}
        </div>
      ) : null}

      {actionsOpen && interactive && allowReactions ? (
        <div className={`reaction-picker ${own ? "right-0" : "left-0"}`}>
          {["❤️", "👍", "😂", "😮", "😢", "🙏"].map((emoji) => (
            <button key={emoji} type="button" onClick={() => { onToggleReaction(emoji); setActionsOpen(false); }}>{emoji}</button>
          ))}
        </div>
      ) : null}

      <div className={`message-bubble ${own ? "bubble-own" : "bubble-other"} ${message.deliveryState === "failed" ? "opacity-70" : ""}`}>
        {message.forwarded_from_message_id ? <p className={`message-quote-label mb-1.5 ${own ? "text-card/60" : "text-ink-muted"}`}>{copy.forwarded}</p> : null}
        {message.reply_to_message_id ? (
          <button
            type="button"
            onClick={() => onShowOriginal(message.reply_to_message_id!)}
            aria-label={copy.showOriginalMessage}
            className="message-quote"
          >
            <span className="message-quote-label">{copy.originalMessage}</span>
            <span className="message-quote-text">
              {quote?.recalled_at ? copy.recalledMessage : quote?.content || copy.originalMessage}
            </span>
          </button>
        ) : null}
        <div className="message-content">
          {message.recalled_at ? <p className={`italic ${own ? "text-card/60" : "text-ink-muted"}`}>{copy.recalledMessage}</p> : <p className="whitespace-pre-wrap break-words">{message.content}</p>}
        </div>
        {!message.recalled_at && appMemory === "supplied" && memoryApp ? (
          <div className="mt-2 border-t border-line/50 pt-2 text-[11px] leading-relaxed text-ink-muted">
            <p>{copy.memorySuppliedAttribution(memoryApp.name)}</p>
          </div>
        ) : null}
        {!message.recalled_at && memoryApp && (appMemory === "not_authorized" || appMemory === "revoked" || appMemory === "unknown") ? (
          appMemory === "unknown"
            ? <p className="mt-2 border-t border-line/50 pt-2 text-[11px] leading-relaxed text-ink-muted">{copy.memoryUseUnconfirmed(memoryApp.name)}</p>
            : <GrantDeniedCard key={message.localId ?? message.id} turnKey={message.localId ?? message.id} messageElementId={message.id} appName={memoryApp.name} copy={copy} onGrant={() => onOpenMemorySettings({ appSlug: memoryApp.id, appName: memoryApp.name })} />
        ) : null}
        {resourceRefsSkewed && !message.recalled_at ? (
          <div
            aria-live="off"
            className="mt-2 border-l-2 pl-2.5 text-[11px] leading-relaxed text-ink-soft"
            style={{ borderLeftColor: "var(--verify)" }}
          >
            {copy.panelUnsupportedResource(resourceAppName)}
          </div>
        ) : presentationResource && !message.recalled_at ? (
          <div
            aria-live="off"
            className="mt-2 border-l-2 pl-2.5 text-[11px] leading-relaxed text-ink-soft"
            style={{
              borderLeftColor: presentationState === "error"
                ? "var(--danger)"
                : presentationState === "generating" ? "var(--progress)" : "var(--line-strong)",
            }}
          >
            <p>{presentationState === "error"
              ? copy.panelOpenFailed(resourceAppName, presentationResource.title)
              : presentationState === "generating"
                ? copy.panelPreparingByApp(resourceAppName, presentationResource.title)
                : copy.panelOpenedByApp(resourceAppName, presentationResource.title)}</p>
            <button
              type="button"
              aria-label={copy.openInWorkspace(presentationResource.title)}
              onClick={() => onOpenResource(presentationResource.resource_id, presentationResource.title)}
              className="mt-1 min-h-11 rounded-lg px-2 font-semibold text-ink underline underline-offset-2"
            >
              {panelOpenResourceId === presentationResource.resource_id
                ? copy.panelShow
                : copy.panelReopen}
            </button>
            {linkedResource && linkedResource.resource_id !== presentationResource.resource_id ? (
              <button
                type="button"
                onClick={() => onOpenResource(linkedResource.resource_id, linkedResource.title)}
                className="mt-1 block min-h-11 rounded-lg px-2 font-semibold text-ink underline underline-offset-2"
              >
                {copy.openInWorkspace(linkedResource.title)}
              </button>
            ) : null}
          </div>
        ) : linkedResource && !message.recalled_at ? (
          <button
            type="button"
            onClick={() => onOpenResource(linkedResource.resource_id, linkedResource.title)}
            className="mt-2 rounded-lg border border-line-strong bg-card px-3 py-2 text-left text-[11px] font-semibold text-ink shadow-[var(--shadow-card)] hover:bg-hover"
          >
            {copy.openInWorkspace(linkedResource.title)}
          </button>
        ) : null}
        {introduction?.status === "offered" && introductionTarget ? (
          <div className="mt-3 rounded-xl border border-card/30 bg-card/10 p-3 text-left">
            <p className="text-xs font-semibold">{copy.talkToSpecialist(introductionTarget.name)}</p>
            {typeof introduction.reason === "string" ? <p className="mt-1 text-[11px] leading-relaxed opacity-80">{introduction.reason}</p> : null}
            {introductionCategories.length > 0 ? (
              <label className="mt-2 flex cursor-pointer items-start gap-2 text-[11px] leading-relaxed">
                <input type="checkbox" checked={shareIntroductionMemory} onChange={(event) => setShareIntroductionMemory(event.target.checked)} className="mt-0.5" />
                <span>{copy.shareMemoryWith(introductionTarget.name)} · {introductionCategories.map(copy.memoryCategory).join(", ")}</span>
              </label>
            ) : null}
            <div className="mt-3 flex flex-wrap gap-2">
              <button type="button" disabled={introductionPending} onClick={() => void submitIntroduction("accepted")} className="rounded-lg bg-card px-3 py-2 text-[11px] font-semibold text-ink disabled:opacity-50">{copy.openConversation}</button>
              <button type="button" disabled={introductionPending} onClick={() => void submitIntroduction("declined")} className="rounded-lg border border-card/30 px-3 py-2 text-[11px] disabled:opacity-50">{copy.notNow}</button>
            </div>
            {introductionFailed ? <p role="status" className="mt-2 text-[11px] text-danger">{copy.introductionFailed}</p> : null}
          </div>
        ) : null}
        {message.deliveryState === "pending" ? <p className="mt-1 text-[11px] text-card/60">{copy.sendingMessage}</p> : null}
        {message.deliveryState === "failed" ? (
          <div className="mt-1 flex items-center gap-2 text-[11px] text-card/80">
            <span>{copy.sendFailed}</span>
            <button type="button" className="underline" onClick={onRetry}>{copy.retry}</button>
          </div>
        ) : null}
        {!message.deliveryState && dispatchSpecialist && (dispatch?.state === "pending" || dispatch?.state === "processing") ? (
          <p className="mt-1 flex items-center gap-1.5 text-[11px] text-card/70" role="status">
            <span aria-hidden className="progress-dot" />
            <span>{copy.specialistWorking(dispatchSpecialist)}</span>
          </p>
        ) : null}
        {!message.deliveryState && !dispatchSpecialist && addressedPendingName ? (
          <p className="mt-1 flex items-center gap-1.5 text-[11px] text-card/70" role="status">
            <span aria-hidden className="progress-dot" />
            <span>{copy.specialistWorking(addressedPendingName)}</span>
          </p>
        ) : null}
        {!message.deliveryState && dispatchSpecialist && turnFailure ? (
          <div className="mt-1 flex items-center gap-2 text-[11px] text-card/80" role="status">
            <span>{turnFailureCopy(copy, turnFailure, dispatchSpecialist ?? "")}</span>
            <button type="button" className="min-h-11 rounded-lg px-2 font-semibold underline underline-offset-2" onClick={onRetryDispatch}>{copy.retry}</button>
          </div>
        ) : null}
      </div>

      {reactionGroups.length > 0 ? (
        <div className={`reaction-chips mt-1.5 flex flex-wrap gap-1 ${own ? "justify-end" : "justify-start"}`}>
          {reactionGroups.map(([emoji, group]) => (
            <button
              key={emoji}
              type="button"
              disabled={!interactive}
              onClick={() => onToggleReaction(emoji)}
              className={`reaction-chip ${group.own ? "reaction-chip-own" : ""}`}
              aria-label={`${copy.react}: ${emoji}, ${group.count}`}
            >
              <span>{emoji}</span><span>{group.count}</span>
            </button>
          ))}
        </div>
      ) : null}
      </div>
    </div>
  );
}

function ForwardDialog({ copy, conversations, onForward, onClose }: {
  copy: ShellCopy;
  conversations: ConversationSummary[];
  onForward: (conversationId: string) => void;
  onClose: () => void;
}) {
  return (
    <div className="dialog-backdrop fixed inset-0 z-40 flex items-center justify-center bg-ink-deep/30 p-4 backdrop-blur-[2px]" onClick={onClose}>
      <section role="dialog" aria-modal="true" aria-labelledby="forward-title" className="dialog-panel w-full max-w-sm rounded-[20px] border border-line bg-card p-4 shadow-[var(--lifted-shadow)]" onClick={(event) => event.stopPropagation()}>
        <div className="flex items-center justify-between">
          <div>
            <h2 id="forward-title" className="text-sm font-semibold">{copy.forwardMessage}</h2>
            <p className="mt-0.5 text-xs text-ink-muted">{copy.chooseConversation}</p>
          </div>
          <button type="button" onClick={onClose} aria-label={copy.closeForward} className="rounded-lg p-2 text-ink-muted hover:bg-hover hover:text-ink">×</button>
        </div>
        {conversations.length === 0 ? <p className="py-8 text-center text-sm text-ink-muted">{copy.noForwardTargets}</p> : (
          <ul className="mt-3 max-h-80 overflow-y-auto">
            {conversations.map((conversation) => (
              <li key={conversation.id}>
                <button type="button" onClick={() => onForward(conversation.id)} className="flex w-full items-center gap-3 rounded-xl px-2 py-2.5 text-left hover:bg-hover">
                  <span className="flex h-9 w-9 items-center justify-center rounded-full bg-panel text-xs">{conversation.initials}</span>
                  <span className="text-sm font-medium">{conversation.name}</span>
                </button>
              </li>
            ))}
          </ul>
        )}
      </section>
    </div>
  );
}

export function SettingsDialog({ copy, locale, onLocaleChange, onClose }: {
  copy: ShellCopy;
  locale: Locale;
  onLocaleChange: (locale: Locale) => void;
  onClose: () => void;
}) {
  return (
    <div className="dialog-backdrop fixed inset-0 z-50 flex items-center justify-center bg-ink-deep/30 p-4 backdrop-blur-[2px]" onClick={onClose}>
      <section role="dialog" aria-modal="true" aria-labelledby="settings-title" className="dialog-panel flex max-h-[min(760px,92vh)] w-full max-w-2xl flex-col rounded-[20px] border border-line bg-card shadow-[var(--lifted-shadow)]" onClick={(event) => event.stopPropagation()}>
        <header className="flex items-start justify-between gap-4 border-b border-line px-5 py-4">
          <div>
            <h2 id="settings-title" className="text-base font-semibold">{copy.settingsAction}</h2>
            <p className="mt-1 max-w-xl text-xs leading-relaxed text-ink-muted">{copy.settingsDescription}</p>
          </div>
          <button type="button" onClick={onClose} aria-label={copy.close} className="icon-button h-8 w-8">×</button>
        </header>
        <div className="min-h-0 flex-1 space-y-6 overflow-y-auto p-5">
          <section aria-labelledby="settings-language">
            <h3 id="settings-language" className="text-xs font-semibold uppercase tracking-wide text-ink-muted">{copy.language}</h3>
            <div role="group" aria-label={copy.language} className="mt-3 inline-flex rounded-xl border border-line bg-panel p-1">
              {(["vi", "en"] as const).map((option) => (
                <button
                  key={option}
                  type="button"
                  aria-pressed={locale === option}
                  onClick={() => onLocaleChange(option)}
                  className={`min-h-11 rounded-lg px-4 text-sm font-medium transition-colors ${locale === option ? "bg-card text-ink shadow-[var(--shadow-card)]" : "text-ink-muted hover:text-ink"}`}
                >
                  {option === "vi" ? copy.vietnamese : copy.english}
                </button>
              ))}
            </div>
          </section>
          <section aria-labelledby="settings-apps">
            <h3 id="settings-apps" className="text-xs font-semibold uppercase tracking-wide text-ink-muted">{copy.connectedApps}</h3>
            <p className="mt-2 max-w-xl text-sm leading-6 text-ink-muted">{copy.connectedAppsDescription}</p>
            <a href="/link/apps" className="mt-3 inline-flex min-h-11 items-center rounded-xl border border-line-strong px-4 text-sm font-semibold text-ink hover:bg-hover">
              {copy.manageConnectedApps}
            </a>
          </section>
        </div>
      </section>
    </div>
  );
}

export function FirstRunEmptyGuard({ active, status, children }: { active: boolean; status: string; children: ReactNode }) {
  return <><DeferredStatus message={active ? status : ""} />{active ? <MessageSkeleton /> : children}</>;
}

function MessageSkeleton() {
  return (
    <div aria-hidden className="my-auto flex flex-col gap-3 py-10">
      <div className="shimmer h-12 w-2/5 rounded-xl" />
      <div className="shimmer ml-auto h-16 w-3/5 rounded-xl" />
      <div className="shimmer h-10 w-1/3 rounded-xl" />
      <div className="shimmer ml-auto h-12 w-1/2 rounded-xl" />
    </div>
  );
}

function ConversationSkeleton() {
  return (
    <div aria-hidden className="space-y-1 p-2">
      {[0, 1, 2].map((item) => <div key={item} className="shimmer h-[68px] rounded-xl" />)}
    </div>
  );
}

function ContactsDialog({ copy, contacts, onRefresh, onClose, onSelect }: {
  copy: ShellCopy;
  contacts: Contact[];
  onRefresh: () => Promise<void>;
  onClose: () => void;
  onSelect: (contact: Contact) => void;
}) {
  const [query, setQuery] = useState("");
  const [result, setResult] = useState<{ user_id: string; display_name: string; handle: string } | null>(null);
  const [status, setStatus] = useState("");
  const [pending, setPending] = useState(false);

  async function search(event: FormEvent) {
    event.preventDefault(); setPending(true); setStatus(""); setResult(null);
    const response = await fetch("/api/search/user", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ query }) });
    const body = await response.json(); setPending(false);
    if (response.status === 429) { setStatus(copy.searchLimited); return; }
    if (!response.ok || !body.user) { setStatus(copy.noExactMatch); return; }
    setResult(body.user);
  }

  async function saveResult() {
    if (!result) return;
    setPending(true);
    const response = await fetch("/api/contacts", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ contact_user_id: result.user_id }) });
    if (response.ok) { await onRefresh(); setResult(null); setQuery(""); }
    setPending(false);
  }

  return (
    <div className="dialog-backdrop fixed inset-0 z-40 flex items-center justify-center bg-ink-deep/30 p-4 backdrop-blur-[2px]" onClick={onClose}>
      <section role="dialog" aria-modal="true" aria-labelledby="contacts-title" className="dialog-panel w-full max-w-sm rounded-[20px] border border-line bg-card p-4 shadow-[var(--lifted-shadow)]" onClick={(event) => event.stopPropagation()}>
        <div className="flex items-center justify-between"><h2 id="contacts-title" className="text-base font-semibold">{copy.savedContacts}</h2><button type="button" onClick={onClose} aria-label={copy.close} className="h-10 w-10 rounded-lg text-ink-muted hover:bg-hover hover:text-ink">×</button></div>
        <form onSubmit={search} className="mt-3 flex gap-2"><input value={query} onChange={(event) => setQuery(event.target.value)} required placeholder={copy.searchPlaceholder} className="h-12 min-w-0 flex-1 rounded-xl border border-line-strong bg-card px-3 text-sm hover:border-ink-muted focus:border-ink focus:ring-2 focus:ring-[var(--focus)]" /><button disabled={pending} className="h-12 rounded-xl bg-ink px-4 text-sm text-card shadow-[var(--bubble-shadow)] hover:bg-ink-deep disabled:bg-panel disabled:text-ink-muted disabled:shadow-none">{copy.search}</button></form>
        {status ? <p role="status" className="mt-3 text-sm text-ink-muted">{status}</p> : null}
        {result ? <div className="mt-3 flex items-center gap-3 rounded-xl border border-line bg-panel p-3"><span className="flex h-10 w-10 items-center justify-center rounded-full bg-card text-xs">{initialsForName(result.display_name)}</span><span className="min-w-0 flex-1"><strong className="block truncate text-sm">{result.display_name}</strong><span className="text-xs text-ink-muted">@{result.handle}</span></span><button disabled={pending} type="button" onClick={() => void saveResult()} className="text-xs font-semibold text-ink">{copy.saveContact}</button></div> : null}
        <ul className="mt-4 max-h-72 overflow-y-auto border-t border-line pt-2">
          {contacts.length === 0 ? <li className="py-8 text-center text-sm text-ink-muted">{copy.noContacts}</li> : contacts.map((contact) => <li key={contact.contact_user_id}><button type="button" onClick={() => { onSelect(contact); onClose(); }} className="flex min-h-14 w-full items-center gap-3 rounded-xl px-2 text-left hover:bg-hover"><span className="flex h-10 w-10 items-center justify-center rounded-full bg-panel text-xs">{initialsForName(contact.alias || contact.display_name)}</span><span><strong className="block text-sm">{contact.alias || contact.display_name}</strong><span className="text-xs text-ink-muted">@{contact.handle}</span></span></button></li>)}
        </ul>
      </section>
    </div>
  );
}

function ContactSheet({ copy, contact, onClose, onRename }: {
  copy: ShellCopy;
  contact: Contact;
  onClose: () => void;
  onRename: (alias: string) => Promise<boolean>;
}) {
  const [alias, setAlias] = useState(contact.alias ?? "");
  const [pending, setPending] = useState(false);

  async function startConversation() {
    setPending(true);
    const response = await fetch("/api/conversations", { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ contact_user_id: contact.contact_user_id }) });
    const body = await response.json();
    if (response.ok) window.location.assign(`/?conversation=${encodeURIComponent(body.conversation_id)}`);
    else setPending(false);
  }

  return (
    <div className="dialog-backdrop fixed inset-0 z-50 flex items-end justify-center bg-ink-deep/30 p-0 backdrop-blur-[2px] sm:items-center sm:p-4" onClick={onClose}>
      <section role="dialog" aria-modal="true" aria-labelledby="contact-title" className="dialog-panel w-full max-w-sm rounded-t-[20px] border border-line bg-card p-6 shadow-[var(--lifted-shadow)] sm:rounded-[20px]" onClick={(event) => event.stopPropagation()}>
        <button type="button" onClick={onClose} aria-label={copy.close} className="float-right h-10 w-10 rounded-lg text-ink-muted hover:bg-hover hover:text-ink">×</button>
        <div className="flex h-16 w-16 items-center justify-center rounded-full bg-panel text-lg font-semibold">{initialsForName(contact.alias || contact.display_name)}</div>
        <h2 id="contact-title" className="mt-4 text-xl font-semibold">{contact.alias || contact.display_name}</h2><p className="mt-1 text-sm text-ink-muted">@{contact.handle}</p>
        <form onSubmit={(event) => { event.preventDefault(); setPending(true); void onRename(alias).finally(() => setPending(false)); }} className="mt-6"><label className="text-sm font-medium">{copy.alias}<input value={alias} onChange={(event) => setAlias(event.target.value)} maxLength={80} placeholder={copy.aliasPlaceholder} className="mt-2 h-12 w-full rounded-xl border border-line-strong bg-card px-3 font-normal hover:border-ink-muted focus:border-ink focus:ring-2 focus:ring-[var(--focus)]" /></label><button disabled={pending} className="mt-2 h-11 w-full rounded-xl border border-line-strong text-sm font-medium hover:bg-hover">{copy.save}</button></form>
        <button disabled={pending} type="button" onClick={() => void startConversation()} className="mt-4 h-13 w-full rounded-xl bg-ink text-sm font-semibold text-card shadow-[var(--bubble-shadow)] hover:bg-ink-deep disabled:bg-panel disabled:text-ink-muted disabled:shadow-none">{copy.message}</button>
      </section>
    </div>
  );
}
