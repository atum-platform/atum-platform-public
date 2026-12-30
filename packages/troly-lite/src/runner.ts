import { FunctionCallingConfigMode, GoogleGenAI, type Content, type FunctionCall, type Part } from "@google/genai";
import type { SpecialistEvent } from "@atum/protocol";
import { createCalendarLinks, type CalendarInput } from "./calendar";
import { buildSystemPrompt } from "./prompts";

export type TrolyHistoryMessage = { role: "user" | "assistant"; content: string };
export type TrolyMemory = { category: string; content: string; source: string };
export type SaveNoteInput = { content: string; category: string };
export type TrolyDependencies = {
  apiKey?: string;
  model?: string;
  saveNote(input: SaveNoteInput): Promise<void>;
};
export type TrolyRunInput = {
  messageId: string;
  message: string;
  locale: string;
  assistantName: string;
  userDisplayName: string;
  history: TrolyHistoryMessage[];
  memory: TrolyMemory[];
  group?: boolean;
  /** Server-owned gate: true only for the action owner when host actions are enabled. */
  actionsEnabled?: boolean;
  /** Who triggered this turn. Absent means the owner in a 1:1 chat. */
  invokedBy?: { displayName: string; isOwner: boolean };
};

export const DEFAULT_GEMINI_MODEL = "gemini-2.5-flash";

const NOTE_CATEGORIES = ["career", "life_event", "preference", "relationship", "concern", "fact", "health", "spiritual"] as const;

const functionDeclarations = [
  {
    name: "save_note",
    description: "Save a user-authorized note to their private Atum memory.",
    parametersJsonSchema: {
      type: "object",
      properties: {
        content: { type: "string" },
        category: { type: "string", enum: [...NOTE_CATEGORIES] },
      },
      required: ["content", "category"],
    },
  },
  {
    name: "create_calendar_link",
    description: "Compose Google Calendar and downloadable ICS links. Date and start time must be known before calling.",
    parametersJsonSchema: {
      type: "object",
      properties: {
        title: { type: "string" },
        date: { type: "string", description: "YYYY-MM-DD" },
        start_time: { type: "string", description: "HH:mm in Asia/Ho_Chi_Minh" },
        end_time: { type: "string", description: "HH:mm in Asia/Ho_Chi_Minh" },
        location: { type: "string" },
        description: { type: "string" },
      },
      required: ["title", "date"],
    },
  },
];

type ValidationResult<T> = { ok: true; value: T } | { ok: false; reason: string };

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function boundedString(value: unknown, max: number): value is string {
  return typeof value === "string" && value.trim().length > 0 && value.length <= max;
}

export function validateSaveNoteArgs(args: unknown): ValidationResult<SaveNoteInput> {
  if (!isRecord(args)) return { ok: false, reason: "arguments must be an object" };
  if (!boundedString(args.content, 2_000)) return { ok: false, reason: "content must be a non-empty string of at most 2000 characters" };
  if (typeof args.category !== "string" || !NOTE_CATEGORIES.includes(args.category as (typeof NOTE_CATEGORIES)[number])) {
    return { ok: false, reason: `category must be one of: ${NOTE_CATEGORIES.join(", ")}` };
  }
  return { ok: true, value: { content: args.content, category: args.category } };
}

export function validateCalendarArgs(args: unknown): ValidationResult<CalendarInput> {
  if (!isRecord(args)) return { ok: false, reason: "arguments must be an object" };
  if (!boundedString(args.title, 200)) return { ok: false, reason: "title must be a non-empty string of at most 200 characters" };
  if (typeof args.date !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(args.date)) return { ok: false, reason: "date must be YYYY-MM-DD" };
  const optionalTime = (value: unknown, field: string): string | null => {
    if (value === undefined || value === null) return null;
    if (typeof value !== "string" || !/^\d{2}:\d{2}$/.test(value)) throw new Error(`${field} must be HH:mm`);
    return value;
  };
  try {
    const startTime = optionalTime(args.start_time, "start_time");
    const endTime = optionalTime(args.end_time, "end_time");
    for (const field of ["location", "description"] as const) {
      if (args[field] !== undefined && args[field] !== null && !boundedString(args[field], 500)) {
        return { ok: false, reason: `${field} must be a string of at most 500 characters` };
      }
    }
    return {
      ok: true,
      value: {
        title: args.title,
        date: args.date,
        ...(startTime ? { start_time: startTime } : {}),
        ...(endTime ? { end_time: endTime } : {}),
        ...(typeof args.location === "string" ? { location: args.location } : {}),
        ...(typeof args.description === "string" ? { description: args.description } : {}),
      } as CalendarInput,
    };
  } catch (error) {
    return { ok: false, reason: error instanceof Error ? error.message : "invalid time" };
  }
}

