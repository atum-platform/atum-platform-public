import { OPENCODE_GO_MODEL_PATTERN } from "./provider-connection-custody.ts";
import { HttpBodyTooLargeError, readBoundedText } from "./http-body.ts";
import { isPlainObject as record, onlyAllowedKeys as exactKeys } from "./http-guards.ts";

export const OPENCODE_GO_ENDPOINT = "https://opencode.ai/zen/go/v1/chat/completions";
export const SUBSCRIPTION_REQUEST_BYTE_LIMIT = 400_000;
export const SUBSCRIPTION_TIMEOUT_MS = 120_000;
/** The upstream answer is read into memory, so it is capped before and while it is read. */
export const SUBSCRIPTION_RESPONSE_BYTE_LIMIT = 2 * 1024 * 1024;
/** The frozen `atum.provider-connections/1` chat_response content maximum. */
export const SUBSCRIPTION_CONTENT_MAX = 400_000;

type JsonRecord = Record<string, unknown>;
const toolName = /^[A-Za-z0-9_-]{1,64}$/u;
const efforts = new Set(["low", "medium", "high", "max"]);

function validProviderToolCall(value: unknown) {
  if (!record(value) || !exactKeys(value, ["id", "type", "function"]) || value.type !== "function") return false;
  if (typeof value.id !== "string" || value.id.length < 1 || value.id.length > 200) return false;
  return record(value.function) && exactKeys(value.function, ["name", "arguments"])
    && typeof value.function.name === "string" && toolName.test(value.function.name)
    && typeof value.function.arguments === "string" && value.function.arguments.length <= 200_000;
}

function validTool(value: unknown) {
  if (!record(value) || !exactKeys(value, ["type", "function"]) || value.type !== "function") return false;
  if (!record(value.function) || !exactKeys(value.function, ["name", "description", "parameters", "strict"])) return false;
  return typeof value.function.name === "string" && toolName.test(value.function.name)
    && (value.function.description === undefined || typeof value.function.description === "string")
    && record(value.function.parameters)
    && (value.function.strict === undefined || typeof value.function.strict === "boolean");
}

function validToolChoice(value: unknown) {
  if (value === undefined || value === "none" || value === "auto" || value === "required") return true;
  return record(value) && exactKeys(value, ["type", "function"]) && value.type === "function"
    && record(value.function) && exactKeys(value.function, ["name"])
    && typeof value.function.name === "string" && toolName.test(value.function.name);
}

/** A bounded OpenAI-compatible subscription request. The model is the grant's, never the body's. */
export function parseSubscriptionChatRequest(
  value: unknown, model: string, outputLimit: number,
): JsonRecord | null {
  if (!record(value) || !exactKeys(value, [
    "model", "messages", "tools", "tool_choice", "temperature", "top_p", "max_tokens", "stop", "stream",
    "reasoning_effort", "thinking",
  ])) return null;
  if (value.model !== model || !OPENCODE_GO_MODEL_PATTERN.test(model)) return null;
  if (value.stream !== undefined && value.stream !== false) return null;
  if (value.reasoning_effort !== undefined && !efforts.has(String(value.reasoning_effort))) return null;
  if (value.thinking !== undefined && !(record(value.thinking) && exactKeys(value.thinking, ["type"])
      && (value.thinking.type === "enabled" || value.thinking.type === "disabled"))) return null;
  if (!Array.isArray(value.messages) || value.messages.length < 1 || value.messages.length > 64) return null;
  for (const message of value.messages) {
    if (!record(message) || !exactKeys(message, ["role", "content", "name", "tool_calls", "tool_call_id"])) return null;
    const role = String(message.role);
    if (!new Set(["system", "user", "assistant", "tool"]).has(role)) return null;
    if (message.name !== undefined && (typeof message.name !== "string" || !toolName.test(message.name))) return null;
    if (role === "assistant") {
      if (!(typeof message.content === "string" || message.content === null)) return null;
      if (message.tool_call_id !== undefined) return null;
      if (message.tool_calls !== undefined && (!Array.isArray(message.tool_calls)
          || message.tool_calls.length < 1 || message.tool_calls.length > 64
          || !message.tool_calls.every(validProviderToolCall))) return null;
    } else if (role === "tool") {
      if (typeof message.content !== "string" || typeof message.tool_call_id !== "string"
          || message.tool_call_id.length < 1 || message.tool_call_id.length > 200
          || message.tool_calls !== undefined) return null;
    } else if (typeof message.content !== "string" || message.tool_calls !== undefined || message.tool_call_id !== undefined) return null;
    if (typeof message.content === "string" && message.content.length > 200_000) return null;
  }
  if (value.tools !== undefined && (!Array.isArray(value.tools) || value.tools.length > 64 || !value.tools.every(validTool))) return null;
  if (!validToolChoice(value.tool_choice)) return null;
  if (value.stop !== undefined && !(typeof value.stop === "string"
      || (Array.isArray(value.stop) && value.stop.length <= 4 && value.stop.every((item) => typeof item === "string")))) return null;
  if (value.max_tokens !== undefined && (!Number.isSafeInteger(value.max_tokens)
      || Number(value.max_tokens) < 1 || Number(value.max_tokens) > outputLimit)) return null;
  if (value.temperature !== undefined && (typeof value.temperature !== "number"
      || !Number.isFinite(value.temperature) || value.temperature < 0 || value.temperature > 2)) return null;
  if (value.top_p !== undefined && (typeof value.top_p !== "number"
      || !Number.isFinite(value.top_p) || value.top_p < 0 || value.top_p > 1)) return null;
  return value;
}

