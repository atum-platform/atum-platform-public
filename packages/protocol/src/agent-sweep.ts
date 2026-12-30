import { ControllerJobDefinitionSchema, ControllerJobArmSchema } from "./scheduled-jobs.js";
import { z } from "zod";
import { utf16Length, utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import {
  AgentHomeAuthorityFenceSchema,
  AgentHomeExecutorLeaseFenceSchema,
  AgentHomeExecutorSignedMetaSchema,
} from "./agent-home-placement.js";
import { ModelDestinationChoiceSchema } from "./model-choice.js";
import { OccurrenceOutcomeReceiptSchema } from "./occurrence-outcome.js";
import {
  AgentSourceAdmissionSnapshotSchema,
  AgentSourceCursorBindingSchema,
  AgentSourceCursorBindingsSchema,
  AgentSourceCursorsSchema,
  AgentSourceIdSchema,
  AgentSourceTagListSchema,
  type AgentSourceCursorBinding,
  type AgentSourceCursors,
} from "./agent-sources.js";

/** Frozen by `spec/agent-sweep/v1`. */
export const AGENT_SWEEP_PROFILE = "atum.agent-sweep/1" as const;
export const AGENT_SWEEP_PROFILE_V11 = "atum.agent-sweep/1.1" as const;
export const AGENT_SWEEP_PROFILE_V2 = "atum.agent-sweep/2" as const;
export const AGENT_SWEEP_PROFILE_V21 = "atum.agent-sweep/2.1" as const;
export const AGENT_SWEEP_SETTING_PROFILE = "atum.agent-sweep-setting/1" as const;
export const FOLLOWUP_SWEEP_RESULT_PROFILE = "atum.followup-sweep-result/1" as const;
export const AGENT_SWEEP_SYSTEM_SCHEDULE_ID = "sys_followup_sweep_v1" as const;

export const AGENT_SWEEP_LIMITS = Object.freeze({
  sourceIntervalMs: 7_200_000,
  quietMs: 600_000,
  claimLeaseMs: 120_000,
  activeComputeSeconds: 120,
  inputTokens: 8_000,
  outputTokens: 1_000,
  resultCharacters: 500,
  sourceChecksPerLocalDay: 12,
  modelAttemptsPerLocalDay: 8,
  nonurgentOffersPerLocalDay: 2,
  normalWindowStartHour: 8,
  normalWindowEndHour: 21,
  everydayModel: "nguyet-thuc",
} as const);

const safeInteger = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positiveSafeInteger = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const sha256 = z.string().regex(/^[0-9a-f]{64}$/u);
const eventId = z.string().check(utf16Min(2)).check(utf16Max(1_024)).regex(/^[$][!-~]+$/u);
const opaqueWatermark = z.string().min(1).check(utf16Max(512)).regex(/^[!-~]+$/u);
const timezone = z.string().check(utf16Min(3)).check(utf16Max(64)).regex(/^[A-Za-z_+-]+(?:\/[A-Za-z0-9_+-]+)*$/u);
const modelToken = z.string().check(utf16Length(43)).regex(/^[A-Za-z0-9_-]+$/u);
const sourceId = z.enum(["google_mail", "google_calendar", "atum_chats", "conversation", "memory"]);

const unicodeText = z.string().min(1).superRefine((value, context) => {
  let characters = 0;
  for (const character of value) {
    const codePoint = character.codePointAt(0)!;
    if (codePoint >= 0xd800 && codePoint <= 0xdfff) {
      context.addIssue({ code: "custom", message: "text must contain Unicode scalar values" });
      return;
    }
    characters += 1;
  }
  if (characters > AGENT_SWEEP_LIMITS.resultCharacters) {
    context.addIssue({ code: "too_big", origin: "string", maximum: AGENT_SWEEP_LIMITS.resultCharacters,
      inclusive: true, message: "text exceeds the follow-up result character limit" });
  }
});

export const AgentSweepOwnerEventWatermarkSchema = z.object({
  eventId,
  at: safeInteger,
}).strict();
export type AgentSweepOwnerEventWatermark = z.infer<typeof AgentSweepOwnerEventWatermarkSchema>;

export const AgentSweepActivitySchema = z.object({
  lastOwnerEvent: AgentSweepOwnerEventWatermarkSchema.nullable(),
  lastDialogueAt: safeInteger.nullable(),
  busy: z.boolean(),
  pendingWork: z.boolean(),
  pendingApproval: z.boolean(),
  typing: z.boolean(),
}).strict();
export type AgentSweepActivity = z.infer<typeof AgentSweepActivitySchema>;

export const AgentSweepSourceWatermarksSchema = z.object({
  googleMail: opaqueWatermark.nullable(),
  googleCalendar: opaqueWatermark.nullable(),
  atumChats: opaqueWatermark.nullable(),
  conversation: opaqueWatermark.nullable(),
  memory: opaqueWatermark.nullable(),
}).strict();
export type AgentSweepSourceWatermarks = z.infer<typeof AgentSweepSourceWatermarksSchema>;

export const AgentSweepPolicySchema = z.object({
  version: z.literal(1),
  definitionDigest: sha256,
  policyDigest: sha256,
  normalWindow: z.object({ startHour: z.literal(8), endHour: z.literal(21) }).strict(),
  sourceIntervalMs: z.literal(AGENT_SWEEP_LIMITS.sourceIntervalMs),
  quietMs: z.literal(AGENT_SWEEP_LIMITS.quietMs),
  claimLeaseMs: z.literal(AGENT_SWEEP_LIMITS.claimLeaseMs),
  activeComputeSeconds: z.literal(AGENT_SWEEP_LIMITS.activeComputeSeconds),
  inputTokens: z.literal(AGENT_SWEEP_LIMITS.inputTokens),
  outputTokens: z.literal(AGENT_SWEEP_LIMITS.outputTokens),
  resultCharacters: z.literal(AGENT_SWEEP_LIMITS.resultCharacters),
  sourceChecksPerLocalDay: z.literal(AGENT_SWEEP_LIMITS.sourceChecksPerLocalDay),
  modelAttemptsPerLocalDay: z.literal(AGENT_SWEEP_LIMITS.modelAttemptsPerLocalDay),
  nonurgentOffersPerLocalDay: z.literal(AGENT_SWEEP_LIMITS.nonurgentOffersPerLocalDay),
  everydayModel: z.literal(AGENT_SWEEP_LIMITS.everydayModel),
}).strict();
export type AgentSweepPolicy = z.infer<typeof AgentSweepPolicySchema>;

export const AgentSweepSettingSnapshotSchema = z.object({
  profile: z.literal(AGENT_SWEEP_SETTING_PROFILE),
  assistantId: uuid,
  enabled: z.boolean(),
  revision: positiveSafeInteger,
  activeForOwner: z.boolean(),
}).strict();
export type AgentSweepSettingSnapshot = z.infer<typeof AgentSweepSettingSnapshotSchema>;

export const AgentSweepSettingWriteSchema = z.object({
  profile: z.literal(AGENT_SWEEP_SETTING_PROFILE),
  requestId: uuid,
  expectedRevision: positiveSafeInteger,
  enabled: z.boolean(),
}).strict();
export type AgentSweepSettingWrite = z.infer<typeof AgentSweepSettingWriteSchema>;

export const AgentSweepClaimRequestSchema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE),
  operation: z.literal("claim"),
  requestId: uuid,
  leaseToken: uuid,
  activity: AgentSweepActivitySchema,
}).strict();
export type AgentSweepClaimRequest = z.infer<typeof AgentSweepClaimRequestSchema>;

