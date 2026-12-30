import { z } from "zod";
import { canonicalJson } from "./canonical-json.js";

export { canonicalJson };

const uuidSchema = z.uuid();
const dateTimeSchema = z.iso.datetime({ offset: true });
const dateSchema = z.iso.date();

// Keep Zod's native length descriptors for getters, JSON Schema and error
// formatting. Override only the runtime check on these protocol-local instances.
function utf16Min(minimum: number) {
  const check = z.minLength(minimum);
  check._zod.check = ({ value, issues }) => {
    if (typeof value === "string" && value.length < minimum) {
      issues.push({ code: "too_small", origin: "string", minimum, inclusive: true, input: value, inst: check, continue: true });
    }
  };
  return check;
}

function utf16Max(maximum: number) {
  const check = z.maxLength(maximum);
  check._zod.check = ({ value, issues }) => {
    if (typeof value === "string" && value.length > maximum) {
      issues.push({ code: "too_big", origin: "string", maximum, inclusive: true, input: value, inst: check, continue: true });
    }
  };
  return check;
}

export const ResourcePresentationIntentSchema = z.object({ intent: z.literal("open") }).strict();

// Count the trimmed wire value before URL validation removes interior tabs.
const httpUrlSchema = z.string().trim().check(utf16Max(4_096)).url().refine((value) => {
  const url = new URL(value);
  return (url.protocol === "https:" || url.protocol === "http:")
    && url.username === ""
    && url.password === "";
}, "URL must use HTTP(S) without embedded credentials");

export const CapabilityNameSchema = z.string()
  .check(utf16Min(3), utf16Max(100))
  .regex(/^[a-z][a-z0-9]*(?:\.[a-z][a-z0-9]*)+$/, "capabilities must be namespaced lowercase identifiers");

export const NegotiatedCapabilitiesSchema = z.object({
  version: z.literal(1),
  enabled: z.array(CapabilityNameSchema).max(32),
}).strict().superRefine((value, context) => {
  if (new Set(value.enabled).size !== value.enabled.length) {
    context.addIssue({ code: "custom", path: ["enabled"], message: "enabled capabilities must be unique" });
  }
});

export const MemoryCategorySchema = z.enum([
  "career",
  "life_event",
  "preference",
  "relationship",
  "concern",
  "fact",
  "health",
  "spiritual",
]);
export const MemorySensitivitySchema = z.enum(["normal", "sensitive"]);
export const MemorySourceKindSchema = z.enum(["inferred", "user_stated"]);
export const SharedMemoryEntrySchema = z.object({
  entry_id: uuidSchema,
  content: z.string().min(1).check(utf16Max(2_000)),
  category: MemoryCategorySchema,
  sensitivity: MemorySensitivitySchema,
  source: z.object({
    specialist: z.string().min(1).check(utf16Max(63)),
    kind: MemorySourceKindSchema,
    date: dateSchema,
  }).strict(),
  grant_version: z.number().int().positive(),
}).strict();
export const HandoffPreambleSchema = z.object({
  introduction_id: uuidSchema,
  from_specialist: z.string().min(1).check(utf16Max(63)),
  reason: z.string().min(1).check(utf16Max(500)),
  context_summary: z.string().min(1).check(utf16Max(2_000)),
}).strict();

export const AttachmentSchema = z.object({
  kind: z.enum(["image", "file"]),
  url: httpUrlSchema,
  mime: z.string().min(1).check(utf16Max(255)),
}).strict();

export const TurnMemoryCategorySchema = z.enum([
  "life_event",
  "relationship",
  "concern",
  "health",
]);
export const TurnMemoryEntrySchema = SharedMemoryEntrySchema.extend({
  category: TurnMemoryCategorySchema,
}).strict().superRefine((value, context) => {
  if ((value.category === "health" || value.category === "concern") && value.sensitivity !== "sensitive") {
    context.addIssue({
      code: "custom",
      path: ["sensitivity"],
      message: `${value.category} memory must be server-classified sensitive`,
    });
  }
});
const suppliedMemoryEntriesSchema = z.array(TurnMemoryEntrySchema).min(1).max(8)
  .superRefine((entries, context) => {
    const entryIds = entries.map((entry) => entry.entry_id);
    if (new Set(entryIds).size !== entryIds.length) {
      context.addIssue({ code: "custom", message: "supplied memory entry IDs must be unique" });
    }
    if (new TextEncoder().encode(canonicalJson(entries)).byteLength > 16_384) {
      context.addIssue({ code: "custom", message: "supplied memory entries exceed 16 KiB canonical bytes" });
    }
  });