/** The provider's own thinking knob where OpenCode Go documents one; nothing for the rest. */
export function subscriptionThinkingBody(model: string, effort: unknown, thinking: unknown): JsonRecord {
  if (thinking !== undefined && record(thinking) && thinking.type === "disabled") return {};
  if (typeof effort !== "string" || !efforts.has(effort)) return {};
  if (model.startsWith("glm-5.2")) return { reasoning_effort: effort === "max" ? "max" : "high" };
  if (/^kimi-k2/u.test(model)) return { reasoning_effort: effort === "max" ? "high" : effort };
  if (/^deepseek-v4/u.test(model)) return { reasoning_effort: effort };
  return {};
}

export interface SubscriptionResponse {
  id: string; object: "chat.completion"; created: number; model: string;
  choices: Array<{ index: number; finish_reason: string; message: { role: "assistant"; content: string;
    tool_calls?: Array<{ id: string; type: "function"; function: { name: string; arguments: string } }> } }>;
  usage: { prompt_tokens: number; completion_tokens: number; total_tokens: number };
}

function counter(value: unknown) {
  return Number.isSafeInteger(value) && Number(value) >= 0 ? Number(value) : null;
}

/** Code points, matching the contract checker; no intermediate array for a large answer. */
function codePoints(value: string) {
  let count = 0;
  for (const _ of value) count += 1;
  return count;
}

export type SubscriptionResponseBody =
  | { readonly ok: true; readonly text: string }
  | { readonly ok: false; readonly reason: "too_large" | "interrupted" };

/**
 * Read an upstream answer under a hard byte cap. A declared Content-Length above the cap is refused
 * before one byte is read; a chunked or undeclared body is abandoned the moment it crosses the cap,
 * so a broken or hostile provider can never make the Shell buffer an unbounded response.
 */
export async function readSubscriptionResponseBody(
  response: Response, limit: number = SUBSCRIPTION_RESPONSE_BYTE_LIMIT,
): Promise<SubscriptionResponseBody> {
  try {
    const text = await readBoundedText(response, limit, { checkContentLength: "strict16" });
    return { ok: true, text };
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) return { ok: false, reason: "too_large" };
    return { ok: false, reason: "interrupted" };
  }
}

/** Only the OpenAI-compatible answer is projected; an upstream error body never reaches a client. */
export function projectSubscriptionResponse(value: unknown, model: string): SubscriptionResponse | null {
  if (!record(value) || typeof value.id !== "string" || value.id.length < 1 || value.id.length > 200
    || !Array.isArray(value.choices) || value.choices.length < 1 || value.choices.length > 16
    || !record(value.usage)) return null;
  const prompt = counter(value.usage.prompt_tokens);
  const completion = counter(value.usage.completion_tokens);
  const total = counter(value.usage.total_tokens);
  if (prompt === null || completion === null || total === null || total !== prompt + completion) return null;
  const choices = [];
  for (const [index, choice] of value.choices.entries()) {
    if (!record(choice) || !record(choice.message)
      || (choice.message.role !== "assistant" && choice.message.role !== undefined)
      || typeof choice.message.content !== "string"
      || codePoints(choice.message.content) > SUBSCRIPTION_CONTENT_MAX) return null;
    const message: SubscriptionResponse["choices"][number]["message"] = {
      role: "assistant", content: choice.message.content,
    };
    if (choice.message.tool_calls !== undefined) {
      if (!Array.isArray(choice.message.tool_calls) || choice.message.tool_calls.length > 64
        || !choice.message.tool_calls.every(validProviderToolCall)) return null;
      message.tool_calls = choice.message.tool_calls as NonNullable<typeof message.tool_calls>;
    }
    choices.push({
      index: Number.isSafeInteger(choice.index) ? Number(choice.index) : index,
      finish_reason: typeof choice.finish_reason === "string" ? choice.finish_reason : "stop",
      message,
    });
  }
  return {
    id: value.id, object: "chat.completion",
    created: Number.isSafeInteger(value.created) ? Number(value.created) : 0,
    model: typeof value.model === "string" && OPENCODE_GO_MODEL_PATTERN.test(value.model) ? value.model : model,
    choices,
    usage: { prompt_tokens: prompt, completion_tokens: completion, total_tokens: total },
  };
}
