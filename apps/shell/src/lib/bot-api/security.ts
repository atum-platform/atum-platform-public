import { createHash, timingSafeEqual } from "node:crypto";
import { BotApiCredentialTokenSchema } from "@atum/protocol/bot-api";
import { BotApiHttpError } from "./errors";

export interface ParsedBotToken { token: string; keyId: string; digest: string }
export function parseBotToken(token: string): ParsedBotToken {
  if (!BotApiCredentialTokenSchema.safeParse(token).success) throw new BotApiHttpError(401, "Unauthorized");
  return { token, keyId: token.slice(5, 17), digest: createHash("sha256").update(token, "utf8").digest("hex") };
}
export function constantTimeDigestEqual(actual: string, expected: string): boolean {
  const a = Buffer.from(actual, "hex"), b = Buffer.from(expected, "hex");
  return a.length === 32 && b.length === 32 && timingSafeEqual(a, b);
}
