import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

// atum.provider-connections/1 (spec/provider-connections/v1): account-wide subscription
// connections. The status the owner reads never contains a credential; the one connect request
// carries the provider key once, and every later surface sees only a closed connection shape.
export const PROVIDER_CONNECTIONS_PROFILE = "atum.provider-connections/1" as const;
export const PROVIDER_CONNECTION_IDS = ["opencode_go"] as const;
export const OPENCODE_GO_MODEL_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/u;
export const PROVIDER_KEY_MIN_LENGTH = 8;
export const PROVIDER_KEY_MAX_LENGTH = 512;

const MAX_SAFE = Number.MAX_SAFE_INTEGER;
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const effort = z.enum(["low", "medium", "high"]);
const modelId = z.string().min(1).check(utf16Max(200)).regex(OPENCODE_GO_MODEL_PATTERN);
const provider = z.enum(PROVIDER_CONNECTION_IDS);

export const ProviderModelDescriptorSchema = z.object({
  id: modelId,
  displayName: z.string().min(1).check(utf16Max(120)),
  efforts: z.array(effort).max(3).refine(values => new Set(values).size === values.length, "unique efforts"),
  defaultEffort: effort,
  contextBudget: z.number().int().min(1).max(2_000_000),
  outputBudget: z.number().int().min(1).max(2_000_000),
}).strict();

export const ProviderConnectionSchema = z.union([
  z.object({
    provider,
    state: z.literal("connected"),
    revision: z.number().int().min(0).max(MAX_SAFE),
    models: z.array(ProviderModelDescriptorSchema).max(64),
    modelPolicy: z.literal("subscription"),
    connectedAt: z.number().int().min(0).max(MAX_SAFE),
    keyVersion: z.number().int().min(1).max(2_147_483_647),
  }).strict(),
  z.object({
    provider,
    state: z.literal("disconnected"),
    revision: z.number().int().min(0).max(MAX_SAFE),
    models: z.array(ProviderModelDescriptorSchema).max(64),
    modelPolicy: z.literal("none"),
  }).strict(),
]);

export const ProviderConnectionsStatusSchema = z.object({
  profile: z.literal(PROVIDER_CONNECTIONS_PROFILE),
  revision: z.number().int().min(0).max(MAX_SAFE),
  connections: z.tuple([ProviderConnectionSchema]),
}).strict().superRefine((value, ctx) => {
  if (value.connections[0].revision > value.revision) {
    ctx.addIssue({ code: "custom", message: "connection_revision_ahead", path: ["connections", 0, "revision"] });
  }
});

export const ProviderConnectionConnectRequestSchema = z.object({
  profile: z.literal(PROVIDER_CONNECTIONS_PROFILE),
  requestId: uuid,
  provider,
  credential: z.object({
    kind: z.literal("api_key"),
    value: z.string().check(utf16Min(PROVIDER_KEY_MIN_LENGTH)).check(utf16Max(PROVIDER_KEY_MAX_LENGTH))
      .refine(value => !/[\u0000-\u001f\u007f]/u.test(value), "control characters are refused"),
  }).strict(),
}).strict();

export const ProviderConnectionDisconnectRequestSchema = z.object({
  profile: z.literal(PROVIDER_CONNECTIONS_PROFILE),
  requestId: uuid,
  provider,
  expectedRevision: z.number().int().min(0).max(MAX_SAFE),
}).strict();

const toolName = /^[A-Za-z0-9_-]{1,64}$/u;
const providerToolCall = z.object({
  id: z.string().min(1).check(utf16Max(200)),
  type: z.literal("function"),
  function: z.object({ name: z.string().regex(toolName), arguments: z.string().check(utf16Max(200_000)) }).strict(),
}).strict();
const chatMessage = z.object({
  role: z.enum(["system", "user", "assistant", "tool"]),
  content: z.string().check(utf16Max(200_000)),
  name: z.string().regex(toolName).optional(),
  tool_calls: z.array(providerToolCall).min(1).max(64).optional(),
  tool_call_id: z.string().min(1).check(utf16Max(200)).optional(),
}).strict().superRefine((value, ctx) => {
  if (value.role === "tool" && (value.tool_call_id === undefined || value.tool_calls !== undefined)) {
    ctx.addIssue({ code: "custom", message: "tool message shape", path: ["role"] });
  }
  if (value.role !== "tool" && value.tool_call_id !== undefined) {
    ctx.addIssue({ code: "custom", message: "tool_call_id outside a tool message", path: ["tool_call_id"] });
  }
});

export const SubscriptionChatRequestSchema = z.object({
  model: modelId,
  messages: z.array(chatMessage).min(1).max(64),
  tools: z.array(z.object({
    type: z.literal("function"),
    function: z.object({
      name: z.string().regex(toolName), description: z.string().optional(),
      parameters: z.record(z.string(), z.unknown()), strict: z.boolean().optional(),
    }).strict(),
  }).strict()).max(64).optional(),
  tool_choice: z.union([z.enum(["none", "auto", "required"]),
    z.object({ type: z.literal("function"), function: z.object({ name: z.string().regex(toolName) }).strict() }).strict(),
  ]).optional(),
  temperature: z.number().min(0).max(2).optional(),
  top_p: z.number().min(0).max(1).optional(),
  max_tokens: z.number().int().min(1).max(16_384).optional(),
  stop: z.union([z.string().check(utf16Max(200)), z.array(z.string().check(utf16Max(200))).max(4)]).optional(),
  stream: z.literal(false).optional(),
  reasoning_effort: z.enum(["low", "medium", "high", "max"]).optional(),
  thinking: z.object({ type: z.enum(["enabled", "disabled"]) }).strict().optional(),
}).strict();

export const SubscriptionChatResponseSchema = z.object({
  id: z.string().min(1).check(utf16Max(200)),
  object: z.literal("chat.completion"),
  created: z.number().int().min(0).max(MAX_SAFE),
  model: modelId,
  choices: z.array(z.object({
    index: z.number().int().min(0).max(64),
    finish_reason: z.string().min(1).check(utf16Max(40)),
    message: z.object({
      role: z.literal("assistant"),
      content: z.string().check(utf16Max(400_000)),
      tool_calls: z.array(providerToolCall).max(64).optional(),
    }).strict(),
  }).strict()).min(1).max(16),
  usage: z.object({
    prompt_tokens: z.number().int().min(0).max(MAX_SAFE),
    completion_tokens: z.number().int().min(0).max(MAX_SAFE),
    total_tokens: z.number().int().min(0).max(MAX_SAFE),
  }).strict(),
}).strict();

export type ProviderModelDescriptor = z.infer<typeof ProviderModelDescriptorSchema>;
export type ProviderConnection = z.infer<typeof ProviderConnectionSchema>;
export type ProviderConnectionsStatus = z.infer<typeof ProviderConnectionsStatusSchema>;
export type ProviderConnectionConnectRequest = z.infer<typeof ProviderConnectionConnectRequestSchema>;
export type ProviderConnectionDisconnectRequest = z.infer<typeof ProviderConnectionDisconnectRequestSchema>;
export type SubscriptionChatRequest = z.infer<typeof SubscriptionChatRequestSchema>;
export type SubscriptionChatResponse = z.infer<typeof SubscriptionChatResponseSchema>;
