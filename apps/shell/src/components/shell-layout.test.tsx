import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";

import { messages } from "@/i18n/messages";
import type { ChatMessage } from "@/hooks/use-messaging";
import {
  MessageBubble,
  FirstRunEmptyGuard,
  FIRST_RUN_SEED_WAIT_MS,
  SettingsDialog,
  requestWorkspaceHeadingFocus,
  shouldGuardFirstRunEmptyState,
  shouldSubmitComposerKey,
  isHumanOwnedMessage,
  messageSpeaker,
  pendingAddressedDispatchName,
} from "./shell-layout";
import { classifyAppTurnFailure, projectAndyMemory } from "@/lib/specialists/andy-canary-render";

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
});

function renderSettings(locale: "vi" | "en" = "en") {
  return render(
    <SettingsDialog
      copy={messages[locale].shell}
      locale={locale}
      onLocaleChange={vi.fn()}
      onClose={vi.fn()}
    />,
  );
}

describe("composer keyboard behavior", () => {
  it("sends with Enter while preserving Shift+Enter and IME composition", () => {
    expect(shouldSubmitComposerKey({ key: "Enter", shiftKey: false, isComposing: false })).toBe(true);
    expect(shouldSubmitComposerKey({ key: "Enter", shiftKey: true, isComposing: false })).toBe(false);
    expect(shouldSubmitComposerKey({ key: "Enter", shiftKey: false, isComposing: true })).toBe(false);
    expect(shouldSubmitComposerKey({ key: "Enter", shiftKey: false, isComposing: false, keyCode: 229 })).toBe(false);
    expect(shouldSubmitComposerKey({ key: "a", shiftKey: false, isComposing: false })).toBe(false);
  });
});

describe("workspace heading focus", () => {
  it("focuses an already-open Mac devices panel on the next frame instead of stranding a pending request", () => {
    const pending = { current: true };
    const setFocus = vi.fn();
    const requestFrame = vi.fn((callback: FrameRequestCallback) => {
      callback(0);
      return 1;
    });

    requestWorkspaceHeadingFocus({
      workspaceVisible: true,
      phase: "open",
      pending,
      setFocus,
      requestFrame,
    });

    expect(pending.current).toBe(false);
    expect(requestFrame).toHaveBeenCalledOnce();
    expect(setFocus.mock.calls).toEqual([[false], [true]]);
  });

  it("queues heading focus while desktop geometry is still entering", () => {
    const pending = { current: false };
    const setFocus = vi.fn();
    const requestFrame = vi.fn();

    requestWorkspaceHeadingFocus({
      workspaceVisible: true,
      phase: "entering",
      pending,
      setFocus,
      requestFrame,
    });

    expect(pending.current).toBe(true);
    expect(requestFrame).not.toHaveBeenCalled();
    expect(setFocus).toHaveBeenCalledWith(false);
  });
});

describe("SettingsDialog", () => {
  it("keeps shared memory out of settings and links to connected-app management", () => {
    const fetchMock = vi.fn();
    vi.stubGlobal("fetch", fetchMock);
    renderSettings();

    expect(screen.getByRole("group", { name: "Language" })).toBeTruthy();
    expect(screen.getByRole("link", { name: "Manage apps" })).toHaveProperty("href", "http://localhost:3000/link/apps");
    expect(screen.queryByText("Shared memory")).toBeNull();
    expect(screen.queryByRole("heading", { name: "Specialist access" })).toBeNull();
    expect(fetchMock).not.toHaveBeenCalled();
  });
});

const baseMessage: ChatMessage = {
  id: "message-1",
  conversation_id: "conversation-1",
  sender_type: "specialist",
  sender_id: "andy",
  content: "A normal Andy reply.",
  kind: "text",
  payload: null,
  metadata: {},
  created_at: "2026-08-10T00:00:00.000Z",
  recalled_at: null,
  reply_to_message_id: null,
  forwarded_from_message_id: null,
};

function renderBubble(message: ChatMessage, own = false, overrides: Partial<Parameters<typeof MessageBubble>[0]> = {}) {
  const props: Parameters<typeof MessageBubble>[0] = {
    message,
    quote: null,
    speaker: null,
    own,
    userId: own ? message.sender_id : "owner-1",
    reactions: [],
    copy: messages.en.shell,
    highlighted: false,
    elementRef: vi.fn(),
    onReply: vi.fn(),
    onRecall: vi.fn(),
    onForward: vi.fn(),
    allowReactions: false,
    allowForward: false,
    onToggleReaction: vi.fn(),
    onShowOriginal: vi.fn(),
    onRetry: vi.fn(),
    onRetryDispatch: vi.fn(),
    onOpenMemorySettings: vi.fn(),
    onOpenResource: vi.fn(),
    panelOpenResourceId: null,
    panelResourceStates: {},
    assistantName: null,
    onIntroductionDecision: vi.fn().mockResolvedValue(true),
    ...overrides,
  };
  return { ...render(<MessageBubble {...props} />), props };
}

