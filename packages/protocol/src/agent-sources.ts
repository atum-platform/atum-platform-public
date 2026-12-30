import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

/** Frozen by `spec/agent-sources/v1`. */
export const AGENT_SOURCES_PROFILE = "atum.agent-sources/1" as const;
export const FOLLOWUP_SWEEP_EVIDENCE_PROFILE_V2 = "atum.followup-sweep-evidence/2" as const;

export const AGENT_SOURCE_LIMITS = Object.freeze({
  sources: 64,
  sourceIdCharacters: 160,
  cursorBytes: 2_048,
  cursorMapBytes: 65_536,
  descriptorBytes: 65_536,
  tagsPerList: 16,
  tagBytes: 64,
  completeRouteBytes: 262_144,
} as const);

const textEncoder = new TextEncoder();
const safeInteger = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positiveSafeInteger = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const sha256 = z.string().regex(/^[0-9a-f]{64}$/u);
const prototypeReservedKeys = new Set(["__proto__", "constructor", "prototype"]);

function jsonBytes(value: unknown): number {
  return textEncoder.encode(JSON.stringify(value)).byteLength;
}

function isSortedUnique(values: string[]): boolean {
  return values.every((value, index) => index === 0 || values[index - 1]! < value);
}

function sameBinding(left: AgentSourceCursorBinding, right: AgentSourceCursorBinding): boolean {
  return left.connectionRef === right.connectionRef
    && left.scopeRef === right.scopeRef
    && left.descriptorRevision === right.descriptorRevision
    && left.authorityRevision === right.authorityRevision;
}

export const AgentSourceIdSchema = z.string()
  .min(1)
  .check(utf16Max(AGENT_SOURCE_LIMITS.sourceIdCharacters))
  .regex(/^[a-z0-9][a-z0-9._:-]*$/u)
  .refine(value => !prototypeReservedKeys.has(value), "source ID is prototype-reserved");
export type AgentSourceId = z.infer<typeof AgentSourceIdSchema>;

export const AgentSourceKindSchema = z.string()
  .min(1)
  .check(utf16Max(AGENT_SOURCE_LIMITS.sourceIdCharacters))
  .regex(/^[a-z0-9][a-z0-9._:-]*$/u);

export const AgentSourceReferenceSchema = z.string()
  .min(1)
  .check(utf16Max(256))
  .regex(/^[A-Za-z0-9][A-Za-z0-9._:/-]*$/u);

export const AgentSourceOperationRefSchema = z.string()
  .min(1)
  .check(utf16Max(256))
  .regex(/^[A-Za-z0-9][A-Za-z0-9._:/-]*$/u);

export const AgentSourceTagSchema = z.string()
  .min(1)
  .check(utf16Max(AGENT_SOURCE_LIMITS.tagBytes))
  .regex(/^[a-z0-9][a-z0-9._:-]*$/u);

export const AgentSourceTagListSchema = z.array(AgentSourceTagSchema)
  .max(AGENT_SOURCE_LIMITS.tagsPerList)
  .refine(values => isSortedUnique(values), "source tags must be sorted and unique");
export type AgentSourceTagList = z.infer<typeof AgentSourceTagListSchema>;

export const AgentSourceReadCapabilitySchema = z.object({
  operationRef: AgentSourceOperationRefSchema,
  backgroundSafe: z.boolean(),
}).strict();

export const AgentSourceScanRecipeSchema = z.object({
  operationRef: AgentSourceOperationRefSchema,
  cursorSemantics: z.string().min(1).check(utf16Max(64)).regex(/^[a-z0-9][a-z0-9._:-]*$/u),
}).strict();

export const AgentSourceDescriptorSchema = z.object({
  id: AgentSourceIdSchema,
  kind: AgentSourceKindSchema,
  connectionRef: AgentSourceReferenceSchema,
  optOutGate: z.string().min(1).check(utf16Max(64)).regex(/^[a-z][a-z0-9_]*$/u).nullable(),
  revision: positiveSafeInteger,
  scopeRef: AgentSourceReferenceSchema,
  readCapabilities: z.array(AgentSourceReadCapabilitySchema).min(1).max(32),
  scan: AgentSourceScanRecipeSchema.nullable(),
  provenanceTags: AgentSourceTagListSchema,
  policyTags: AgentSourceTagListSchema,
}).strict().superRefine((value, context) => {
  const operationRefs = value.readCapabilities.map(capability => capability.operationRef);
  if (new Set(operationRefs).size !== operationRefs.length) {
    context.addIssue({ code: "custom", path: ["readCapabilities"], message: "read capabilities must be unique" });
  }
  if (value.scan !== null && !operationRefs.includes(value.scan.operationRef)) {
    context.addIssue({ code: "custom", path: ["scan", "operationRef"], message: "scan operation must be readable" });
  }
});
export type AgentSourceDescriptor = z.infer<typeof AgentSourceDescriptorSchema>;

