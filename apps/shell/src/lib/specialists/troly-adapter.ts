import "server-only";

import {
  isReservedAssistantName,
  isValidAssistantName,
  namedReply,
  reservedNameReply,
  resolveNamingTurn,
  runTrolyTurn,
  unusableNameReply,
  type AssistantNamingState,
  type TrolyRunInput,
} from "@atum/troly-lite";
import { isAssistantNameErrorCode, type SpecialistEvent, type TurnRequest } from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";

import type { TurnContextPolicy } from "./turn-context-policy";

type MessageRow = { id: string; sender_type: string; sender_id: string; content: string; created_at: string };

const protectedMemoryCategories = new Set(["health", "concern", "spiritual"]);

export function sensitivityForMemoryCategory(category: string): "normal" | "sensitive" {
  return protectedMemoryCategories.has(category) ? "sensitive" : "normal";
}

function sourceKindFor(message: string) {
  return /\b(ghi|nhớ|lưu|note|remember|save)\b/iu.test(message) ? "user_stated" : "inferred";
}

/**
 * The default assistant's name as the platform stores it, or why it cannot be stored: the
 * same rule set as every other assistant name (migration 0192, the desktop's rules), never a
 * local list. `handles.assistant_name` is the default assistant's name (0085 mirrors it).
 */
async function checkDefaultAssistantName(
  atum: ReturnType<SupabaseClient["schema"]>,
  name: string,
): Promise<{ ok: true; name: string } | { ok: false; refused?: "reserved" | "invalid" }> {
  const { data, error } = await atum.rpc("assistant_name_check", { p_name: name, p_is_default: true });
  if (error) {
    if (!isAssistantNameErrorCode(error.message)) return { ok: false };
    return { ok: false, refused: error.message === "assistant_name_reserved" ? "reserved" : "invalid" };
  }
  const stored = (data as { name?: unknown } | null)?.name;
  return typeof stored === "string" ? { ok: true, name: stored } : { ok: false };
}

const nameSaveFailed: SpecialistEvent = {
  event: "error",
  data: { code: "name_save_failed", message: "Mình chưa giữ được tên này. Bạn thử lại giúp mình nhé.", retryable: true },
};

async function* scriptedReply(text: string): AsyncGenerator<SpecialistEvent> {
  yield { event: "typing", data: {} };
  yield { event: "delta", data: { text } };
  yield { event: "message.complete", data: { message_id: crypto.randomUUID(), text } };
}

function moonIntroductionFor(message: string, locale: string): {
  reason: string;
  contextSummary: string;
  reply: string;
} | null {
  if (!/\b(lá số|tử vi|bát tự|chiêm tinh|cung hoàng đạo|ngày giờ sinh|birth chart|astrology|zodiac)\b/iu.test(message)) return null;
  const english = locale.toLowerCase().startsWith("en");
  return english
    ? {
      reason: "Moon can go deeper on charts, timing, and astrology.",
      contextSummary: "The user asked for specialist guidance involving an astrology or birth-chart question.",
      reply: "Moon is much better placed for this. I can open a conversation so you can continue with the right context.",
    }
    : {
      reason: "Moon có thể đi sâu hơn về lá số, thời điểm và chiêm tinh.",
      contextSummary: "Người dùng muốn được hỗ trợ chuyên sâu cho một câu hỏi liên quan đến chiêm tinh hoặc lá số.",
      reply: "Phần này Moon hợp hơn mình nhiều. Mình có thể mở cuộc trò chuyện để bạn tiếp tục với đúng ngữ cảnh nhé.",
    };
}

/** Passes the runner's events through, appending the nameless note to the final reply. */
async function* withNamelessNote(events: AsyncGenerator<SpecialistEvent>, note: string): AsyncGenerator<SpecialistEvent> {
  for await (const event of events) {
    if (event.event === "message.complete") {
      yield { event: "delta", data: { text: `\n\n${note}` } };
      yield { event: "message.complete", data: { message_id: event.data.message_id, text: `${event.data.text}\n\n${note}` } };
      return;
    }
    yield event;
  }
}