export const AgentSweepDispatchRequestSchema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE),
  operation: z.literal("dispatch"),
  occurrenceId: uuid,
  leaseToken: uuid,
  activity: AgentSweepActivitySchema,
}).strict();
export type AgentSweepDispatchRequest = z.infer<typeof AgentSweepDispatchRequestSchema>;

export const AgentSweepDeferReasonSchema = z.enum([
  "disabled", "policy_off", "not_due", "outside_window", "missing_time_zone",
  "home_unavailable", "stale_lease", "busy", "owner_active", "pending_work",
  "cap_exhausted", "unfunded", "hire_paused", "entitlement_required",
  "judgment_backoff", "active_occurrence", "unavailable",
]);
export type AgentSweepDeferReason = z.infer<typeof AgentSweepDeferReasonSchema>;

export const AgentSweepDeferResponseSchema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE),
  decision: z.literal("defer"),
  reason: AgentSweepDeferReasonSchema,
  notBefore: safeInteger,
}).strict();

export const AgentSweepClaimedResponseSchema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE),
  decision: z.literal("claimed"),
  occurrenceId: uuid,
  occurrenceAt: safeInteger,
  expiresAt: positiveSafeInteger,
  settingsRevision: positiveSafeInteger,
  ownerTimeZone: timezone,
  policy: AgentSweepPolicySchema,
  sourceWatermarks: AgentSweepSourceWatermarksSchema,
}).strict().superRefine((value, context) => {
  if (value.expiresAt <= value.occurrenceAt) {
    context.addIssue({ code: "custom", path: ["expiresAt"], message: "claim expiry must follow occurrence time" });
  }
});
export type AgentSweepClaimedResponse = z.infer<typeof AgentSweepClaimedResponseSchema>;
export const AgentSweepClaimResponseSchema = z.union([AgentSweepDeferResponseSchema, AgentSweepClaimedResponseSchema]);
export type AgentSweepClaimResponse = z.infer<typeof AgentSweepClaimResponseSchema>;

const sweepBudgetSchema = z.object({
  reservationId: uuid,
  funding: z.enum(["trial", "wallet"]),
  ceilingMicroProtons: positiveSafeInteger,
  computeSeconds: z.literal(AGENT_SWEEP_LIMITS.activeComputeSeconds),
  firstAdmission: z.boolean(),
}).strict();

const cloudGrantCommon = {
  token: modelToken,
  expiresAt: positiveSafeInteger,
  contextBudget: z.literal(AGENT_SWEEP_LIMITS.inputTokens),
  outputBudget: z.literal(AGENT_SWEEP_LIMITS.outputTokens),
  maxTurnMicroProtons: positiveSafeInteger,
  ceilingMicroProtons: positiveSafeInteger,
  funding: z.enum(["trial", "wallet"]),
};

export const AgentSweepCloudModelGrantSchema = z.discriminatedUnion("kind", [
  z.object({
    kind: z.literal("managed"),
    ...cloudGrantCommon,
    alias: z.literal("nguyet-thuc"),
    model: z.literal("nguyet-thuc"),
    effort: z.literal("medium"),
    policyDigest: sha256,
  }).strict(),
  z.object({
    kind: z.literal("google_protected"),
    ...cloudGrantCommon,
    alias: z.literal("google-protected"),
    model: z.literal("google-protected"),
    googlePolicy: z.literal("limited_use_v1"),
    latchState: z.enum(["eligible", "latched"]),
  }).strict(),
]);
export type AgentSweepCloudModelGrant = z.infer<typeof AgentSweepCloudModelGrantSchema>;

export const AgentSweepCloudAuthorizationSchema = z.object({
  kind: z.literal("cloud"),
  budget: sweepBudgetSchema,
  grant: AgentSweepCloudModelGrantSchema,
}).strict().superRefine((value, context) => {
  if (value.grant.funding !== value.budget.funding
    || value.grant.ceilingMicroProtons !== value.budget.ceilingMicroProtons
    || value.grant.maxTurnMicroProtons > value.budget.ceilingMicroProtons) {
    context.addIssue({ code: "custom", path: ["grant"], message: "cloud grant must fit the sweep budget" });
  }
});

export const AgentSweepNativeAuthorizationSchema = z.object({
  kind: z.literal("native"),
  authorizationId: uuid,
  expiresAt: positiveSafeInteger,
  destination: ModelDestinationChoiceSchema,
  protection: z.discriminatedUnion("kind", [
    z.object({ kind: z.literal("standard") }).strict(),
    z.object({
      kind: z.literal("google_protected"),
      googlePolicy: z.literal("limited_use_v1"),
      latchState: z.enum(["eligible", "latched"]),
    }).strict(),
  ]),
  attribution: z.object({ id: uuid, lane: z.enum(["atum_managed", "connected_provider"]) }).strict(),
  limits: z.object({
    activeComputeSeconds: z.literal(AGENT_SWEEP_LIMITS.activeComputeSeconds),
    calls: z.literal(1),
    inputTokens: z.literal(AGENT_SWEEP_LIMITS.inputTokens),
    outputTokens: z.literal(AGENT_SWEEP_LIMITS.outputTokens),
    maxModelMicroProtons: positiveSafeInteger.nullable(),
  }).strict(),
}).strict();
export type AgentSweepNativeAuthorization = z.infer<typeof AgentSweepNativeAuthorizationSchema>;

export const AgentSweepDispatchedResponseSchema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE),
  decision: z.literal("dispatched"),
  occurrenceId: uuid,
  expiresAt: positiveSafeInteger,
  settingsRevision: positiveSafeInteger,
  authorization: z.union([AgentSweepCloudAuthorizationSchema, AgentSweepNativeAuthorizationSchema]),
}).strict();
export type AgentSweepDispatchedResponse = z.infer<typeof AgentSweepDispatchedResponseSchema>;
export const AgentSweepDispatchResponseSchema = z.union([AgentSweepDeferResponseSchema, AgentSweepDispatchedResponseSchema]);
export type AgentSweepDispatchResponse = z.infer<typeof AgentSweepDispatchResponseSchema>;

export const AgentSweepSourceScanSchema = z.object({
  digest: sha256,
  watermarks: AgentSweepSourceWatermarksSchema,
  sources: z.array(z.object({
    source: sourceId,
    status: z.enum(["ok", "not_configured", "not_authorized", "unavailable", "failed"]),
  }).strict()).max(5).refine((items) => new Set(items.map(item => item.source)).size === items.length,
    "source scan entries must be unique"),
}).strict();
export type AgentSweepSourceScan = z.infer<typeof AgentSweepSourceScanSchema>;

export const AgentSweepUsageSchema = z.object({
  computeSeconds: z.number().int().min(0).max(AGENT_SWEEP_LIMITS.activeComputeSeconds),
  modelAttempts: z.number().int().min(0).max(1),
  inputTokens: z.number().int().min(0).max(AGENT_SWEEP_LIMITS.inputTokens),
  outputTokens: z.number().int().min(0).max(AGENT_SWEEP_LIMITS.outputTokens),
  modelMicroProtons: safeInteger,
}).strict().superRefine((value, context) => {
  if (value.modelAttempts === 0 && (value.inputTokens !== 0 || value.outputTokens !== 0 || value.modelMicroProtons !== 0)) {
    context.addIssue({ code: "custom", path: ["modelAttempts"], message: "a zero-attempt scan has zero model usage" });
  }
});
export type AgentSweepUsage = z.infer<typeof AgentSweepUsageSchema>;