const descriptorListSchema = z.array(AgentSourceDescriptorSchema)
  .max(AGENT_SOURCE_LIMITS.sources)
  .superRefine((descriptors, context) => {
    if (!isSortedUnique(descriptors.map(descriptor => descriptor.id))) {
      context.addIssue({ code: "custom", message: "source descriptors must be sorted by unique ID" });
    }
    if (jsonBytes(descriptors) > AGENT_SOURCE_LIMITS.descriptorBytes) {
      context.addIssue({ code: "custom", message: "source descriptors exceed 64 KiB" });
    }
  });

export const AgentSourceIntegrationRegistrationSchema = z.object({
  profile: z.literal(AGENT_SOURCES_PROFILE),
  integrationRef: AgentSourceReferenceSchema,
  integrationRevision: positiveSafeInteger,
  sources: descriptorListSchema,
}).strict();
export type AgentSourceIntegrationRegistration = z.infer<typeof AgentSourceIntegrationRegistrationSchema>;

export const AgentSourceCursorSchema = z.string()
  .min(1)
  .check(utf16Max(AGENT_SOURCE_LIMITS.cursorBytes))
  .regex(/^[ -~]+$/u);

export const AgentSourceCursorsSchema = z.record(AgentSourceIdSchema, AgentSourceCursorSchema)
  .superRefine((value, context) => {
    if (Object.keys(value).length > AGENT_SOURCE_LIMITS.sources) {
      context.addIssue({ code: "custom", message: "source cursor map exceeds 64 entries" });
    }
    if (jsonBytes(value) > AGENT_SOURCE_LIMITS.cursorMapBytes) {
      context.addIssue({ code: "custom", message: "source cursor map exceeds 64 KiB" });
    }
  });
export type AgentSourceCursors = z.infer<typeof AgentSourceCursorsSchema>;

export function applyAgentSourceCursorDeltas(
  current: AgentSourceCursors,
  deltas: AgentSourceCursors,
): AgentSourceCursors {
  return AgentSourceCursorsSchema.parse({ ...current, ...deltas });
}

export const AgentSourceCursorBindingSchema = z.object({
  connectionRef: AgentSourceReferenceSchema,
  scopeRef: AgentSourceReferenceSchema,
  descriptorRevision: positiveSafeInteger,
  authorityRevision: positiveSafeInteger,
}).strict();
export type AgentSourceCursorBinding = z.infer<typeof AgentSourceCursorBindingSchema>;

export const AgentSourceCursorBindingsSchema = z.record(AgentSourceIdSchema, AgentSourceCursorBindingSchema)
  .superRefine((value, context) => {
    if (Object.keys(value).length > AGENT_SOURCE_LIMITS.sources) {
      context.addIssue({ code: "custom", message: "source binding map exceeds 64 entries" });
    }
  });
export type AgentSourceCursorBindings = z.infer<typeof AgentSourceCursorBindingsSchema>;

export const AgentSourceCursorBindingDecisionSchema = z.object({
  profile: z.literal(AGENT_SOURCES_PROFILE),
  sourceId: AgentSourceIdSchema,
  storedCursor: AgentSourceCursorSchema,
  storedBinding: AgentSourceCursorBindingSchema,
  currentBinding: AgentSourceCursorBindingSchema,
  decision: z.enum(["reuse", "reset"]),
}).strict().superRefine((value, context) => {
  const expected = sameBinding(value.storedBinding, value.currentBinding) ? "reuse" : "reset";
  if (value.decision !== expected) {
    context.addIssue({ code: "custom", path: ["decision"], message: "cursor reuse requires the exact current binding" });
  }
});
export type AgentSourceCursorBindingDecision = z.infer<typeof AgentSourceCursorBindingDecisionSchema>;