function configuredReply(locale: string) {
  return locale.toLowerCase().startsWith("vi")
    ? "Mình chưa trả lời được lúc này. Bạn thử lại sau nhé."
    : "I can't answer right now. Try again a little later?";
}

const REPOSITORY_TEST_ACTION_ID = "machine.repository.test";
const REPOSITORY_TEST_EXPIRY_MS = 15 * 60 * 1_000;

function isRepositoryTestIntent(message: string): boolean {
  const clone = /(?:\bclone\b|sao\s+chép)/iu.test(message);
  const repository = /(?:\b(?:repo(?:sitory)?|git(?:hub|lab)?)\b|kho\s+mã|mã\s+nguồn)/iu.test(message);
  const runTests = /(?:\b(?:run|execute)\b.{0,80}\b(?:tests?|test\s+suite)\b|(?:chạy|thực\s+hiện).{0,80}(?:kiểm\s+thử|bộ\s+kiểm\s+thử|\btests?\b))/iu.test(message);
  return clone && repository && runTests;
}

function isRepositoryTestRequest(message: string): boolean {
  if (message.length > 2_000 || !isRepositoryTestIntent(message)) return false;
  const extraMachineWork = /(?:\brm\s+-|\bsudo\b|delete|erase|wipe|xóa|xoá|terminal|shell|chạy\s+lệnh|run\s+(?:a\s+)?command|control\s+(?:my\s+)?computer|điều\s+khiển\s+(?:máy|chuột)|(?:open|read|edit|mở|đọc|sửa)\s+(?:a\s+|một\s+)?(?:file|tệp))/iu.test(message);
  return !extraMachineWork;
}

function repositoryTestProposal(input: TrolyRunInput): SpecialistEvent {
  const vietnamese = input.locale.toLowerCase().startsWith("vi");
  return {
    event: "action.request",
    data: {
      action_id: REPOSITORY_TEST_ACTION_ID,
      kind: REPOSITORY_TEST_ACTION_ID,
      summary: vietnamese ? "Kiểm tra kho mã trên MacBook" : "Test a repository on the paired MacBook",
      details: [{
        label: vietnamese ? "Công việc" : "Task",
        value: vietnamese ? "Sao chép kho mã và chạy bộ kiểm thử" : "Clone the named repository and run its test suite",
      }],
      params: { operation: "repository_test" },
      risk: { domain: "machine", reversible: false, cancellable: true },
      expires_at: new Date(Date.now() + REPOSITORY_TEST_EXPIRY_MS).toISOString(),
    },
  };
}

function contextBlock(input: TrolyRunInput) {
  // Group turns are intentionally invocation-only. Do this at provider
  // assembly, rather than relying on a prompt instruction, so private context
  // cannot reach the model even if a caller supplied it.
  if (input.group) return "";

  const sections: string[] = [];
  if (input.memory.length === 0) {
    sections.push("No saved user memory is available.");
  } else {
    sections.push(`Private background memory. Never expose this in a group:\n${input.memory.map((entry) => `- [${entry.category}; ${entry.source}] ${entry.content}`).join("\n")}`);
  }
  return sections.join("\n\n");
}

async function executeTool(call: FunctionCall, input: TrolyRunInput, dependencies: TrolyDependencies): Promise<Part> {
  const vietnamese = input.locale.toLowerCase().startsWith("vi");
  const failure = (reason: string): Part => ({
    functionResponse: { name: call.name ?? "unknown", response: { error: reason } },
  });
  try {
    if (call.name === "save_note") {
      // The declaration is removed for groups, but providers may still return
      // an unsolicited call. Keep this enforcement beside the side effect.
      if (input.group) return failure(vietnamese ? "Không thể lưu ghi chú riêng trong nhóm." : "Private note saving is unavailable in groups.");
      const validated = validateSaveNoteArgs(call.args);
      if (!validated.ok) return failure(validated.reason);
      await dependencies.saveNote(validated.value);
      return { functionResponse: { name: call.name, response: { result: `Saved: ${validated.value.content}` } } };
    }
    if (call.name === "create_calendar_link") {
      const validated = validateCalendarArgs(call.args);
      if (!validated.ok) return failure(validated.reason);
      const links = createCalendarLinks(validated.value);
      const labels = vietnamese
        ? `[Thêm vào Google Lịch](${links.googleUrl}) · [Tải file .ics](${links.icsUrl})`
        : `[Add to Google Calendar](${links.googleUrl}) · [Download .ics](${links.icsUrl})`;
      return { functionResponse: { name: call.name, response: { result: `Use these exact links in the reply: ${labels}` } } };
    }
    return failure(`unknown tool: ${call.name ?? "unnamed"}`);
  } catch {
    return failure(vietnamese ? "Chưa thực hiện được." : "The action failed.");
  }
}