export async function* runInternalTroly(input: {
  request: TurnRequest;
  messageId: string;
  /** created_at of the triggering message; history is anchored at (created_at, id) so delayed turns cannot see later rows. */
  triggerCreatedAt?: string;
  service: SupabaseClient;
  /** Server-classified; omission must never enable history or private memory. */
  contextPolicy?: TurnContextPolicy;
  actionOwner?: boolean;
  actionsEnabled?: boolean;
  invokedBy?: { displayName: string; isOwner: boolean };
}): AsyncGenerator<SpecialistEvent> {
  const atum = input.service.schema("atum");
  if (input.contextPolicy !== "owner_only") {
    // This branch never constructs a history query, reads a private handle or
    // memory entry, or consumes the legacy shared-memory/handoff envelope.
    yield* runTrolyTurn({
      messageId: input.messageId,
      message: input.request.message.text,
      locale: input.request.user.locale,
      assistantName: "Trợ lý",
      userDisplayName: input.request.user.display_name,
      history: [],
      memory: [],
      group: true,
      actionsEnabled: false,
    }, {
      ...(process.env.GEMINI_API_KEY ? { apiKey: process.env.GEMINI_API_KEY } : {}),
      ...(process.env.TROLY_GEMINI_MODEL ? { model: process.env.TROLY_GEMINI_MODEL } : {}),
      saveNote: async () => { throw new Error("addressed_only"); },
    });
    return;
  }
  let historyQuery = atum.from("messages")
    .select("id, sender_type, sender_id, content, created_at")
    .eq("conversation_id", input.request.conversation_id)
    .order("created_at", { ascending: false }).order("id", { ascending: false })
    .limit(30);
  if (input.triggerCreatedAt) historyQuery = historyQuery.lte("created_at", input.triggerCreatedAt);
  const [{ data: handle, error: handleError }, { data: rows, error: historyError }, privateMemoryResult] = await Promise.all([
    atum.from("handles").select("display_name, assistant_name, assistant_naming_state").eq("user_id", input.request.user.id).single(),
    historyQuery,
    // Own Trợ lý notes are private memory. Cross-app entries arrive only in
    // the platform-composed, consent-filtered Turn envelope.
    atum.from("memory_entries").select("category, content, source_specialist, source_kind").eq("user_id", input.request.user.id)
      .eq("source_app_id", "00000000-0000-4000-8000-000000000001")
      .order("created_at", { ascending: false }).limit(100),
  ]);
  const { data: privateMemory, error: memoryError } = privateMemoryResult;
  if (handleError || historyError || memoryError || !handle) {
    yield { event: "error", data: { code: "context_load_failed", message: "Mình chưa đọc được ngữ cảnh lúc này.", retryable: true } };
    return;
  }

  const historyRows = ((rows ?? []) as MessageRow[])
    .filter((message) => message.id !== input.messageId)
    .filter((message) => !input.triggerCreatedAt
      || message.created_at < input.triggerCreatedAt
      || (message.created_at === input.triggerCreatedAt && message.id <= input.messageId))
    .slice(0, 21)
    .reverse();

  const namingState: AssistantNamingState = (handle.assistant_naming_state as AssistantNamingState | null)
    ?? (handle.assistant_name ? "done" : "unprompted");
  let deflectedNote: string | null = null;

  {
    const naming = resolveNamingTurn({ namingState, message: input.request.message.text, locale: input.request.user.locale });
    if (naming.kind === "greeting") {
      // Atomic claim of the greeting: only the turn that flips the state greets.
      const { data: claimed, error } = await atum.from("handles")
        .update({ assistant_naming_state: "prompted" })
        .eq("user_id", input.request.user.id).eq("assistant_naming_state", "unprompted")
        .select("user_id");
      if (error) {
        yield { event: "error", data: { code: "context_load_failed", message: "Mình chưa đọc được ngữ cảnh lúc này.", retryable: true } };
        return;
      }
      if (claimed && claimed.length > 0) {
        yield* scriptedReply(naming.reply);
        return;
      }
      // Lost the race: another turn already greeted; fall through as prompted.
    }
    const effective = naming.kind === "greeting"
      ? resolveNamingTurn({ namingState: "prompted", message: input.request.message.text, locale: input.request.user.locale })
      : naming;
    if (effective.kind === "named") {
      const checked = await checkDefaultAssistantName(atum, effective.name);
      if (!checked.ok) {
        // A refused name keeps the naming window open, so the next reply can be a name.
        if (checked.refused === "reserved") yield* scriptedReply(reservedNameReply(effective.name, input.request.user.locale));
        else if (checked.refused === "invalid") yield* scriptedReply(unusableNameReply(input.request.user.locale));
        else yield nameSaveFailed;
        return;
      }
      const { error } = await atum.from("handles")
        .update({ assistant_name: checked.name, assistant_naming_state: "done" })
        .eq("user_id", input.request.user.id);
      if (error) {
        yield nameSaveFailed;
        return;
      }
      yield* scriptedReply(checked.name === effective.name ? effective.reply : namedReply(checked.name, input.request.user.locale));
      return;
    }
    if (effective.kind === "reserved") {
      yield* scriptedReply(effective.reply);
      return;
    }
    if (effective.kind === "deflected") {
      // Not a name: close the naming window (never ask again), answer normally, append the note once.
      const { error } = await atum.from("handles")
        .update({ assistant_naming_state: "done" })
        .eq("user_id", input.request.user.id).eq("assistant_naming_state", "prompted");
      if (!error) deflectedNote = effective.namelessNote;
    }

    if (effective.kind === "ready") {
      const lastAssistantText = [...historyRows].reverse().find((message) => message.sender_type === "specialist" && message.sender_id === "troly")?.content ?? "";
      const waitingForRename = /Bạn muốn gọi mình là gì\?|What would you like to call me\?/iu.test(lastAssistantText);
      const renameRequest = input.request.message.text.match(/(?:đặt tên lại|đổi tên)(?:\s+cho\s+(?:mình|bạn))?(?:\s+(?:thành|là))?(?:\s+(.+))?$|rename yourself(?:\s+to)?(?:\s+(.+))?$/iu);
      if (waitingForRename || renameRequest) {
        const requestedName = (waitingForRename ? input.request.message.text : (renameRequest?.[1] ?? renameRequest?.[2] ?? "")).trim();
        const english = input.request.user.locale.toLowerCase().startsWith("en");
        if (requestedName && isReservedAssistantName(requestedName)) {
          yield* scriptedReply(reservedNameReply(requestedName, input.request.user.locale));
          return;
        }
        if (requestedName && !isValidAssistantName(requestedName)) {
          yield* scriptedReply(english ? "That name won't fit — something shorter?" : "Tên này dài quá — bạn chọn cái gọn hơn nhé?");
          return;
        }
        if (!requestedName) {
          yield* scriptedReply(english ? "What would you like to call me?" : "Bạn muốn gọi mình là gì?");
          return;
        }
        const checked = await checkDefaultAssistantName(atum, requestedName);
        if (!checked.ok) {
          if (checked.refused === "reserved") yield* scriptedReply(reservedNameReply(requestedName, input.request.user.locale));
          else if (checked.refused === "invalid") yield* scriptedReply(unusableNameReply(input.request.user.locale));
          else yield nameSaveFailed;
          return;
        }
        const { error } = await atum.from("handles")
          .update({ assistant_name: checked.name, assistant_naming_state: "done" })
          .eq("user_id", input.request.user.id);
        if (error) {
          yield nameSaveFailed;
          return;
        }
        yield* scriptedReply(english ? `Done — ${checked.name} from now on.` : `Ok, từ giờ mình là ${checked.name}.`);
        return;
      }
    }
  }

  {
    const introduction = moonIntroductionFor(input.request.message.text, input.request.user.locale);
    if (introduction) {
      yield { event: "typing", data: {} };
      yield {
        event: "introduction.offer",
        data: {
          target: "moon",
          reason: introduction.reason,
          context_summary: introduction.contextSummary,
        },
      };
      yield { event: "delta", data: { text: introduction.reply } };
      yield { event: "message.complete", data: { message_id: crypto.randomUUID(), text: introduction.reply } };
      return;
    }
  }

  const runnerInput: TrolyRunInput = {
    messageId: input.messageId,
    message: input.request.message.text,
    locale: input.request.user.locale,
    assistantName: handle.assistant_name ?? "Trợ lý",
    userDisplayName: handle.display_name,
    history: historyRows.slice(-20).map((message) => ({ role: message.sender_type === "user" || message.sender_type === "human" ? "user" : "assistant", content: message.content })),
    memory: [
      ...(privateMemory ?? []).map((entry) => ({ category: entry.category, content: entry.content, source: `${entry.source_specialist}:${entry.source_kind}` })),
      ...input.request.context.shared_memory.map((entry: TurnRequest["context"]["shared_memory"][number]) => ({
        category: entry.category,
        content: entry.content,
        source: `${entry.source.specialist}:${entry.source.kind}`,
      })),
    ],
    group: false,
    actionsEnabled: input.actionsEnabled === true && input.actionOwner === true,
    ...(input.invokedBy ? { invokedBy: input.invokedBy } : {}),
  };
  const dependencies = {
    ...(process.env.GEMINI_API_KEY ? { apiKey: process.env.GEMINI_API_KEY } : {}),
    ...(process.env.TROLY_GEMINI_MODEL ? { model: process.env.TROLY_GEMINI_MODEL } : {}),
    saveNote: async (note: { content: string; category: string }) => {
      const { error } = await atum.from("memory_entries").insert({
        user_id: input.request.user.id,
        content: note.content.trim(),
        category: note.category,
        sensitivity: sensitivityForMemoryCategory(note.category),
        source_app_id: "00000000-0000-4000-8000-000000000001",
        source_specialist: "troly",
        source_kind: sourceKindFor(input.request.message.text),
        source_date: new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Ho_Chi_Minh" }).format(new Date()),
      });
      if (error) throw error;
    },
  };
  const events = runTrolyTurn(runnerInput, dependencies);
  yield* deflectedNote ? withNamelessNote(events, deflectedNote) : events;
}