export const AgentSweepCommitBindingSchema = z.discriminatedUnion("kind", [
  z.object({
    kind: z.literal("cloud"),
    queueSeq: positiveSafeInteger,
    expectedHomeGeneration: safeInteger,
  }).strict(),
  z.object({
    kind: z.literal("native"),
    homeId: uuid,
    homeEpoch: positiveSafeInteger,
    executorTerm: positiveSafeInteger,
    leaseId: uuid,
  }).strict(),
]);
export type AgentSweepCommitBinding = z.infer<typeof AgentSweepCommitBindingSchema>;

const settlementCommon = {
  profile: z.literal(AGENT_SWEEP_PROFILE),
  operation: z.literal("settle"),
  occurrenceId: uuid,
  leaseToken: uuid,
  resultFingerprint: sha256,
  usage: AgentSweepUsageSchema,
  scan: AgentSweepSourceScanSchema,
  ownerEventWatermark: AgentSweepOwnerEventWatermarkSchema.nullable(),
  commit: AgentSweepCommitBindingSchema,
};

export const AgentSweepSettleRequestSchema = z.discriminatedUnion("disposition", [
  z.object({
    ...settlementCommon,
    outcome: z.literal("answered"),
    disposition: z.literal("silent"),
    findingHashes: z.tuple([]),
    outbox: z.null(),
  }).strict(),
  z.object({
    ...settlementCommon,
    outcome: z.literal("answered"),
    disposition: z.literal("offer"),
    urgency: z.enum(["normal", "harm_before_morning"]),
    findingHashes: z.array(sha256).min(1).max(3)
      .refine((items) => new Set(items).size === items.length, "finding hashes must be unique"),
    outbox: z.object({ outboxId: uuid, bodySha256: sha256 }).strict(),
  }).strict(),
  z.object({
    ...settlementCommon,
    outcome: z.enum(["failed", "stopped", "uncertain"]),
    disposition: z.literal("none"),
    findingHashes: z.tuple([]),
    outbox: z.null(),
  }).strict(),
]);
export type AgentSweepSettleRequest = z.infer<typeof AgentSweepSettleRequestSchema>;

export const AgentSweepSettlementResponseSchema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE),
  state: z.literal("settled"),
  occurrenceId: uuid,
  outcome: z.enum(["answered", "failed", "stopped", "uncertain"]),
  disposition: z.enum(["silent", "offer", "none"]),
  receiptId: uuid,
  settingsRevision: positiveSafeInteger,
  nextDueAt: positiveSafeInteger,
  publication: z.discriminatedUnion("state", [
    z.object({ state: z.literal("none") }).strict(),
    z.object({ state: z.literal("suppressed"), reason: z.enum(["disabled", "owner_active", "duplicate", "stale_authority"]) }).strict(),
    z.object({ state: z.literal("admitted"), outboxId: uuid }).strict(),
  ]),
}).strict().superRefine((value, context) => {
  if (value.disposition === "offer" && value.publication.state === "none") {
    context.addIssue({ code: "custom", path: ["publication"], message: "an offer is admitted or suppressed" });
  }
  if (value.disposition !== "offer" && value.publication.state !== "none") {
    context.addIssue({ code: "custom", path: ["publication"], message: "non-offer settlements do not publish" });
  }
});
export type AgentSweepSettlementResponse = z.infer<typeof AgentSweepSettlementResponseSchema>;

export const FollowupSweepResultSchema = z.discriminatedUnion("decision", [
  z.object({ profile: z.literal(FOLLOWUP_SWEEP_RESULT_PROFILE), decision: z.literal("silent") }).strict(),
  z.object({
    profile: z.literal(FOLLOWUP_SWEEP_RESULT_PROFILE),
    decision: z.literal("offer"),
    evidenceIds: z.array(z.string().check(utf16Min(2)).check(utf16Max(256)).regex(/^[a-z][a-z0-9_-]*:[A-Za-z0-9._~-]+$/u))
      .min(1).max(3).refine((items) => new Set(items).size === items.length, "evidence IDs must be unique"),
    urgency: z.enum(["normal", "harm_before_morning"]),
    text: unicodeText,
  }).strict(),
]);
export type FollowupSweepResult = z.infer<typeof FollowupSweepResultSchema>;

export const AgentSweepCloudExecutorRequestSchema = z.union([
  AgentSweepClaimRequestSchema,
  AgentSweepDispatchRequestSchema,
  AgentSweepSettleRequestSchema.refine(value => value.commit.kind === "cloud", "cloud settlement requires cloud commit binding"),
]);
export type AgentSweepCloudExecutorRequest = z.infer<typeof AgentSweepCloudExecutorRequestSchema>;

export const AgentSweepNativeClaimEnvelopeSchema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  home: AgentHomeExecutorLeaseFenceSchema,
  request: AgentSweepClaimRequestSchema,
}).strict();

export const AgentSweepNativeActiveEnvelopeSchema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  fence: AgentHomeAuthorityFenceSchema,
  request: z.union([
    AgentSweepDispatchRequestSchema,
    AgentSweepSettleRequestSchema.refine(value => value.commit.kind === "native", "native settlement requires native commit binding"),
  ]),
}).strict().superRefine((value, context) => {
  if (value.fence.operation.kind !== "job" || value.fence.operation.id !== value.request.occurrenceId) {
    context.addIssue({ code: "custom", path: ["fence", "operation"], message: "native sweep authority is bound to the occurrence job" });
  }
});

export const AgentSweepNativeExecutorEnvelopeSchema = z.union([
  AgentSweepNativeClaimEnvelopeSchema,
  AgentSweepNativeActiveEnvelopeSchema,
]);
export type AgentSweepNativeExecutorEnvelope = z.infer<typeof AgentSweepNativeExecutorEnvelopeSchema>;

export const AgentSweepErrorSchema = z.union([
  z.object({ error: z.literal("matrix_400"), details: z.object({ reason: z.literal("invalid") }).strict() }).strict(),
  z.object({ error: z.literal("matrix_401"), details: z.object({ reason: z.enum(["signature_expired", "bad_signature"]) }).strict() }).strict(),
  z.object({ error: z.literal("matrix_403"), details: z.object({ reason: z.enum(["not_found", "not_eligible", "stale_lease", "stale_authority"]) }).strict() }).strict(),
  z.object({ error: z.literal("matrix_409"), details: z.object({ reason: z.enum(["request_conflict", "revision_conflict", "settlement_conflict"]) }).strict(), current: AgentSweepSettingSnapshotSchema.optional() }).strict(),
  z.object({ error: z.literal("matrix_503"), details: z.object({ reason: z.literal("unavailable") }).strict() }).strict(),
]);
export type AgentSweepError = z.infer<typeof AgentSweepErrorSchema>;

/** Additive warm-up cadence frozen by `spec/agent-sweep/v1.1`. */
export const AGENT_SWEEP_V11_LIMITS = Object.freeze({
  warmupOffsetsMs: [300_000, 900_000, 2_100_000, 3_600_000] as const,
  warmupActiveComputeSeconds: 1_800,
  peakSourceChecksPerLocalDay: 24,
  peakModelAttemptsPerLocalDay: 16,
  warmupReleaseLimit: 2,
  warmupReleaseBackoffMs: 120_000,
} as const);