export const ProviderMemoryEnvelopeSchema = z.discriminatedUnion("state", [
  z.object({
    state: z.literal("supplied"),
    context_id: uuidSchema,
    entries: suppliedMemoryEntriesSchema,
  }).strict(),
  z.object({
    state: z.literal("not_supplied"),
    context_id: uuidSchema,
    entries: z.tuple([]),
  }).strict(),
]);
export const TurnSubjectSchema = z.object({
  subject_id: z.string().check(utf16Min(11), utf16Max(131))
    .regex(/^ps_[A-Za-z0-9_-]{8,128}$/u, "subject_id must be an opaque pairwise subject"),
  installation_id: uuidSchema,
  locale: z.string().check(utf16Min(2), utf16Max(35)),
  display_name: z.string().min(1).check(utf16Max(200)),
}).strict();

export const TurnMemoryRequestSchema = z.object({
  profile: z.literal("atum.turn-memory/1"),
  turn_id: uuidSchema,
  conversation_id: uuidSchema,
  subject: TurnSubjectSchema,
  message: z.object({
    text: z.string().min(1).check(utf16Max(20_000)),
    attachments: z.array(AttachmentSchema).max(10).default([]),
  }).strict(),
  context: z.object({
    channel: z.literal("atum"),
    client: z.enum(["web", "desktop", "mobile"]),
    capabilities: NegotiatedCapabilitiesSchema.default({ version: 1, enabled: [] }),
    memory: ProviderMemoryEnvelopeSchema,
    handoff: HandoffPreambleSchema.nullable().default(null),
  }).strict(),
}).strict();

/**
 * `atum.turn-memory/2` keeps the v1 envelope shape and identifies how the
 * pairwise subject was established.
 */
export const TurnMemoryV2SubjectSchema = z.discriminatedUnion("authority", [
  TurnSubjectSchema.extend({
    authority: z.literal("guest"),
  }).strict(),
  TurnSubjectSchema.extend({
    authority: z.literal("linked"),
    link_epoch: z.number().int().min(1).max(2_147_483_647),
  }).strict(),
]);
export const TurnMemoryV2RequestSchema = z.object({
  profile: z.literal("atum.turn-memory/2"),
  turn_id: uuidSchema,
  conversation_id: uuidSchema,
  subject: TurnMemoryV2SubjectSchema,
  message: z.object({
    text: z.string().min(1).check(utf16Max(20_000)),
    attachments: z.array(AttachmentSchema).max(10).default([]),
  }).strict(),
  context: z.object({
    channel: z.literal("atum"),
    client: z.enum(["web", "desktop", "mobile"]),
    capabilities: NegotiatedCapabilitiesSchema.default({ version: 1, enabled: [] }),
    memory: ProviderMemoryEnvelopeSchema,
    handoff: HandoffPreambleSchema.nullable().default(null),
  }).strict(),
}).strict();

export const TurnRequestSchema = z.object({
  protocol: z.literal(0),
  turn_id: uuidSchema,
  conversation_id: uuidSchema,
  user: z.object({
    id: uuidSchema,
    locale: z.string().check(utf16Min(2), utf16Max(35)),
    display_name: z.string().min(1).check(utf16Max(200)),
  }).strict(),
  message: z.object({
    text: z.string().min(1).check(utf16Max(20_000)),
    attachments: z.array(AttachmentSchema).max(10).default([]),
  }).strict(),
  context: z.object({
    channel: z.literal("atum"),
    client: z.enum(["web", "desktop", "mobile"]),
    capabilities: NegotiatedCapabilitiesSchema.default({ version: 1, enabled: [] }),
    memory_context_id: uuidSchema.nullable().default(null),
    shared_memory: z.array(SharedMemoryEntrySchema).max(50).default([]),
    handoff: HandoffPreambleSchema.nullable().default(null),
  }).strict(),
}).strict();

