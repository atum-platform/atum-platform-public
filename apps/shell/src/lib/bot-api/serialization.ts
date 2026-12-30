import {
  BotApiInlineKeyboardMarkupSchema, BotApiMethodResponseSchemas, type BotApiSupportedMethod,
} from "@atum/protocol/bot-api";
import type { z } from "zod";
import { BotApiHttpError } from "./errors";

type BotApiInlineKeyboardMarkup = z.infer<typeof BotApiInlineKeyboardMarkupSchema>;

export function keyboardFallback(markup?: BotApiInlineKeyboardMarkup): string | undefined {
  if (!markup) return undefined;
  return markup.inline_keyboard
    .flat()
    .map((button) => ("url" in button ? `${button.text}: ${button.url}` : `› ${button.text}`))
    .join("\n");
}

export function assertMethodResult(method: BotApiSupportedMethod, result: unknown): unknown {
  const parsed = BotApiMethodResponseSchemas[method].shape.result.safeParse(result);
  if (!parsed.success) throw new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
  return parsed.data;
}