export const AgentSweepPolicyV11Schema = z.object({
  version: z.literal(2),
  definitionDigest: sha256,
  policyDigest: sha256,
  normalWindow: z.object({ startHour: z.literal(8), endHour: z.literal(21) }).strict(),
  sourceIntervalMs: z.literal(AGENT_SWEEP_LIMITS.sourceIntervalMs),
  effectiveSourceIntervalMs: z.number().int().min(3_600_000).max(7_200_000),
  quietMs: z.literal(AGENT_SWEEP_LIMITS.quietMs),
  claimLeaseMs: z.literal(AGENT_SWEEP_LIMITS.claimLeaseMs),
  activeComputeSeconds: z.literal(AGENT_SWEEP_LIMITS.activeComputeSeconds),
  warmupActiveComputeSeconds: z.literal(AGENT_SWEEP_V11_LIMITS.warmupActiveComputeSeconds),
  warmupOffsetsMs: z.tuple([
    z.literal(300_000), z.literal(900_000), z.literal(2_100_000), z.literal(3_600_000),
  ]),
  inputTokens: z.literal(AGENT_SWEEP_LIMITS.inputTokens),
  outputTokens: z.literal(AGENT_SWEEP_LIMITS.outputTokens),
  resultCharacters: z.literal(AGENT_SWEEP_LIMITS.resultCharacters),
  sourceChecksPerLocalDay: z.literal(AGENT_SWEEP_LIMITS.sourceChecksPerLocalDay),
  effectiveSourceChecksPerLocalDay: z.number().int().min(12).max(24),
  modelAttemptsPerLocalDay: z.literal(AGENT_SWEEP_LIMITS.modelAttemptsPerLocalDay),
  effectiveModelAttemptsPerLocalDay: z.number().int().min(8).max(16),
  nonurgentOffersPerLocalDay: z.literal(AGENT_SWEEP_LIMITS.nonurgentOffersPerLocalDay),
  everydayModel: z.literal(AGENT_SWEEP_LIMITS.everydayModel),
  warmupReleaseLimit: z.literal(AGENT_SWEEP_V11_LIMITS.warmupReleaseLimit),
  warmupReleaseBackoffMs: z.literal(AGENT_SWEEP_V11_LIMITS.warmupReleaseBackoffMs),
}).strict();
export type AgentSweepPolicyV11 = z.infer<typeof AgentSweepPolicyV11Schema>;

export const AgentSweepClaimRequestV11Schema = AgentSweepClaimRequestSchema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V11),
}).strict();
export const AgentSweepDispatchRequestV11Schema = AgentSweepDispatchRequestSchema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V11),
}).strict();

export const AgentSweepDeferResponseV11Schema = AgentSweepDeferResponseSchema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V11),
}).strict();

const claimedV11Common = {
  profile: z.literal(AGENT_SWEEP_PROFILE_V11),
  decision: z.literal("claimed"),
  occurrenceId: uuid,
  occurrenceAt: safeInteger,
  effectiveDueAt: safeInteger,
  expiresAt: positiveSafeInteger,
  settingsRevision: positiveSafeInteger,
  ownerTimeZone: timezone,
  policy: AgentSweepPolicyV11Schema,
  sourceWatermarks: AgentSweepSourceWatermarksSchema,
};
export const AgentSweepClaimedResponseV11Schema = z.discriminatedUnion("occurrenceKind", [
  z.object({ ...claimedV11Common, occurrenceKind: z.literal("followup_sweep") }).strict(),
  z.object({ ...claimedV11Common, occurrenceKind: z.literal("warmup_nudge"),
    warmupNudgeIndex: z.number().int().min(1).max(4) }).strict(),
]).superRefine((value, context) => {
  if (value.expiresAt <= value.occurrenceAt || value.effectiveDueAt !== value.occurrenceAt) {
    context.addIssue({ code: "custom", path: ["effectiveDueAt"],
      message: "the effective due time is the durable occurrence time and precedes expiry" });
  }
});
export const AgentSweepClaimResponseV11Schema = z.union([
  AgentSweepDeferResponseV11Schema, AgentSweepClaimedResponseV11Schema,
]);
export const AgentSweepAnyClaimResponseSchema = z.lazy(() => z.union([
  AgentSweepClaimResponseSchema, AgentSweepClaimResponseV11Schema, AgentSweepClaimResponseV2Schema,
  AgentSweepClaimResponseV21Schema,
]));

const sweepBudgetV11Schema = z.object({
  reservationId: uuid,
  funding: z.enum(["trial", "wallet"]),
  ceilingMicroProtons: positiveSafeInteger,
  computeSeconds: z.union([
    z.literal(AGENT_SWEEP_LIMITS.activeComputeSeconds),
    z.literal(AGENT_SWEEP_V11_LIMITS.warmupActiveComputeSeconds),
  ]),
  firstAdmission: z.boolean(),
}).strict();
const cloudAuthorizationV11Schema = z.object({
  kind: z.literal("cloud"),
  budget: sweepBudgetV11Schema,
  grant: AgentSweepCloudModelGrantSchema,
}).strict();
const nativeAuthorizationV11Schema = AgentSweepNativeAuthorizationSchema.extend({
  limits: AgentSweepNativeAuthorizationSchema.shape.limits.extend({
    activeComputeSeconds: z.union([
      z.literal(AGENT_SWEEP_LIMITS.activeComputeSeconds),
      z.literal(AGENT_SWEEP_V11_LIMITS.warmupActiveComputeSeconds),
    ]),
  }).strict(),
}).strict();

export const AgentSweepDispatchedResponseV11Schema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE_V11),
  decision: z.literal("dispatched"),
  occurrenceId: uuid,
  occurrenceKind: z.enum(["followup_sweep", "warmup_nudge"]),
  warmupNudgeIndex: z.number().int().min(1).max(4).nullable(),
  expiresAt: positiveSafeInteger,
  settingsRevision: positiveSafeInteger,
  authorization: z.union([cloudAuthorizationV11Schema, nativeAuthorizationV11Schema]),
}).strict().superRefine((value, context) => {
  const compute = value.authorization.kind === "cloud"
    ? value.authorization.budget.computeSeconds : value.authorization.limits.activeComputeSeconds;
  const warmup = value.occurrenceKind === "warmup_nudge";
  if (warmup !== (value.warmupNudgeIndex !== null)
    || compute !== (warmup ? AGENT_SWEEP_V11_LIMITS.warmupActiveComputeSeconds
      : AGENT_SWEEP_LIMITS.activeComputeSeconds)) {
    context.addIssue({ code: "custom", path: ["occurrenceKind"],
      message: "warm-up identity and compute budget must agree" });
  }
});
export const AgentSweepDispatchResponseV11Schema = z.union([
  AgentSweepDeferResponseV11Schema, AgentSweepDispatchedResponseV11Schema,
]);
export const AgentSweepAnyDispatchResponseSchema = z.lazy(() => z.union([
  AgentSweepDispatchResponseSchema, AgentSweepDispatchResponseV11Schema, AgentSweepDispatchResponseV2Schema,
  AgentSweepDispatchResponseV21Schema,
]));

export const AgentSweepUsageV11Schema = AgentSweepUsageSchema.safeExtend({
  computeSeconds: z.number().int().min(0).max(AGENT_SWEEP_V11_LIMITS.warmupActiveComputeSeconds),
}).strict().superRefine((value, context) => {
  if (value.modelAttempts === 0 && (value.inputTokens !== 0 || value.outputTokens !== 0 || value.modelMicroProtons !== 0)) {
    context.addIssue({ code: "custom", path: ["modelAttempts"], message: "a zero-attempt scan has zero model usage" });
  }
});
const settlementV11Common = {
  profile: z.literal(AGENT_SWEEP_PROFILE_V11),
  operation: z.literal("settle"),
  occurrenceId: uuid,
  leaseToken: uuid,
  resultFingerprint: sha256,
  usage: AgentSweepUsageV11Schema,
  scan: AgentSweepSourceScanSchema,
  ownerEventWatermark: AgentSweepOwnerEventWatermarkSchema.nullable(),
  commit: AgentSweepCommitBindingSchema,
};
export const AgentSweepSettleRequestV11Schema = z.discriminatedUnion("disposition", [
  z.object({ ...settlementV11Common, outcome: z.literal("answered"), disposition: z.literal("silent"),
    findingHashes: z.tuple([]), outbox: z.null() }).strict(),
  z.object({ ...settlementV11Common, outcome: z.literal("answered"), disposition: z.literal("offer"),
    urgency: z.enum(["normal", "harm_before_morning"]),
    findingHashes: z.array(sha256).max(3)
      .refine((items) => new Set(items).size === items.length, "finding hashes must be unique"),
    outbox: z.object({ outboxId: uuid, bodySha256: sha256 }).strict() }).strict(),
  z.object({ ...settlementV11Common, outcome: z.enum(["failed", "stopped", "uncertain"]),
    disposition: z.literal("none"), findingHashes: z.tuple([]), outbox: z.null() }).strict(),
]);