export const DeltaEventPayloadSchema = z.object({ text: z.string() });
export const MessageCompleteEventPayloadSchema = z.object({
  message_id: z.string().min(1),
  text: z.string(),
});
export const ArtifactStatusSchema = z.enum(["generating", "ready"]);
export const ResourceViewKindSchema = z.enum(["interactive_view", "document", "image", "file"]);
const LegacyArtifactEmbedKindSchema = z.enum(["chart", "reading"]);
export const ArtifactEmbedSchema = z.object({
  url: httpUrlSchema,
  kind: z.union([ResourceViewKindSchema, LegacyArtifactEmbedKindSchema]),
  expires_at: dateTimeSchema,
}).strict().transform((embed) => ({
  ...embed,
  // Normalize legacy protocol-v0 kinds to the current resource vocabulary.
  kind: LegacyArtifactEmbedKindSchema.safeParse(embed.kind).success
    ? "interactive_view" as const
    : embed.kind,
}));
export const ArtifactEventPayloadSchema = z.object({
  artifact_id: z.string().min(1),
  type: z.string().min(1),
  title: z.string().min(1),
  url: httpUrlSchema,
  status: ArtifactStatusSchema,
  accent: z.string().min(1).optional(),
  embed: ArtifactEmbedSchema.optional(),
  presentation: ResourcePresentationIntentSchema.optional(),
});
export const IntroductionOfferEventPayloadSchema = z.object({
  target: z.string().min(1),
  reason: z.string().min(1),
  context_summary: z.string().min(1),
});
export const actionPresentationTextSchema = (maximum: number) => z.string()
  .trim()
  .min(1).check(utf16Max(maximum))
  .refine((value) => !/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Cs}\p{Co}\u1160\u3164\uffa0]/u.test(value),
    "action presentation text cannot contain control or invisible direction characters")
  .refine((value) => !/<\/?[a-z][^>]*>|\]\(/iu.test(value), "action presentation text cannot contain HTML or Markdown links")
  .refine((value) => !/\b(?:https?|javascript|mailto|data|file):|\bwww\.|\b(?:[a-z0-9-]+\.)+[a-z]{2,63}\/\S*/iu.test(value),
    "action presentation text cannot contain URLs");
export const ActionClassSchema = z.string()
  .check(utf16Min(3), utf16Max(100))
  .regex(/^[a-z][a-z0-9]*(?:\.[a-z][a-z0-9]*)+$/, "action classes must be namespaced lowercase identifiers");
export const ActionDetailSchema = z.object({
  label: actionPresentationTextSchema(40),
  value: actionPresentationTextSchema(200),
}).strict();
export const ActionBlastDomainSchema = z.enum(["self", "platform", "outbound", "machine"]);
export const ActionRiskDeclarationSchema = z.object({
  domain: ActionBlastDomainSchema,
  reversible: z.boolean(),
  cancellable: z.boolean(),
}).strict();
const dangerousParamKeys = new Set(["__proto__", "constructor", "prototype"]);
const loneSurrogatePattern = /[\uD800-\uDFFF]/u;

function hasLoneSurrogate(value: string): boolean {
  return loneSurrogatePattern.test(value);
}

function isPlainJsonObject(value: unknown): value is Record<string, unknown> {
  if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
  const prototype = Object.getPrototypeOf(value);
  return prototype === Object.prototype || prototype === null;
}
export function isJsonValue(value: unknown): boolean {
  return isBoundedJsonValue(value, 0);
}