const typedResource = {
  kind: "artifact",
  resource_id: "artifact-1",
  type: "report",
  title: "Quarterly report",
  status: "ready",
  presentation: { intent: "open" },
};

describe("action-workspace antecedent", () => {
  it("rewrites the antecedent when the exact resource fails to open", () => {
    renderBubble(
      { ...baseMessage, metadata: { resource_refs: [typedResource] } },
      false,
      { panelOpenResourceId: "artifact-1", panelResourceStates: { "artifact-1": "error" } },
    );

    expect(screen.getByText("Andy tried to open Quarterly report, but it did not open.")).toBeTruthy();
    expect(screen.queryByText("Andy opened Quarterly report in the action workspace.")).toBeNull();
    expect(screen.getByText("Show")).toBeTruthy();
    expect(screen.getByText("Show").closest("div")?.getAttribute("aria-live")).toBe("off");
  });

  it("retains a failed antecedent after a different resource supersedes the open panel", () => {
    renderBubble(
      { ...baseMessage, metadata: { resource_refs: [typedResource] } },
      false,
      {
        panelOpenResourceId: "artifact-2",
        panelResourceStates: { "artifact-1": "error", "artifact-2": "ready" },
      },
    );

    expect(screen.getByText("Andy tried to open Quarterly report, but it did not open.")).toBeTruthy();
    expect(screen.queryByText("Andy opened Quarterly report in the action workspace.")).toBeNull();
    expect(screen.getByText("Open again")).toBeTruthy();
  });

  it("renders preparing truth for a generating resource", () => {
    renderBubble({
      ...baseMessage,
      metadata: { resource_refs: [{ ...typedResource, status: "generating" }] },
    });

    expect(screen.getByText("Andy is preparing Quarterly report.")).toBeTruthy();
    expect(screen.getByText("Open again")).toBeTruthy();
  });

  it("renders version skew without opening an empty panel", () => {
    renderBubble({
      ...baseMessage,
      metadata: { resource_refs: [{ ...typedResource, unknown_field: true }] },
    });

    expect(screen.getByText("Andy sent content this version of Atum cannot open. Update the app.")).toBeTruthy();
    expect(screen.queryByRole("button", { name: /Quarterly report/ })).toBeNull();
  });

  it("keeps the legacy attachment button and makes no opened claim without presentation intent", () => {
    renderBubble({
      ...baseMessage,
      metadata: { resource_refs: [{ ...typedResource, presentation: undefined }] },
    });

    expect(screen.getByRole("button", { name: "Open Quarterly report in workspace" })).toBeTruthy();
    expect(screen.queryByText(/Andy opened Quarterly report/)).toBeNull();
  });

  it("keeps a later legacy attachment reachable beside an intent antecedent", () => {
    renderBubble({
      ...baseMessage,
      metadata: {
        resource_refs: [
          typedResource,
          { ...typedResource, resource_id: "artifact-2", title: "Appendix", presentation: undefined },
        ],
      },
    });

    expect(screen.getByText("Andy opened Quarterly report in the action workspace.")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Open Appendix in workspace" })).toBeTruthy();
  });

  it("uses the user's assistant name in a Trợ lý resource antecedent", () => {
    renderBubble(
      {
        ...baseMessage,
        sender_id: "troly",
        metadata: { resource_refs: [typedResource] },
      },
      false,
      { assistantName: "Linh" },
    );

    expect(screen.getByText("Linh opened Quarterly report in the action workspace.")).toBeTruthy();
  });

  it("reopens the same persisted id and uses the existing accessible label", () => {
    const onOpenResource = vi.fn();
    renderBubble(
      { ...baseMessage, metadata: { resource_refs: [typedResource] } },
      false,
      { onOpenResource },
    );

    fireEvent.click(screen.getByRole("button", { name: "Open Quarterly report in workspace" }));
    expect(onOpenResource).toHaveBeenCalledWith("artifact-1", "Quarterly report");
  });
});

describe("Andy host-state projection", () => {
  it("gates terminal copy on failed state even when a retry carries an error code", () => {
    expect(classifyAppTurnFailure({ state: "pending", error_code: "provider_timeout" })).toBeNull();
    expect(classifyAppTurnFailure({ state: "failed", error_code: "provider_timeout" })).toBe("timeout");
    expect(classifyAppTurnFailure({ state: "failed", error_code: "changed_during_turn" })).toBe("memory_changed");
    expect(classifyAppTurnFailure({ state: "failed", error_code: "empty_terminal_text" })).toBe("invalid_response");
    expect(classifyAppTurnFailure({ state: "failed", error_code: "lease_expired" })).toBe("generic");
  });

  it.each([
    ["app_version_unavailable", "incompatible"],
    ["app_context_invalid", "incompatible"],
    ["app_installation_revoked", "authority"],
    ["app_identity_changed", "authority"],
    ["app_not_linked", "authority"],
  ])("classifies %s for any app receipt", (error_code, expected) => {
    expect(classifyAppTurnFailure({ specialist: "atlas", state: "failed", error_code })).toBe(expected);
  });

  it("accepts only internally consistent versioned memory truth", () => {
    expect(projectAndyMemory({ v: 1, outcome: "supplied", used: true })).toBe("supplied");
    expect(projectAndyMemory({ v: 1, outcome: "not_authorized", used: false })).toBe("not_authorized");
    expect(projectAndyMemory({ v: 1, outcome: "revoked", used: false })).toBe("revoked");
    expect(projectAndyMemory({ v: 1, outcome: "supplied", used: false })).toBe("unknown");
    expect(projectAndyMemory({ v: 2, outcome: "supplied", used: true })).toBe("unknown");
    expect(projectAndyMemory("future-wire-shape")).toBe("unknown");
    expect(projectAndyMemory(undefined)).toBeNull();
    expect(projectAndyMemory({ v: 1, outcome: "granted_empty", used: false })).toBe("granted_empty");
  });

  it("renders granted-empty as an ordinary successful reply", () => {
    renderBubble({ ...baseMessage, metadata: { andy_memory: { v: 1, outcome: "granted_empty", used: false } } });
    expect(screen.queryByText(/shared memory/i)).toBeNull();
    expect(screen.queryByRole("button", { name: "Review access" })).toBeNull();
  });

  it("does not render the grant card before an Andy turn settles", () => {
    renderBubble({
      ...baseMessage,
      metadata: {
        specialist_dispatch: { specialist: "andy", state: "processing" },
        andy_memory: { v: 1, outcome: "not_authorized", used: false },
      },
    });
    expect(screen.queryByRole("button", { name: "Grant Andy access" })).toBeNull();
  });

  it("shows compact attribution only for host-confirmed supplied memory", () => {
    renderBubble({ ...baseMessage, metadata: { andy_memory: { v: 1, outcome: "supplied", used: true } } });
    expect(screen.getByText("Andy used shared memory you allowed for this response.")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Review access" })).toBeNull();
  });

  it("renders a generic approved sender's supplied receipt with its own name", () => {
    renderBubble({
      ...baseMessage,
      sender_id: "moon",
      content: "A normal Moon reply.",
      metadata: { provider_memory: { v: 1, outcome: "supplied", used: true } },
    });

    expect(screen.getByText("Moon used shared memory you allowed for this response.")).toBeTruthy();
    expect(screen.queryByText("Andy used shared memory you allowed for this response.")).toBeNull();
  });

  it("routes a generic approved sender's refusal to that sender's memory scope", () => {
    const onOpenMemorySettings = vi.fn();
    renderBubble(
      { ...baseMessage, sender_id: "moon", metadata: { provider_memory: { v: 1, outcome: "not_authorized", used: false } } },
      false,
      { onOpenMemorySettings },
    );

    expect(screen.getByText("Moon cannot read one category of your shared memory, so this answer is incomplete.")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Grant Moon access" }));
    expect(onOpenMemorySettings).toHaveBeenCalledWith({ appSlug: "moon", appName: "Moon" });
  });

  it("routes a host-confirmed refusal to the unnamed grant card", () => {
    const onOpenMemorySettings = vi.fn();
    renderBubble(
      { ...baseMessage, metadata: { andy_memory: { v: 1, outcome: "not_authorized", used: false } } },
      false,
      { onOpenMemorySettings },
    );
    expect(screen.getByText("Andy cannot read one category of your shared memory, so this answer is incomplete.")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Grant Andy access" }));
    expect(onOpenMemorySettings).toHaveBeenCalledWith({ appSlug: "andy", appName: "Andy" });
  });

  it("uses the same unnamed card for host-confirmed revocation", () => {
    const onOpenMemorySettings = vi.fn();
    renderBubble(
      { ...baseMessage, metadata: { andy_memory: { v: 1, outcome: "revoked", used: false } } },
      false,
      { onOpenMemorySettings },
    );
    expect(screen.getByText("Andy cannot read one category of your shared memory, so this answer is incomplete.")).toBeTruthy();
    fireEvent.click(screen.getByRole("button", { name: "Grant Andy access" }));
    expect(onOpenMemorySettings).toHaveBeenCalledWith({ appSlug: "andy", appName: "Andy" });
  });

  it("uses an honest no-action line for unrecognised memory metadata", () => {
    renderBubble({ ...baseMessage, metadata: { andy_memory: { v: 2, outcome: "future_refusal", used: false } } });
    expect(screen.getByText("Atum could not confirm whether Andy used your shared memory for this answer.")).toBeTruthy();
    expect(screen.queryByRole("button", { name: "Grant Andy access" })).toBeNull();
    expect(screen.queryByText(/future_refusal/)).toBeNull();
  });

  it.each([null, { v: 2, outcome: "supplied", used: true }])("does not fall back to Andy's legacy receipt when generic receipt metadata is %j", (providerMemory) => {
    renderBubble({
      ...baseMessage,
      metadata: {
        provider_memory: providerMemory,
        andy_memory: { v: 1, outcome: "supplied", used: true },
      },
    });

    expect(screen.getByText("Atum could not confirm whether Andy used your shared memory for this answer.")).toBeTruthy();
    expect(screen.queryByText("Andy used shared memory you allowed for this response.")).toBeNull();
  });

  it("keeps the historical Andy receipt exclusive to Andy", () => {
    renderBubble({
      ...baseMessage,
      sender_id: "moon",
      metadata: { andy_memory: { v: 1, outcome: "supplied", used: true } },
    });

    expect(screen.queryByText(/used shared memory/i)).toBeNull();
  });

  it("ignores an Andy projection outside a specialist-authored reply", () => {
    renderBubble({
      ...baseMessage,
      sender_type: "user",
      metadata: { andy_memory: { v: 1, outcome: "supplied", used: true } },
    });
    expect(screen.queryByText("Andy used shared memory you allowed for this response.")).toBeNull();
  });

  it("ignores a human spoof of generic provider memory", () => {
    renderBubble({
      ...baseMessage,
      sender_type: "human",
      sender_id: "moon",
      metadata: { provider_memory: { v: 1, outcome: "supplied", used: true } },
    });
    expect(screen.queryByText(/used shared memory/i)).toBeNull();
  });

  it("hides memory attribution when an Andy reply is recalled", () => {
    renderBubble({
      ...baseMessage,
      recalled_at: "2026-08-10T01:00:00.000Z",
      metadata: { andy_memory: { v: 1, outcome: "supplied", used: true } },
    });
    expect(screen.getByText("This message was recalled")).toBeTruthy();
    expect(screen.queryByText("Andy used shared memory you allowed for this response.")).toBeNull();
  });

  it("renders a distinct terminal failure with a 44px retry target", () => {
    const onRetryDispatch = vi.fn();
    renderBubble(
      {
        ...baseMessage,
        sender_type: "user",
        sender_id: "owner-1",
        content: "Question",
        metadata: { specialist_dispatch: { specialist: "andy", state: "failed", error_code: "changed_during_turn" } },
      },
      true,
      { onRetryDispatch },
    );
    expect(screen.getByText("Shared memory changed while Andy was responding, so Atum stopped that response. You can try again.")).toBeTruthy();
    const retry = screen.getByRole("button", { name: "Retry" });
    expect(retry.className).toContain("min-h-11");
    fireEvent.click(retry);
    expect(onRetryDispatch).toHaveBeenCalledOnce();
  });

  it("uses the actual app name for typed failures", () => {
    renderBubble({
      ...baseMessage,
      sender_type: "user",
      sender_id: "owner-1",
      content: "Question for Moon",
      metadata: { specialist_dispatch: { specialist: "moon", state: "failed", error_code: "provider_timeout" } },
    }, true);

    expect(screen.getByText("Moon is taking longer than expected. You can try again.")).toBeTruthy();
    expect(screen.queryByText("Andy is taking longer than expected. You can try again.")).toBeNull();
  });

  it("uses generic copy for a terminal Andy failure without a typed code", () => {
    renderBubble({
      ...baseMessage,
      sender_type: "user",
      sender_id: "owner-1",
      content: "Question for Andy",
      metadata: { specialist_dispatch: { specialist: "andy", state: "failed" } },
    }, true);

    expect(screen.getByText("I dropped that one. Try again?")).toBeTruthy();
  });
});

describe("addressed assistant history ownership", () => {
  const assistantReply: ChatMessage = {
    ...baseMessage,
    sender_type: "assistant",
    sender_id: "90000000-0000-4000-8000-000000000001",
    metadata: {
      assistant_identity: {
        id: "90000000-0000-4000-8000-000000000001",
        owner_user_id: "owner-1",
        display_name: "Lan AI",
        avatar: "🌿",
        revision: 2,
      },
      target_dispatches: [{ target_type: "assistant", target_id: "90000000-0000-4000-8000-000000000001", state: "completed" }],
    },
  };

  it("uses the persisted assistant snapshot without granting its owner message controls", () => {
    expect(isHumanOwnedMessage(assistantReply, "owner-1")).toBe(false);
    expect(messageSpeaker(assistantReply, null)).toEqual({
      initials: "LA", accent: null, avatarSrc: null, glyph: "🌿",
    });
    const { container } = renderBubble(assistantReply, false, { speaker: messageSpeaker(assistantReply, null) });
    expect(container.querySelector('img[src="🌿"]')).toBeNull();
    expect(container.textContent).toContain("🌿");
  });

  it("does not trust an identity snapshot whose hosted id differs from the sender", () => {
    expect(messageSpeaker({
      ...assistantReply,
      metadata: { assistant_identity: {
        id: "wrong", owner_user_id: "owner-1", display_name: "Lan AI", avatar: "🌿", revision: 2,
      } },
    }, null)).toBeNull();
  });

  it("keeps each pending target readable while using the scalar fallback for rendering", () => {
    expect(pendingAddressedDispatchName(assistantReply.metadata)).toBeNull();
    expect(pendingAddressedDispatchName({ target_dispatches: [
      { target_type: "assistant", display_name: "Lan AI", state: "completed" },
      { target_type: "assistant", display_name: "Mai", state: "processing" },
      { target_type: "assistant", display_name: "Lan AI", state: "pending" },
    ] })).toBe("Mai, Lan AI");
  });
});

describe("first-run empty-state guard", () => {
  const candidate = { selectedSpecialistId: "troly", assistantProfileResolved: true, assistantNamingState: "unprompted", messageCount: 0, waitExpired: false };

  it("activates only for the bounded, unprompted Trợ lý seed window", () => {
    expect(FIRST_RUN_SEED_WAIT_MS).toBe(5_000);
    expect(shouldGuardFirstRunEmptyState(candidate)).toBe(true);
    expect(shouldGuardFirstRunEmptyState({ ...candidate, assistantProfileResolved: false })).toBe(false);
    expect(shouldGuardFirstRunEmptyState({ ...candidate, assistantNamingState: "done" })).toBe(false);
    expect(shouldGuardFirstRunEmptyState({ ...candidate, selectedSpecialistId: "andy" })).toBe(false);
    expect(shouldGuardFirstRunEmptyState({ ...candidate, messageCount: 1 })).toBe(false);
    expect(shouldGuardFirstRunEmptyState({ ...candidate, waitExpired: true })).toBe(false);
  });

  it("hides generic empty copy, preserves the constrained layout, and announces seed preparation", async () => {
    const view = render(<div data-testid="conversation-column" className="max-w-[700px]"><FirstRunEmptyGuard active status="Preparing your conversation…"><p>Start a conversation with Trợ lý</p></FirstRunEmptyGuard></div>);
    expect(screen.queryByText("Start a conversation with Trợ lý")).toBeNull();
    await waitFor(() => expect(screen.getByRole("status").textContent).toBe("Preparing your conversation…"));
    expect(screen.getByTestId("conversation-column").className).toContain("max-w-[700px]");
    expect(view.container.querySelectorAll(".shimmer")).toHaveLength(4);
  });

  it("restores the ordinary empty state outside first run", () => {
    render(<FirstRunEmptyGuard active={false} status="Preparing your conversation…"><p>Start a conversation with Andy</p></FirstRunEmptyGuard>);
    expect(screen.getByText("Start a conversation with Andy")).toBeTruthy();
    expect(screen.getByRole("status").textContent).toBe("");
  });
});
