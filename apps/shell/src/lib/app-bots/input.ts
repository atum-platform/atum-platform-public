import { z } from "zod";
import { botRequestHash, sha256 as shaToken, type BotTurnInput } from "./envelope";
import {
  HttpBodyInvalidJsonError,
  HttpBodyInvalidUtf8Error,
  HttpBodyMissingError,
  HttpBodyTooLargeError,
  readBoundedJson,
} from "../http-body.ts";

import {
  NO_STORE_JSON_HEADERS,
  REFUSED_BOUNDARY_HEADERS,
  UUID_LOWER_RE,
  findForbiddenHeader,
} from "../http-guards.ts";

export class AppBotError extends Error {
  constructor(public status: number, public code: string, public retryAfterMs?: number) { super(code); }
}
export const BotUuid = z.string().regex(UUID_LOWER_RE);
const text = (limit: number) => z.string().min(1).max(limit).refine(value => !/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u.test(value));
const eventId = z.string().min(2).max(1024).startsWith("$");
const roomId = z.string().min(3).max(1024).startsWith("!");
const quote = z.object({ source: z.enum(["bot", "explicit"]), event_id: eventId, text: text(4000) }).strict().nullable();
const schema = z.object({
  v: z.literal(1), instance: BotUuid, room_id: roomId, event_id: eventId,
  event_ts: z.number().int().nonnegative().max(8640000000000000),
  sender: z.string().min(3).max(1024).regex(/^@[^:]+:atumplatform\.com$/u),
  sender_device: z.string().min(1).max(255),
  room: z.object({ kind: z.enum(["direct", "group"]), member_count: z.number().int().min(2).max(100000) }).strict(),
  invocation: z.object({ kind: z.enum(["direct", "mention", "reply"]), text: text(20000) }).strict(),
  quote, request_hash: z.string().regex(/^[0-9a-f]{64}$/u),
}).strict();
export function parseBotTurn(slug: string, value: unknown): BotTurnInput {
  const parsed = schema.safeParse(value);
  if (!parsed.success) throw new AppBotError(400, "invalid_request");
  const input = parsed.data;
  if ((input.room.kind === "direct") !== (input.invocation.kind === "direct")
    || input.room.kind === "direct" && (input.quote !== null || input.room.member_count !== 2)
    || input.room.kind === "group" && input.invocation.text.length > 4000
    || botRequestHash(slug, input) !== input.request_hash) throw new AppBotError(400, "invalid_request");
  return input;
}
export async function botBody(
  request: Request,
  limit: number,
  tooLarge: { status: number; code: string } = { status: 400, code: "invalid_request" },
): Promise<unknown> {
  if (request.headers.get("content-type")?.split(";")[0]?.trim() !== "application/json") throw new AppBotError(400, "invalid_request");
  try {
    return await readBoundedJson(request, limit, {
      checkContentLength: "strict",
      requireBody: true,
      fatalUtf8: true,
    });
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) throw new AppBotError(tooLarge.status, tooLarge.code);
    if (
      error instanceof HttpBodyMissingError
      || error instanceof HttpBodyInvalidUtf8Error
      || error instanceof HttpBodyInvalidJsonError
    ) {
      throw new AppBotError(400, "invalid_request");
    }
    throw error;
  }
}
export function botCredentials(request: Request): { host: string; digest: string } {
  const token = request.headers.get("authorization")?.match(/^Bearer ([A-Za-z0-9_-]{43})$/u)?.[1];
  const host = request.headers.get("x-atum-bot-host");
  if (!token || !BotUuid.safeParse(host).success
    || findForbiddenHeader(request.headers, REFUSED_BOUNDARY_HEADERS)) throw new AppBotError(401, "unauthenticated");
  return { host: host!, digest: shaToken(token) };
}
export const BOT_HEADERS = NO_STORE_JSON_HEADERS;
export const botJson = (value: unknown, status = 200) => new Response(JSON.stringify(value), { status, headers: BOT_HEADERS });
