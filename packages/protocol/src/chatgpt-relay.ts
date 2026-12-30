import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

export const CHATGPT_RELAY_PROFILE = "atum.chatgpt-relay/1" as const;
export const CHATGPT_RELAY_REQUEST_MAX_BYTES = 800_000;
export const CHATGPT_RELAY_RESPONSE_MAX_BYTES = 800_000;
export const CHATGPT_RELAY_CAPABILITY_MAX_MS = 60_000;

const maxSafe = Number.MAX_SAFE_INTEGER;
const uuid = z.string().uuid();
const effort = z.enum(["low", "medium", "high"]);
const model = z.string().min(1).check(utf16Max(200)).regex(/^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/u);

export const ChatGptRelayModelSchema = z.object({
  id: model,
  displayName: z.string().min(1).check(utf16Max(120)),
  efforts: z.array(effort).max(3).refine(value => new Set(value).size === value.length, "unique efforts"),
  defaultEffort: effort,
  contextBudget: z.number().int().min(1).max(2_000_000),
  outputBudget: z.number().int().min(1).max(200_000),
}).strict();

export const ChatGptRelayStatusSchema = z.discriminatedUnion("state", [
  z.object({ profile: z.literal(CHATGPT_RELAY_PROFILE), revision: z.number().int().min(0).max(maxSafe),
    state: z.literal("disabled"), models: z.tuple([]) }).strict(),
  z.object({ profile: z.literal(CHATGPT_RELAY_PROFILE), revision: z.number().int().min(1).max(maxSafe),
    state: z.literal("enabled"), deviceServiceId: uuid, selectedAt: z.number().int().min(0).max(maxSafe),
    models: z.array(ChatGptRelayModelSchema).min(1).max(64) }).strict(),
]);

export const ChatGptRelayEnableSchema = z.object({
  profile: z.literal(CHATGPT_RELAY_PROFILE), requestId: uuid, deviceServiceId: uuid,
  models: z.array(ChatGptRelayModelSchema).min(1).max(64),
}).strict();

export const ChatGptRelayDisableSchema = z.object({
  profile: z.literal(CHATGPT_RELAY_PROFILE), requestId: uuid,
  expectedRevision: z.number().int().min(1).max(maxSafe),
}).strict();

export const ChatGptRelayRequestSchema = z.object({
  capabilityId: uuid, ownerPrincipal: uuid, agentPrincipal: uuid, invocationId: uuid,
  model, effort, deviceServiceId: uuid, connectionId: uuid,
  connectionEpoch: z.number().int().min(1).max(maxSafe), issuedAt: z.number().int().min(0).max(maxSafe),
  expiresAt: z.number().int().min(0).max(maxSafe),
  maxResponseBytes: z.number().int().min(1).max(CHATGPT_RELAY_RESPONSE_MAX_BYTES),
  requestBytes: z.number().int().min(1).max(CHATGPT_RELAY_REQUEST_MAX_BYTES),
  request: z.record(z.string(), z.unknown()),
}).strict().superRefine((value, context) => {
  if (value.expiresAt < value.issuedAt || value.expiresAt - value.issuedAt > CHATGPT_RELAY_CAPABILITY_MAX_MS) {
    context.addIssue({ code: "custom", path: ["expiresAt"], message: "relay capability window" });
  }
});

export const ChatGptRelayResponseSchema = z.union([
  z.object({ capabilityId: uuid, state: z.literal("completed"), status: z.literal(200),
    response: z.record(z.string(), z.unknown()) }).strict(),
  z.object({ capabilityId: uuid, state: z.literal("refused"), status: z.number().int().min(400).max(599),
    code: z.enum(["wrong_owner", "wrong_agent", "wrong_device", "stale_connection", "expired", "replayed",
      "relay_disabled", "model_unavailable", "request_too_large", "response_too_large",
      "chatgpt_unavailable", "stopped", "invalid_request"]) }).strict(),
]);

export type ChatGptRelayModel = z.infer<typeof ChatGptRelayModelSchema>;
export type ChatGptRelayStatus = z.infer<typeof ChatGptRelayStatusSchema>;
export type ChatGptRelayEnable = z.infer<typeof ChatGptRelayEnableSchema>;
export type ChatGptRelayDisable = z.infer<typeof ChatGptRelayDisableSchema>;
export type ChatGptRelayRequest = z.infer<typeof ChatGptRelayRequestSchema>;
export type ChatGptRelayResponse = z.infer<typeof ChatGptRelayResponseSchema>;