export const AgentSweepSettlementResponseV11Schema = z.object({
  ...AgentSweepSettlementResponseSchema.shape,
  profile: z.literal(AGENT_SWEEP_PROFILE_V11),
  occurrenceKind: z.enum(["followup_sweep", "warmup_nudge"]),
  warmupNudgeIndex: z.number().int().min(1).max(4).optional(),
}).strict().superRefine((value, context) => {
  if ((value.occurrenceKind === "warmup_nudge") !== (value.warmupNudgeIndex !== undefined)) {
    context.addIssue({ code: "custom", path: ["warmupNudgeIndex"], message: "only nudges carry an index" });
  }
});
export const AgentSweepAnySettlementResponseSchema = z.lazy(() => z.union([
  AgentSweepSettlementResponseSchema, AgentSweepSettlementResponseV11Schema, AgentSweepSettlementResponseV2Schema,
  AgentSweepSettlementResponseV21Schema,
]));

export const AgentSweepReleaseReasonSchema = z.enum([
  "invalid_result", "ambiguous_submission", "unusable_claim",
]);
export type AgentSweepReleaseReason = z.infer<typeof AgentSweepReleaseReasonSchema>;

export const AgentSweepReleaseRequestV11Schema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE_V11),
  operation: z.literal("release"),
  occurrenceId: uuid,
  leaseToken: uuid,
  reason: AgentSweepReleaseReasonSchema,
  usage: AgentSweepUsageV11Schema.optional(),
}).strict();
export type AgentSweepReleaseRequestV11 = z.infer<typeof AgentSweepReleaseRequestV11Schema>;

export const AgentSweepReleaseResponseV11Schema = z.union([
  z.object({
    profile: z.literal(AGENT_SWEEP_PROFILE_V11),
    decision: z.literal("released"),
    occurrenceId: uuid,
    occurrenceKind: z.literal("warmup_nudge"),
    warmupNudgeIndex: z.number().int().min(1).max(4),
    releaseCount: z.number().int().min(1).max(AGENT_SWEEP_V11_LIMITS.warmupReleaseLimit),
    retryAt: positiveSafeInteger,
  }).strict(),
  z.object({
    profile: z.literal(AGENT_SWEEP_PROFILE_V11),
    decision: z.literal("retired"),
    occurrenceId: uuid,
    occurrenceKind: z.literal("warmup_nudge"),
    warmupNudgeIndex: z.number().int().min(1).max(4),
    releaseCount: z.literal(AGENT_SWEEP_V11_LIMITS.warmupReleaseLimit),
    outcome: z.literal("uncertain"),
    disposition: z.literal("none"),
    receiptId: uuid,
    settingsRevision: positiveSafeInteger,
    nextDueAt: positiveSafeInteger,
    publication: z.object({ state: z.literal("none") }).strict(),
  }).strict(),
]);
export type AgentSweepReleaseResponseV11 = z.infer<typeof AgentSweepReleaseResponseV11Schema>;
export const AgentSweepAnyReleaseResponseSchema = z.lazy(() => z.union([
  AgentSweepReleaseResponseV11Schema, AgentSweepReleaseResponseV2Schema, AgentSweepReleaseResponseV21Schema,
]));

export const AgentSweepCloudExecutorRequestV11Schema = z.union([
  AgentSweepClaimRequestV11Schema,
  AgentSweepDispatchRequestV11Schema,
  AgentSweepSettleRequestV11Schema.refine(value => value.commit.kind === "cloud",
    "cloud settlement requires cloud commit binding"),
  AgentSweepReleaseRequestV11Schema,
]);
export const AgentSweepAnyCloudExecutorRequestSchema = z.lazy(() => z.union([
  AgentSweepCloudExecutorRequestSchema, AgentSweepCloudExecutorRequestV11Schema, AgentSweepCloudExecutorRequestV2Schema,
  AgentSweepCloudExecutorRequestV21Schema, AgentSweepRecoveryRequestSchema,
]));

export const AgentSweepNativeClaimEnvelopeV11Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  home: AgentHomeExecutorLeaseFenceSchema,
  request: AgentSweepClaimRequestV11Schema,
}).strict();
export const AgentSweepNativeActiveEnvelopeV11Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  fence: AgentHomeAuthorityFenceSchema,
  request: z.union([
    AgentSweepDispatchRequestV11Schema,
    AgentSweepSettleRequestV11Schema.refine(value => value.commit.kind === "native",
      "native settlement requires native commit binding"),
  ]),
}).strict().superRefine((value, context) => {
  if (value.fence.operation.kind !== "job" || value.fence.operation.id !== value.request.occurrenceId) {
    context.addIssue({ code: "custom", path: ["fence", "operation"],
      message: "native sweep authority is bound to the occurrence job" });
  }
});
export const AgentSweepNativeReleaseEnvelopeV11Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  home: AgentHomeExecutorLeaseFenceSchema,
  request: AgentSweepReleaseRequestV11Schema,
}).strict();
export const AgentSweepNativeExecutorEnvelopeV11Schema = z.union([
  AgentSweepNativeClaimEnvelopeV11Schema, AgentSweepNativeActiveEnvelopeV11Schema,
  AgentSweepNativeReleaseEnvelopeV11Schema,
]);
export const AgentSweepAnyNativeExecutorEnvelopeSchema = z.lazy(() => z.union([
  AgentSweepNativeExecutorEnvelopeSchema, AgentSweepNativeExecutorEnvelopeV11Schema,
  AgentSweepNativeExecutorEnvelopeV2Schema, AgentSweepNativeExecutorEnvelopeV21Schema,
]));
export type AgentSweepAnyNativeExecutorEnvelope = z.infer<typeof AgentSweepAnyNativeExecutorEnvelopeSchema>;

/** Open-source cursor profile frozen by `spec/agent-sweep/v2`. */
export const AgentSweepClaimRequestV2Schema = AgentSweepClaimRequestSchema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
}).strict();
export const AgentSweepDispatchRequestV2Schema = AgentSweepDispatchRequestSchema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
}).strict();

export const AgentSweepDeferResponseV2Schema = AgentSweepDeferResponseSchema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
}).strict();

function cursorBindingMatches(left: AgentSourceCursorBinding, right: AgentSourceCursorBinding): boolean {
  return left.connectionRef === right.connectionRef
    && left.scopeRef === right.scopeRef
    && left.descriptorRevision === right.descriptorRevision
    && left.authorityRevision === right.authorityRevision;
}

const claimedV2Common = {
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
  decision: z.literal("claimed"),
  occurrenceId: uuid,
  occurrenceAt: safeInteger,
  effectiveDueAt: safeInteger,
  expiresAt: positiveSafeInteger,
  settingsRevision: positiveSafeInteger,
  ownerTimeZone: timezone,
  policy: AgentSweepPolicyV11Schema,
  admittedSources: AgentSourceAdmissionSnapshotSchema,
  sourceCursors: AgentSourceCursorsSchema,
  cursorBindings: AgentSourceCursorBindingsSchema,
};