function isBoundedJsonValue(value: unknown, depth: number): boolean {
  if (depth > 32) return false;
  if (value === null || typeof value === "boolean") return true;
  if (typeof value === "string") return !hasLoneSurrogate(value);
  if (typeof value === "number") return Number.isFinite(value);
  if (Array.isArray(value)) return value.every((nested) => isBoundedJsonValue(nested, depth + 1));
  if (isPlainJsonObject(value)) {
    return Object.entries(value).every(([key, nested]) =>
      key.length >= 1
      && key.length <= 100
      && !dangerousParamKeys.has(key)
      && !hasLoneSurrogate(key)
      && isBoundedJsonValue(nested, depth + 1));
  }
  return false;
}
export const ActionParamsSchema = z.custom<Record<string, unknown>>(isPlainJsonObject, {
  message: "action params must be a JSON object",
})
  .superRefine((value, context) => {
    let serialized: string;
    try {
      serialized = JSON.stringify(value);
    } catch {
      context.addIssue({ code: "custom", message: "action params must be JSON serializable" });
      return;
    }
    if (serialized.length > 32_768) {
      context.addIssue({ code: "custom", message: "action params must serialize to at most 32768 characters" });
      return;
    }
    if (!isJsonValue(value)) {
      context.addIssue({ code: "custom", message: "action params must contain bounded plain JSON values and safe keys" });
    }
  })
  // Downstream execution receives a detached parsed value, never the caller's
  // mutable object or a prototype-bearing instance.
  .transform((value) => JSON.parse(JSON.stringify(value)) as Record<string, unknown>);
export const ActionProposalSchema = z.object({
  action_id: z.string().trim().min(1).check(utf16Max(200)),
  kind: ActionClassSchema,
  summary: actionPresentationTextSchema(200),
  details: z.array(ActionDetailSchema).max(6),
  params: ActionParamsSchema,
  risk: ActionRiskDeclarationSchema,
  expires_at: dateTimeSchema,
}).strict();
export const ActionRequestEventPayloadSchema = z.object({
  action_id: z.string().min(1),
  // Protocol-v0 accepted unnamespaced kinds. New providers use
  // ActionProposalSchema, while this event parser remains rollout-compatible.
  kind: z.string().min(1),
  summary: z.string().min(1),
  params: z.record(z.string(), z.unknown()),
  details: z.array(ActionDetailSchema).max(6).optional(),
  risk: ActionRiskDeclarationSchema.optional(),
  expires_at: dateTimeSchema.optional(),
}).passthrough().superRefine((value, context) => {
  const usesProposalContract = value.details !== undefined || value.risk !== undefined || value.expires_at !== undefined;
  if (!usesProposalContract) return;
  const proposal = ActionProposalSchema.safeParse(value);
  if (!proposal.success) {
    for (const issue of proposal.error.issues) {
      context.addIssue({ code: "custom", path: issue.path, message: issue.message });
    }
  }
}).transform((value) => ({
  action_id: value.action_id,
  kind: value.kind,
  summary: value.summary,
  params: value.params,
  ...(value.details === undefined ? {} : { details: value.details }),
  ...(value.risk === undefined ? {} : { risk: value.risk }),
  ...(value.expires_at === undefined ? {} : { expires_at: value.expires_at }),
}));
export const ProgressStateSchema = z.enum(["running", "done", "failed"]);
export const ProgressEventPayloadSchema = z.object({
  label: z.string().min(1),
  detail: z.string().min(1).optional(),
  state: ProgressStateSchema,
  progress_id: z.string().min(1),
});
export const TypingEventPayloadSchema = z.object({});
export const IntakeRequiredEventPayloadSchema = z.object({});
export const ErrorEventPayloadSchema = z.object({
  code: z.string().min(1),
  message: z.string().min(1),
  retryable: z.boolean(),
});

export const SpecialistEventSchema = z.discriminatedUnion("event", [
  z.object({ event: z.literal("delta"), data: DeltaEventPayloadSchema }),
  z.object({ event: z.literal("message.complete"), data: MessageCompleteEventPayloadSchema }),
  z.object({ event: z.literal("artifact"), data: ArtifactEventPayloadSchema }),
  z.object({ event: z.literal("introduction.offer"), data: IntroductionOfferEventPayloadSchema }),
  z.object({ event: z.literal("action.request"), data: ActionRequestEventPayloadSchema }),
  z.object({ event: z.literal("progress"), data: ProgressEventPayloadSchema }),
  z.object({ event: z.literal("typing"), data: TypingEventPayloadSchema }),
  z.object({ event: z.literal("intake_required"), data: IntakeRequiredEventPayloadSchema }),
  z.object({ event: z.literal("error"), data: ErrorEventPayloadSchema }),
]);