export function decideAgentSourceCursorBinding(
  sourceId: AgentSourceId,
  storedCursor: string,
  storedBinding: AgentSourceCursorBinding,
  currentBinding: AgentSourceCursorBinding,
): AgentSourceCursorBindingDecision {
  return AgentSourceCursorBindingDecisionSchema.parse({
    profile: AGENT_SOURCES_PROFILE,
    sourceId,
    storedCursor,
    storedBinding,
    currentBinding,
    decision: sameBinding(storedBinding, currentBinding) ? "reuse" : "reset",
  });
}

export const AgentSourceAvailabilitySchema = z.enum([
  "available", "not_configured", "not_authorized", "unavailable",
]);
export const AgentSourceBackgroundEligibilitySchema = z.enum([
  "eligible", "no_scan_recipe", "operation_not_background_safe", "operation_unresolved", "policy_unsupported",
]);

export const AgentSourceAccessEntrySchema = z.object({
  descriptor: AgentSourceDescriptorSchema,
  availability: AgentSourceAvailabilitySchema,
  backgroundEligibility: AgentSourceBackgroundEligibilitySchema,
  binding: AgentSourceCursorBindingSchema.nullable(),
}).strict().superRefine((value, context) => {
  if ((value.availability === "available") !== (value.binding !== null)) {
    context.addIssue({ code: "custom", path: ["binding"], message: "only available sources have a live binding" });
  }
  if (value.backgroundEligibility === "eligible") {
    const scanOperation = value.descriptor.scan?.operationRef;
    const capability = value.descriptor.readCapabilities.find(item => item.operationRef === scanOperation);
    if (value.availability !== "available" || scanOperation === undefined || capability?.backgroundSafe !== true) {
      context.addIssue({ code: "custom", path: ["backgroundEligibility"], message: "background eligibility requires a live background-safe scan" });
    }
  }
});

export const AgentSourceAccessSnapshotSchema = z.object({
  profile: z.literal(AGENT_SOURCES_PROFILE),
  snapshotRevision: positiveSafeInteger,
  snapshotDigest: sha256,
  generatedAt: safeInteger,
  sources: z.array(AgentSourceAccessEntrySchema).max(AGENT_SOURCE_LIMITS.sources),
}).strict().superRefine((value, context) => {
  const ids = value.sources.map(source => source.descriptor.id);
  if (!isSortedUnique(ids)) {
    context.addIssue({ code: "custom", path: ["sources"], message: "access sources must be sorted by unique ID" });
  }
  if (jsonBytes(value.sources.map(source => source.descriptor)) > AGENT_SOURCE_LIMITS.descriptorBytes) {
    context.addIssue({ code: "custom", path: ["sources"], message: "source descriptors exceed 64 KiB" });
  }
});
export type AgentSourceAccessSnapshot = z.infer<typeof AgentSourceAccessSnapshotSchema>;

export const AgentSourceAdmissionSchema = z.object({
  descriptor: AgentSourceDescriptorSchema,
  binding: AgentSourceCursorBindingSchema,
}).strict().superRefine((value, context) => {
  const scanOperation = value.descriptor.scan?.operationRef;
  const capability = value.descriptor.readCapabilities.find(item => item.operationRef === scanOperation);
  if (scanOperation === undefined || capability?.backgroundSafe !== true) {
    context.addIssue({ code: "custom", path: ["descriptor", "scan"], message: "admission requires a background-safe scan" });
  }
  if (value.binding.connectionRef !== value.descriptor.connectionRef
    || value.binding.scopeRef !== value.descriptor.scopeRef
    || value.binding.descriptorRevision !== value.descriptor.revision) {
    context.addIssue({ code: "custom", path: ["binding"], message: "admission binding must match the descriptor" });
  }
});

export const AgentSourceAdmissionSnapshotSchema = z.object({
  profile: z.literal(AGENT_SOURCES_PROFILE),
  snapshotRevision: positiveSafeInteger,
  snapshotDigest: sha256,
  sources: z.array(AgentSourceAdmissionSchema).max(AGENT_SOURCE_LIMITS.sources),
}).strict().superRefine((value, context) => {
  const ids = value.sources.map(source => source.descriptor.id);
  if (!isSortedUnique(ids)) {
    context.addIssue({ code: "custom", path: ["sources"], message: "admitted sources must be sorted by unique ID" });
  }
  if (jsonBytes(value.sources.map(source => source.descriptor)) > AGENT_SOURCE_LIMITS.descriptorBytes) {
    context.addIssue({ code: "custom", path: ["sources"], message: "admitted descriptors exceed 64 KiB" });
  }
});
export type AgentSourceAdmissionSnapshot = z.infer<typeof AgentSourceAdmissionSnapshotSchema>;