export const AgentSweepClaimedResponseV2Schema = z.discriminatedUnion("occurrenceKind", [
  z.object({ ...claimedV2Common, occurrenceKind: z.literal("followup_sweep") }).strict(),
  z.object({
    ...claimedV2Common,
    occurrenceKind: z.literal("warmup_nudge"),
    warmupNudgeIndex: z.number().int().min(1).max(4),
  }).strict(),
]).superRefine((value, context) => {
  if (value.expiresAt <= value.occurrenceAt || value.effectiveDueAt !== value.occurrenceAt) {
    context.addIssue({ code: "custom", path: ["effectiveDueAt"],
      message: "the effective due time is the durable occurrence time and precedes expiry" });
  }
  const cursorIds = Object.keys(value.sourceCursors);
  const bindingIds = Object.keys(value.cursorBindings);
  if (cursorIds.length !== bindingIds.length || cursorIds.some(id => !bindingIds.includes(id))) {
    context.addIssue({ code: "custom", path: ["cursorBindings"],
      message: "every projected cursor requires exactly one binding" });
  }
  const admissions = new Map(value.admittedSources.sources.map(source => [source.descriptor.id, source.binding]));
  for (const sourceId of cursorIds) {
    const admitted = admissions.get(sourceId);
    const bound = value.cursorBindings[sourceId];
    if (admitted === undefined || bound === undefined || !cursorBindingMatches(admitted, bound)) {
      context.addIssue({ code: "custom", path: ["sourceCursors", sourceId],
        message: "claim cursors must be admitted under the exact current binding" });
    }
  }
});
export const AgentSweepClaimResponseV2Schema = z.union([
  AgentSweepDeferResponseV2Schema, AgentSweepClaimedResponseV2Schema,
]);

export const AgentSweepDispatchedResponseV2Schema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
  decision: z.literal("dispatched"),
  occurrenceId: uuid,
  occurrenceKind: z.enum(["followup_sweep", "warmup_nudge"]),
  warmupNudgeIndex: z.number().int().min(1).max(4).nullable(),
  expiresAt: positiveSafeInteger,
  settingsRevision: positiveSafeInteger,
  sourceSnapshotRevision: positiveSafeInteger,
  sourceSnapshotDigest: sha256,
  authorization: z.union([cloudAuthorizationV11Schema, nativeAuthorizationV11Schema]),
}).strict().superRefine((value, context) => {
  const compute = value.authorization.kind === "cloud"
    ? value.authorization.budget.computeSeconds : value.authorization.limits.activeComputeSeconds;
  const warmup = value.occurrenceKind === "warmup_nudge";
  if (warmup !== (value.warmupNudgeIndex !== null)
    || compute !== (warmup ? AGENT_SWEEP_V11_LIMITS.warmupActiveComputeSeconds
      : AGENT_SWEEP_LIMITS.activeComputeSeconds)) {
    context.addIssue({ code: "custom", path: ["occurrenceKind"],
      message: "warm-up identity and compute budget must agree" });
  }
});
export const AgentSweepDispatchResponseV2Schema = z.union([
  AgentSweepDeferResponseV2Schema, AgentSweepDispatchedResponseV2Schema,
]);

const sourceOutcomeV2Common = {
  sourceId: AgentSourceIdSchema,
  binding: AgentSourceCursorBindingSchema,
  provenanceTags: AgentSourceTagListSchema,
  policyTags: AgentSourceTagListSchema,
};
const sourceEvidenceIdsV2 = z.array(z.string().check(utf16Min(6)).check(utf16Max(256)).regex(/^src:[A-Za-z0-9_-]+$/u)).max(64)
  .refine(items => new Set(items).size === items.length, "source evidence IDs must be unique");
export const AgentSweepSourceOutcomeV2Schema = z.discriminatedUnion("status", [
  z.object({
    ...sourceOutcomeV2Common,
    status: z.literal("ok"),
    evidenceIds: sourceEvidenceIdsV2,
  }).strict(),
  z.object({
    ...sourceOutcomeV2Common,
    status: z.literal("partial"),
    evidenceIds: sourceEvidenceIdsV2.refine(items => items.length > 0, "partial scans retain evidence"),
  }).strict(),
  z.object({
    ...sourceOutcomeV2Common,
    status: z.enum(["not_configured", "not_authorized", "unavailable", "failed", "budget_skipped"]),
    evidenceIds: z.tuple([]),
  }).strict(),
  z.object({
    ...sourceOutcomeV2Common,
    status: z.literal("policy_unsupported"),
    evidenceIds: z.tuple([]),
    unsupportedPolicyTags: AgentSourceTagListSchema.refine(tags => tags.length > 0,
      "unsupported policy tags are required"),
  }).strict(),
]);

export const AgentSweepSourceScanV2Schema = z.object({
  digest: sha256,
  sourceSnapshotDigest: sha256,
  cursorDeltas: AgentSourceCursorsSchema,
  sources: z.array(AgentSweepSourceOutcomeV2Schema).max(64),
}).strict().superRefine((value, context) => {
  const sourceIds = value.sources.map(source => source.sourceId);
  if (sourceIds.some((sourceId, index) => index > 0 && sourceIds[index - 1]! >= sourceId)) {
    context.addIssue({ code: "custom", path: ["sources"],
      message: "source scan entries must be sorted by unique ID" });
  }
  for (const sourceId of Object.keys(value.cursorDeltas)) {
    const outcome = value.sources.find(source => source.sourceId === sourceId);
    if (outcome === undefined || (outcome.status !== "ok" && outcome.status !== "partial")) {
      context.addIssue({ code: "custom", path: ["cursorDeltas", sourceId],
        message: "only a successful retained source outcome may advance its cursor" });
    }
  }
});
export type AgentSweepSourceScanV2 = z.infer<typeof AgentSweepSourceScanV2Schema>;

const settlementV2Common = {
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
  operation: z.literal("settle"),
  occurrenceId: uuid,
  leaseToken: uuid,
  resultFingerprint: sha256,
  usage: AgentSweepUsageV11Schema,
  scan: AgentSweepSourceScanV2Schema,
  ownerEventWatermark: AgentSweepOwnerEventWatermarkSchema.nullable(),
  commit: AgentSweepCommitBindingSchema,
};
export const AgentSweepSettleRequestV2Schema = z.discriminatedUnion("disposition", [
  z.object({ ...settlementV2Common, outcome: z.literal("answered"), disposition: z.literal("silent"),
    findingHashes: z.tuple([]), outbox: z.null() }).strict(),
  z.object({ ...settlementV2Common, outcome: z.literal("answered"), disposition: z.literal("offer"),
    urgency: z.enum(["normal", "harm_before_morning"]),
    findingHashes: z.array(sha256).max(3)
      .refine(items => new Set(items).size === items.length, "finding hashes must be unique"),
    outbox: z.object({ outboxId: uuid, bodySha256: sha256 }).strict() }).strict(),
  z.object({ ...settlementV2Common, outcome: z.enum(["failed", "stopped", "uncertain"]),
    disposition: z.literal("none"), findingHashes: z.tuple([]), outbox: z.null() }).strict(),
]);

