import {
  BotApiIdempotencyKeySchema,
  BotApiMethodRequestSchemas,
  BotApiSupportedMethodSchema,
  type BotApiSupportedMethod,
} from "@atum/protocol/bot-api";
import type { ZodError } from "zod";
import { isBotApiChipsEmitEnabled, isBotApiChipRefreshEmitEnabled } from "./chips";
import { BotApiHttpError } from "./errors";

const MAX_BODY_BYTES = 128 * 1024;
const jsonFields = new Set(["allowed_updates", "reply_markup"]);
const booleanFields = new Set(["drop_pending_updates", "disable_web_page_preview"]);
const numberFields = new Set(["chat_id", "reply_to_message_id", "max_connections"]);

async function jsonBody(request: Request): Promise<unknown> {
  const contentType = request.headers.get("content-type")?.split(";", 1)[0]?.trim();
  if (contentType !== "application/json") throw new BotApiHttpError(400, "Bad Request: invalid JSON");
  const bytes = new Uint8Array(await request.arrayBuffer());
  if (bytes.byteLength > MAX_BODY_BYTES) throw new BotApiHttpError(400, "Bad Request: request body is too large");
  try { return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)); }
  catch { throw new BotApiHttpError(400, "Bad Request: invalid JSON"); }
}

function queryBody(url: URL): Record<string, unknown> {
  const body: Record<string, unknown> = {};
  for (const key of new Set(url.searchParams.keys())) {
    if (url.searchParams.getAll(key).length !== 1) throw new BotApiHttpError(400, `Bad Request: unsupported_parameter: ${key}`);
    const value = url.searchParams.get(key)!;
    if (jsonFields.has(key)) { try { body[key] = JSON.parse(value); } catch { body[key] = value; } }
    else if (booleanFields.has(key)) body[key] = value === "true" ? true : value === "false" ? false : value;
    else if (numberFields.has(key) && /^-?[0-9]+$/u.test(value)) body[key] = Number(value);
    else body[key] = value;
  }
  return body;
}

function validationFailure(error: ZodError, body: unknown): BotApiHttpError {
  const issue = error.issues[0];
  const unsupportedButton = findUnsupportedButtonType(body);
  if (unsupportedButton) return new BotApiHttpError(400, `Bad Request: unsupported_button_type: ${unsupportedButton}`);
  if (issue?.code === "unrecognized_keys") return new BotApiHttpError(400, `Bad Request: unsupported_parameter: ${issue.keys[0]}`);
  const path = issue?.path.join(".") ?? "";
  if (path.endsWith("chat_id")) return new BotApiHttpError(400, "Bad Request: chat not found");
  if (path.endsWith("action")) {
    const action = typeof body === "object" && body !== null && "action" in body
      ? String((body as { action?: unknown }).action)
      : "unknown";
    return new BotApiHttpError(400, `Bad Request: unsupported action: ${action}`);
  }
  if (path.endsWith("parse_mode")) return new BotApiHttpError(400, "Bad Request: unsupported parse_mode");
  if (path.endsWith("text")) {
    const text = typeof body === "object" && body !== null && "text" in body ? (body as { text?: unknown }).text : undefined;
    if (text === "") return new BotApiHttpError(400, "Bad Request: message text is empty");
    if (typeof text === "string" && text.length > 4096) return new BotApiHttpError(400, "Bad Request: message is too long");
    return new BotApiHttpError(400, "Bad Request: invalid_unicode");
  }
  if (path.endsWith("caption")) {
    const caption = typeof body === "object" && body !== null && "caption" in body ? (body as { caption?: unknown }).caption : undefined;
    if (typeof caption === "string" && caption.length > 1024) return new BotApiHttpError(400, "Bad Request: caption is too long");
    return new BotApiHttpError(400, "Bad Request: invalid_unicode");
  }
  if (path.endsWith("max_connections")) return new BotApiHttpError(400, "Bad Request: unsupported_parameter: max_connections");
  return new BotApiHttpError(400, "Bad Request: invalid parameters");
}

function findUnsupportedButtonType(value: unknown): string | undefined {
  if (!value || typeof value !== "object") return undefined;
  const object = value as Record<string, unknown>;
  for (const key of ["callback_data", "web_app", "login_url", "switch_inline_query", "switch_inline_query_current_chat",
    "request_contact", "request_location", "request_poll", "callback_game", "pay"]) {
    if (Object.hasOwn(object, key)) return key;
  }
  if (Object.hasOwn(object, "keyboard")) return "reply_keyboard";
  if (Object.hasOwn(object, "remove_keyboard")) return "remove_keyboard";
  if (Object.hasOwn(object, "force_reply")) return "force_reply";
  for (const child of Object.values(object)) {
    if (Array.isArray(child)) {
      for (const item of child) {
        const found = findUnsupportedButtonType(item);
        if (found) return found;
      }
    } else {
      const found = findUnsupportedButtonType(child);
      if (found) return found;
    }
  }
  return undefined;
}

const getMethods = new Set<BotApiSupportedMethod>(["getMe", "getWebhookInfo", "getCapabilities"]);
export async function parseMethodRequest(request: Request, methodName: string): Promise<{ method: BotApiSupportedMethod; body: any }> {
  const parsedMethod = BotApiSupportedMethodSchema.safeParse(methodName);
  if (!parsedMethod.success) throw new BotApiHttpError(400, `Bad Request: unsupported_method: ${methodName}`);
  const method = parsedMethod.data;
  if (request.method !== "POST" && !(request.method === "GET" && getMethods.has(method))) {
    throw new BotApiHttpError(405, "Method Not Allowed");
  }
  const body = request.method === "GET" ? queryBody(new URL(request.url)) : await jsonBody(request);
  const parsed = BotApiMethodRequestSchemas[method].safeParse(body);
  if (!parsed.success) throw validationFailure(parsed.error, body);
  if (method === "setWebhook" && "allowed_updates" in parsed.data) {
    const kinds = parsed.data.allowed_updates as readonly string[];
    if ((kinds.includes("chip_dismiss") && !isBotApiChipsEmitEnabled())
      || (kinds.includes("chip_refresh") && !isBotApiChipRefreshEmitEnabled())) {
      throw new BotApiHttpError(400, "Bad Request: invalid parameters");
    }
  }
  return { method, body: parsed.data };
}

export function parseIdempotencyKey(request: Request): string | undefined {
  const value = request.headers.get("x-atum-idempotency-key");
  if (!value) return undefined;
  if (!BotApiIdempotencyKeySchema.safeParse(value).success)
    throw new BotApiHttpError(400, "Bad Request: invalid idempotency key");
  return value;
}