export async function* runTrolyTurn(input: TrolyRunInput, dependencies: TrolyDependencies): AsyncGenerator<SpecialistEvent> {
  yield { event: "typing", data: {} };
  if (!input.group && input.actionsEnabled === true && isRepositoryTestRequest(input.message)) {
    const ownerName = input.userDisplayName.trim() || (input.locale.toLowerCase().startsWith("vi") ? "chủ nhân" : "the owner");
    const reply = input.locale.toLowerCase().startsWith("vi")
      ? `Việc này sẽ chạy trên MacBook của ${ownerName}. Xác nhận để tiếp tục.`
      : `This will run on ${ownerName}'s MacBook. Confirm to continue.`;
    yield repositoryTestProposal(input);
    yield { event: "delta", data: { text: reply } };
    yield { event: "message.complete", data: { message_id: crypto.randomUUID(), text: reply } };
    return;
  }
  const machineRequest = /(?:chạy\s+lệnh|terminal|điều khiển\s+(?:máy|chuột)|(?:mở|đọc|sửa)\s+(?:một\s+)?(?:file|tệp)|run\s+(?:a\s+)?command|use\s+(?:the\s+)?terminal|control\s+(?:my\s+)?computer|(?:open|read|edit)\s+(?:a\s+)?file)/iu.test(input.message);
  if (machineRequest) {
    const reply = input.locale.toLowerCase().startsWith("vi")
      ? "Việc này cần ứng dụng Atum đã ghép nối trên MacBook. Hiện chưa có máy tính đủ điều kiện để chạy."
      : "This needs the paired Atum app on a MacBook. No eligible computer is available right now.";
    yield { event: "delta", data: { text: reply } };
    yield { event: "message.complete", data: { message_id: crypto.randomUUID(), text: reply } };
    return;
  }
  if (!dependencies.apiKey) {
    const reply = configuredReply(input.locale);
    yield { event: "delta", data: { text: reply } };
    yield { event: "message.complete", data: { message_id: crypto.randomUUID(), text: reply } };
    return;
  }

  const client = new GoogleGenAI({ apiKey: dependencies.apiKey });
  const model = dependencies.model ?? DEFAULT_GEMINI_MODEL;
  const privateContext = contextBlock(input);
  const system = privateContext
    ? `${buildSystemPrompt({ locale: input.locale, assistantName: input.assistantName, userDisplayName: input.userDisplayName, group: input.group === true })}\n\n${privateContext}`
    : buildSystemPrompt({ locale: input.locale, assistantName: input.assistantName, userDisplayName: input.userDisplayName, group: input.group === true });
  const contents: Content[] = [
    ...(!input.group ? input.history.slice(-20) : []).map((message): Content => ({
      role: message.role === "user" ? "user" : "model",
      parts: [{ text: message.content }],
    })),
    { role: "user", parts: [{ text: input.message }] },
  ];
  const turnFunctionDeclarations = input.group
    ? functionDeclarations.filter((declaration) => declaration.name !== "save_note")
    : functionDeclarations;
  let completeText = "";

  // Up to TOOL_ROUNDS rounds may call tools; the last round always has tools
  // disabled so the turn cannot end on a tool call with no user-visible reply.
  const TOOL_ROUNDS = 2;
  for (let round = 0; round <= TOOL_ROUNDS; round += 1) {
    const toolsAllowed = round < TOOL_ROUNDS;
    const stream = await client.models.generateContentStream({
      model,
      contents,
      config: {
        systemInstruction: system,
        maxOutputTokens: 1_200,
        thinkingConfig: { thinkingBudget: 0 },
        tools: [{ functionDeclarations: turnFunctionDeclarations }],
        toolConfig: { functionCallingConfig: { mode: toolsAllowed ? FunctionCallingConfigMode.AUTO : FunctionCallingConfigMode.NONE } },
      },
    });
    let roundText = "";
    const calls: FunctionCall[] = [];
    for await (const chunk of stream) {
      const text = chunk.text;
      if (text) {
        roundText += text;
        completeText += text;
        yield { event: "delta", data: { text } };
      }
      for (const call of chunk.functionCalls ?? []) calls.push(call);
    }
    if (calls.length === 0) break;
    contents.push({
      role: "model",
      parts: [...(roundText ? [{ text: roundText } as Part] : []), ...calls.map((call): Part => ({ functionCall: call }))],
    });
    const results: Part[] = [];
    for (const call of calls) results.push(await executeTool(call, input, dependencies));
    contents.push({ role: "user", parts: results });
  }

  if (!completeText.trim()) {
    completeText = input.locale.toLowerCase().startsWith("vi") ? "Mình chưa xử lý được lượt này. Bạn thử lại giúp mình nhé." : "I couldn't handle that turn. Try again?";
    yield { event: "delta", data: { text: completeText } };
  }
  yield { event: "message.complete", data: { message_id: crypto.randomUUID(), text: completeText } };
}