const completeRouteSchema = <T extends z.ZodType>(schema: T): T => schema.superRefine((value, context) => {
  if (jsonBytes(value) > AGENT_SOURCE_LIMITS.completeRouteBytes) {
    context.addIssue({ code: "custom", message: "agent-source route body exceeds 256 KiB" });
  }
}) as T;

export const AgentSourceReadRequestSchema = completeRouteSchema(z.object({
  profile: z.literal(AGENT_SOURCES_PROFILE),
  requestId: uuid,
  sourceId: AgentSourceIdSchema,
  operationRef: AgentSourceOperationRefSchema,
  mode: z.enum(["interactive", "background"]),
  binding: AgentSourceCursorBindingSchema,
  cursor: AgentSourceCursorSchema.optional(),
}).strict());
export type AgentSourceReadRequest = z.infer<typeof AgentSourceReadRequestSchema>;

const evidenceId = z.string().check(utf16Min(6)).check(utf16Max(256)).regex(/^src:[A-Za-z0-9_-]+$/u);
export const FollowupSweepEvidenceV2Schema = z.object({
  profile: z.literal(FOLLOWUP_SWEEP_EVIDENCE_PROFILE_V2),
  evidenceId,
  sourceId: AgentSourceIdSchema,
  observedAt: safeInteger,
  objectRef: z.string().min(1).check(utf16Max(512)).regex(/^[ -~]+$/u),
  anchor: z.string().min(1).check(utf16Max(512)).regex(/^[ -~]+$/u),
  dueAt: safeInteger.nullable(),
  content: z.string().min(1).check(utf16Max(8_000)),
  provenanceTags: AgentSourceTagListSchema,
  policyTags: AgentSourceTagListSchema,
}).strict();
export type FollowupSweepEvidenceV2 = z.infer<typeof FollowupSweepEvidenceV2Schema>;

const readResultCommon = {
  profile: z.literal(AGENT_SOURCES_PROFILE),
  requestId: uuid,
  sourceId: AgentSourceIdSchema,
  binding: AgentSourceCursorBindingSchema,
};
const evidenceListSchema = z.array(FollowupSweepEvidenceV2Schema).max(AGENT_SOURCE_LIMITS.sources)
  .refine(items => new Set(items.map(item => item.evidenceId)).size === items.length,
    "evidence IDs must be unique");

export const AgentSourceReadResultSchema = completeRouteSchema(z.discriminatedUnion("status", [
  z.object({
    ...readResultCommon,
    status: z.literal("ok"),
    evidence: evidenceListSchema,
    cursor: AgentSourceCursorSchema.optional(),
  }).strict(),
  z.object({
    ...readResultCommon,
    status: z.literal("partial"),
    evidence: evidenceListSchema.refine(items => items.length > 0, "partial reads retain evidence"),
    cursor: AgentSourceCursorSchema.optional(),
  }).strict(),
  z.object({
    ...readResultCommon,
    status: z.enum(["not_configured", "not_authorized", "unavailable", "failed", "budget_skipped"]),
    evidence: z.tuple([]),
  }).strict(),
  z.object({
    ...readResultCommon,
    status: z.literal("policy_unsupported"),
    evidence: z.tuple([]),
    unsupportedPolicyTags: AgentSourceTagListSchema.refine(tags => tags.length > 0, "unsupported policy tags are required"),
  }).strict(),
])).superRefine((value, context) => {
  if ("evidence" in value && value.evidence.some(item => item.sourceId !== value.sourceId)) {
    context.addIssue({ code: "custom", path: ["evidence"], message: "evidence source IDs must match the read source" });
  }
});
export type AgentSourceReadResult = z.infer<typeof AgentSourceReadResultSchema>;

export const AgentSourceTaggedDerivationSchema = z.object({
  profile: z.literal(FOLLOWUP_SWEEP_EVIDENCE_PROFILE_V2),
  evidenceIds: z.array(evidenceId).min(1).max(64).refine(values => isSortedUnique(values), "evidence IDs must be sorted and unique"),
  sourceIds: z.array(AgentSourceIdSchema).min(1).max(AGENT_SOURCE_LIMITS.sources)
    .refine(values => isSortedUnique(values), "source IDs must be sorted and unique"),
  provenanceTags: AgentSourceTagListSchema,
  policyTags: AgentSourceTagListSchema,
}).strict();
export type AgentSourceTaggedDerivation = z.infer<typeof AgentSourceTaggedDerivationSchema>;