export const AgentSweepSettlementAdmissionCheckV2Schema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
  admittedSources: AgentSourceAdmissionSnapshotSchema,
  settlement: AgentSweepSettleRequestV2Schema,
}).strict().superRefine((value, context) => {
  if (value.settlement.scan.sourceSnapshotDigest !== value.admittedSources.snapshotDigest) {
    context.addIssue({ code: "custom", path: ["settlement", "scan", "sourceSnapshotDigest"],
      message: "settlement must cite the occurrence's admitted source snapshot" });
  }
  const admissions = new Map(value.admittedSources.sources.map(source => [source.descriptor.id, source.binding]));
  for (const [index, outcome] of value.settlement.scan.sources.entries()) {
    const admitted = admissions.get(outcome.sourceId);
    if (admitted === undefined || !cursorBindingMatches(admitted, outcome.binding)) {
      context.addIssue({ code: "custom", path: ["settlement", "scan", "sources", index, "binding"],
        message: "settlement outcomes require the exact admitted binding" });
    }
  }
  for (const sourceId of Object.keys(value.settlement.scan.cursorDeltas)) {
    if (!admissions.has(sourceId)) {
      context.addIssue({ code: "custom", path: ["settlement", "scan", "cursorDeltas", sourceId],
        message: "settlement cannot advance an unadmitted source" });
    }
  }
});

export const AgentSweepSettlementResponseV2Schema = z.object({
  ...AgentSweepSettlementResponseSchema.shape,
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
  occurrenceKind: z.enum(["followup_sweep", "warmup_nudge"]),
  warmupNudgeIndex: z.number().int().min(1).max(4).optional(),
}).strict().superRefine((value, context) => {
  if ((value.occurrenceKind === "warmup_nudge") !== (value.warmupNudgeIndex !== undefined)) {
    context.addIssue({ code: "custom", path: ["warmupNudgeIndex"], message: "only nudges carry an index" });
  }
  if (value.disposition === "offer" && value.publication.state === "none") {
    context.addIssue({ code: "custom", path: ["publication"], message: "an offer is admitted or suppressed" });
  }
  if (value.disposition !== "offer" && value.publication.state !== "none") {
    context.addIssue({ code: "custom", path: ["publication"], message: "non-offer settlements do not publish" });
  }
});

export const AgentSweepReleaseRequestV2Schema = AgentSweepReleaseRequestV11Schema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
}).strict();
export const AgentSweepReleaseResponseV2Schema = z.union([
  z.object({
    profile: z.literal(AGENT_SWEEP_PROFILE_V2),
    decision: z.literal("released"),
    occurrenceId: uuid,
    occurrenceKind: z.literal("warmup_nudge"),
    warmupNudgeIndex: z.number().int().min(1).max(4),
    releaseCount: z.number().int().min(1).max(AGENT_SWEEP_V11_LIMITS.warmupReleaseLimit),
    retryAt: positiveSafeInteger,
  }).strict(),
  z.object({
    profile: z.literal(AGENT_SWEEP_PROFILE_V2),
    decision: z.literal("retired"),
    occurrenceId: uuid,
    occurrenceKind: z.literal("warmup_nudge"),
    warmupNudgeIndex: z.number().int().min(1).max(4),
    releaseCount: z.literal(AGENT_SWEEP_V11_LIMITS.warmupReleaseLimit),
    outcome: z.literal("uncertain"),
    disposition: z.literal("none"),
    receiptId: uuid,
    settingsRevision: positiveSafeInteger,
    nextDueAt: positiveSafeInteger,
    publication: z.object({ state: z.literal("none") }).strict(),
  }).strict(),
]);

export const AgentSweepCloudExecutorRequestV2Schema = z.union([
  AgentSweepClaimRequestV2Schema,
  AgentSweepDispatchRequestV2Schema,
  AgentSweepSettleRequestV2Schema.refine(value => value.commit.kind === "cloud",
    "cloud settlement requires cloud commit binding"),
  AgentSweepReleaseRequestV2Schema,
]);

export const AgentSweepNativeClaimEnvelopeV2Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  home: AgentHomeExecutorLeaseFenceSchema,
  request: AgentSweepClaimRequestV2Schema,
}).strict();
export const AgentSweepNativeActiveEnvelopeV2Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  fence: AgentHomeAuthorityFenceSchema,
  request: z.union([
    AgentSweepDispatchRequestV2Schema,
    AgentSweepSettleRequestV2Schema.refine(value => value.commit.kind === "native",
      "native settlement requires native commit binding"),
  ]),
}).strict().superRefine((value, context) => {
  if (value.fence.operation.kind !== "job" || value.fence.operation.id !== value.request.occurrenceId) {
    context.addIssue({ code: "custom", path: ["fence", "operation"],
      message: "native sweep authority is bound to the occurrence job" });
  }
});
export const AgentSweepNativeReleaseEnvelopeV2Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  home: AgentHomeExecutorLeaseFenceSchema,
  request: AgentSweepReleaseRequestV2Schema,
}).strict();
export const AgentSweepNativeExecutorEnvelopeV2Schema = z.union([
  AgentSweepNativeClaimEnvelopeV2Schema, AgentSweepNativeActiveEnvelopeV2Schema,
  AgentSweepNativeReleaseEnvelopeV2Schema,
]);

export function migrateLegacySourceWatermarks(watermarks: AgentSweepSourceWatermarks): AgentSourceCursors {
  const cursors: Record<string, string> = {};
  if (watermarks.googleMail !== null) cursors.google_mail = watermarks.googleMail;
  if (watermarks.googleCalendar !== null) cursors.google_calendar = watermarks.googleCalendar;
  if (watermarks.atumChats !== null) cursors.atum_chats = watermarks.atumChats;
  if (watermarks.conversation !== null) cursors.conversation = watermarks.conversation;
  if (watermarks.memory !== null) cursors.memory = watermarks.memory;
  return AgentSourceCursorsSchema.parse(cursors);
}

export function projectLegacySourceWatermarks(cursors: AgentSourceCursors): AgentSweepSourceWatermarks {
  return AgentSweepSourceWatermarksSchema.parse({
    googleMail: cursors.google_mail ?? null,
    googleCalendar: cursors.google_calendar ?? null,
    atumChats: cursors.atum_chats ?? null,
    conversation: cursors.conversation ?? null,
    memory: cursors.memory ?? null,
  });
}

export const AgentSweepLegacyProjectionV2Schema = z.object({
  profile: z.literal(AGENT_SWEEP_PROFILE_V2),
  sourceCursors: AgentSourceCursorsSchema,
  legacySourceWatermarks: AgentSweepSourceWatermarksSchema,
}).strict().superRefine((value, context) => {
  const expected = projectLegacySourceWatermarks(value.sourceCursors);
  if (JSON.stringify(value.legacySourceWatermarks) !== JSON.stringify(expected)) {
    context.addIssue({ code: "custom", path: ["legacySourceWatermarks"],
      message: "legacy projection is exactly the five frozen watermark keys" });
  }
});