export type Attachment = z.infer<typeof AttachmentSchema>;
export type NegotiatedCapabilities = z.infer<typeof NegotiatedCapabilitiesSchema>;
export type SharedMemoryEntry = z.infer<typeof SharedMemoryEntrySchema>;
export type HandoffPreamble = z.infer<typeof HandoffPreambleSchema>;
export type TurnRequest = z.infer<typeof TurnRequestSchema>;
export type TurnMemoryCategory = z.infer<typeof TurnMemoryCategorySchema>;
export type TurnMemoryEntry = z.infer<typeof TurnMemoryEntrySchema>;
export type ProviderMemoryEnvelope = z.infer<typeof ProviderMemoryEnvelopeSchema>;
export type TurnSubject = z.infer<typeof TurnSubjectSchema>;
export type TurnMemoryRequest = z.infer<typeof TurnMemoryRequestSchema>;
export type TurnMemoryV2Subject = z.infer<typeof TurnMemoryV2SubjectSchema>;
export type TurnMemoryV2Request = z.infer<typeof TurnMemoryV2RequestSchema>;
export type DeltaEventPayload = z.infer<typeof DeltaEventPayloadSchema>;
export type MessageCompleteEventPayload = z.infer<typeof MessageCompleteEventPayloadSchema>;
export type ArtifactEventPayload = z.infer<typeof ArtifactEventPayloadSchema>;
export type ArtifactEmbed = z.infer<typeof ArtifactEmbedSchema>;
export type ResourceViewKind = z.infer<typeof ResourceViewKindSchema>;
export type ResourcePresentationIntent = z.infer<typeof ResourcePresentationIntentSchema>;
export type IntroductionOfferEventPayload = z.infer<typeof IntroductionOfferEventPayloadSchema>;
export type ActionClass = z.infer<typeof ActionClassSchema>;
export type ActionDetail = z.infer<typeof ActionDetailSchema>;
export type ActionBlastDomain = z.infer<typeof ActionBlastDomainSchema>;
export type ActionRiskDeclaration = z.infer<typeof ActionRiskDeclarationSchema>;
export type ActionParams = z.infer<typeof ActionParamsSchema>;
export type ActionRequestEventPayload = z.infer<typeof ActionRequestEventPayloadSchema>;
export type ActionProposal = z.infer<typeof ActionProposalSchema>;
export type ProgressState = z.infer<typeof ProgressStateSchema>;
export type ProgressEventPayload = z.infer<typeof ProgressEventPayloadSchema>;
export type TypingEventPayload = z.infer<typeof TypingEventPayloadSchema>;
export type IntakeRequiredEventPayload = z.infer<typeof IntakeRequiredEventPayloadSchema>;
export type ErrorEventPayload = z.infer<typeof ErrorEventPayloadSchema>;
export type SpecialistEvent = z.infer<typeof SpecialistEventSchema>;
export type MemoryCategory = z.infer<typeof MemoryCategorySchema>;
export type MemorySensitivity = z.infer<typeof MemorySensitivitySchema>;

export function parseSpecialistEvent(input: string): SpecialistEvent {
  let eventName: string | undefined;
  const dataLines: string[] = [];

  for (const line of input.replaceAll("\r\n", "\n").split("\n")) {
    if (line.startsWith("event:")) {
      eventName = line.slice("event:".length).trimStart();
    } else if (line.startsWith("data:")) {
      dataLines.push(line.slice("data:".length).trimStart());
    }
  }

  if (!eventName || dataLines.length === 0) {
    throw new Error("Specialist SSE event must contain event and data fields");
  }

  let data: unknown;
  try {
    data = JSON.parse(dataLines.join("\n"));
  } catch (error) {
    throw new Error("Specialist SSE event contains invalid JSON data", { cause: error });
  }

  return SpecialistEventSchema.parse({ event: eventName, data });
}

export function serializeSpecialistEvent(event: SpecialistEvent): string {
  const parsed = SpecialistEventSchema.parse(event);
  return `event: ${parsed.event}\ndata: ${JSON.stringify(parsed.data)}\n\n`;
}