/** Additive outcome-receipt minor over the frozen open-source `/2` profile. */
export const AgentSweepClaimRequestV21Schema = AgentSweepClaimRequestV2Schema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V21),
}).strict();
export const AgentSweepDispatchRequestV21Schema = AgentSweepDispatchRequestV2Schema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V21),
}).strict();
export const AgentSweepDeferResponseV21Schema = AgentSweepDeferResponseV2Schema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V21),
}).strict();
export const AgentSweepClaimedResponseV21Schema = z.union([
  AgentSweepClaimedResponseV2Schema.options[0].extend({ profile: z.literal(AGENT_SWEEP_PROFILE_V21) }).strict(),
  AgentSweepClaimedResponseV2Schema.options[1].extend({ profile: z.literal(AGENT_SWEEP_PROFILE_V21) }).strict(),
]);
export const AgentSweepClaimResponseV21Schema = z.union([
  AgentSweepDeferResponseV21Schema, AgentSweepClaimedResponseV21Schema,
]);
export const AgentSweepDispatchedResponseV21Schema = z.object({
  ...AgentSweepDispatchedResponseV2Schema.shape,
  profile: z.literal(AGENT_SWEEP_PROFILE_V21),
}).strict().superRefine((value, context) => {
  const compute = value.authorization.kind === "cloud"
    ? value.authorization.budget.computeSeconds : value.authorization.limits.activeComputeSeconds;
  const warmup = value.occurrenceKind === "warmup_nudge";
  if (warmup !== (value.warmupNudgeIndex !== null)
    || compute !== (warmup ? AGENT_SWEEP_V11_LIMITS.warmupActiveComputeSeconds
      : AGENT_SWEEP_LIMITS.activeComputeSeconds)) {
    context.addIssue({ code: "custom", path: ["occurrenceKind"],
      message: "warm-up identity and compute budget must agree" });
  }
});
export const AgentSweepDispatchResponseV21Schema = z.union([
  AgentSweepDeferResponseV21Schema, AgentSweepDispatchedResponseV21Schema,
]);

const settlementV21Common = {
  profile: z.literal(AGENT_SWEEP_PROFILE_V21),
  operation: z.literal("settle"),
  occurrenceId: uuid,
  leaseToken: uuid,
  resultFingerprint: sha256,
  usage: AgentSweepUsageV11Schema,
  scan: AgentSweepSourceScanV2Schema,
  ownerEventWatermark: AgentSweepOwnerEventWatermarkSchema.nullable(),
  commit: AgentSweepCommitBindingSchema,
  occurrenceOutcome: OccurrenceOutcomeReceiptSchema,
};
export const AgentSweepSettleRequestV21Schema = z.discriminatedUnion("disposition", [
  z.object({ ...settlementV21Common, outcome: z.literal("answered"), disposition: z.literal("silent"),
    findingHashes: z.tuple([]), outbox: z.null() }).strict(),
  z.object({ ...settlementV21Common, outcome: z.literal("answered"), disposition: z.literal("offer"),
    urgency: z.enum(["normal", "harm_before_morning"]),
    findingHashes: z.array(sha256).max(3)
      .refine(items => new Set(items).size === items.length, "finding hashes must be unique"),
    outbox: z.object({ outboxId: uuid, bodySha256: sha256 }).strict() }).strict(),
  z.object({ ...settlementV21Common, outcome: z.enum(["failed", "stopped", "uncertain"]),
    disposition: z.literal("none"), findingHashes: z.tuple([]), outbox: z.null() }).strict(),
]).superRefine((value, context) => {
  const expected = value.outcome === "answered" ? value.disposition : value.outcome;
  if (value.occurrenceOutcome.disposition !== expected) {
    context.addIssue({ code: "custom", path: ["occurrenceOutcome", "disposition"],
      message: "receipt disposition must match the sweep settlement" });
  }
});
export type AgentSweepSettleRequestV21 = z.infer<typeof AgentSweepSettleRequestV21Schema>;

export const AgentSweepSettlementResponseV21Schema = z.object({
  ...AgentSweepSettlementResponseSchema.shape,
  profile: z.literal(AGENT_SWEEP_PROFILE_V21),
  occurrenceKind: z.enum(["followup_sweep", "warmup_nudge"]),
  warmupNudgeIndex: z.number().int().min(1).max(4).optional(),
  occurrenceOutcome: OccurrenceOutcomeReceiptSchema,
}).strict().superRefine((value, context) => {
  if ((value.occurrenceKind === "warmup_nudge") !== (value.warmupNudgeIndex !== undefined)) {
    context.addIssue({ code: "custom", path: ["warmupNudgeIndex"], message: "only nudges carry an index" });
  }
  if (value.disposition === "offer" && value.publication.state === "none") {
    context.addIssue({ code: "custom", path: ["publication"], message: "an offer is admitted or suppressed" });
  }
  if (value.disposition !== "offer" && value.publication.state !== "none") {
    context.addIssue({ code: "custom", path: ["publication"], message: "non-offer settlements do not publish" });
  }
  const expected = value.outcome === "answered" ? value.disposition : value.outcome;
  if (value.occurrenceOutcome.disposition !== expected) {
    context.addIssue({ code: "custom", path: ["occurrenceOutcome", "disposition"],
      message: "receipt disposition must match the sweep settlement" });
  }
});
export type AgentSweepSettlementResponseV21 = z.infer<typeof AgentSweepSettlementResponseV21Schema>;

export const AgentSweepReleaseRequestV21Schema = AgentSweepReleaseRequestV2Schema.extend({
  profile: z.literal(AGENT_SWEEP_PROFILE_V21),
}).strict();
export const AgentSweepReleaseResponseV21Schema = z.union([
  AgentSweepReleaseResponseV2Schema.options[0].extend({ profile: z.literal(AGENT_SWEEP_PROFILE_V21) }).strict(),
  AgentSweepReleaseResponseV2Schema.options[1].extend({ profile: z.literal(AGENT_SWEEP_PROFILE_V21) }).strict(),
]);

export const AgentSweepCloudExecutorRequestV21Schema = z.union([
  AgentSweepClaimRequestV21Schema,
  AgentSweepDispatchRequestV21Schema,
  AgentSweepSettleRequestV21Schema.refine(value => value.commit.kind === "cloud",
    "cloud settlement requires cloud commit binding"),
  AgentSweepReleaseRequestV21Schema,
]);
export const AgentSweepNativeClaimEnvelopeV21Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  home: AgentHomeExecutorLeaseFenceSchema,
  request: AgentSweepClaimRequestV21Schema,
}).strict();
export const AgentSweepNativeActiveEnvelopeV21Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  fence: AgentHomeAuthorityFenceSchema,
  request: z.union([
    AgentSweepDispatchRequestV21Schema,
    AgentSweepSettleRequestV21Schema.refine(value => value.commit.kind === "native",
      "native settlement requires native commit binding"),
  ]),
}).strict().superRefine((value, context) => {
  if (value.fence.operation.kind !== "job" || value.fence.operation.id !== value.request.occurrenceId) {
    context.addIssue({ code: "custom", path: ["fence", "operation"],
      message: "native sweep authority is bound to the occurrence job" });
  }
});
export const AgentSweepNativeReleaseEnvelopeV21Schema = z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  home: AgentHomeExecutorLeaseFenceSchema,
  request: AgentSweepReleaseRequestV21Schema,
}).strict();
export const AgentSweepNativeExecutorEnvelopeV21Schema = z.union([
  AgentSweepNativeClaimEnvelopeV21Schema, AgentSweepNativeActiveEnvelopeV21Schema,
  AgentSweepNativeReleaseEnvelopeV21Schema,
]);

/** N6b2: null armId discovers the active admission after loss of local journals. */
export const AgentSweepRecoveryRequestSchema = z.object({
  profile: z.literal("atum.agent-sweep-recovery/1"), operation: z.literal("recover"),
  leaseToken: z.string().uuid(), armId: z.string().uuid().nullable(),
}).strict();
export const AgentSweepRecoveryResponseSchema = z.object({
  profile: z.literal("atum.agent-sweep-recovery/1"), agentPrincipal: z.string().uuid(),
  recovery: z.object({
    admission: AgentSweepAnyClaimResponseSchema.refine(v => v.decision === "claimed"),
    expiresAt: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
    dispatchState: z.enum(["claimed", "dispatched", "completed", "skipped"]),
    fire: ControllerJobDefinitionSchema.safeExtend({
      arm: ControllerJobArmSchema.extend({ state: z.literal("fired") }).strict(),
    }).strict(),
  }).strict().nullable(),
}).strict();
