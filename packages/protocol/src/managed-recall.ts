import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

/**
 * Shell transport for one already-bound managed-brain retrieval.
 *
 * The bearer/path authority supplies the account and verifies agentPrincipal.
 * Neither an account selector nor brain credentials belong on this wire.
 */
export const MANAGED_RECALL_LIMITS = Object.freeze({
  maxItems: 5,
  maxContentBytes: 1_536,
  maxQueryChars: 2_048,
  totalBudgetMs: 800,
} as const);

const maxSafeInteger = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positiveSafeInteger = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const uuid = z.string().regex(/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u);
const sha256 = z.string().regex(/^[0-9a-f]{64}$/u);
const loneSurrogate = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/u;

function unicodeString(minimum: number, maximum: number) {
  return z.string().superRefine((value, context) => {
    const length = Array.from(value).length;
    if (length < minimum || length > maximum || loneSurrogate.test(value)) {
      context.addIssue({ code: "custom", message: "invalid bounded Unicode string" });
    }
  });
}

const asciiRef = z.string().min(1).check(utf16Max(1_024)).regex(/^[!-~]+$/u);
const roomId = z.string().check(utf16Min(2)).check(utf16Max(1_024)).regex(/^![!-~]+$/u);
const eventId = z.string().check(utf16Min(2)).check(utf16Max(1_024)).regex(/^\$[!-~]+$/u);

export const ManagedRecallAudienceSchema = z.object({
  class: z.enum(["private_owner", "background_private"]),
}).strict();

export const ManagedRecallSourceKindSchema = z.enum([
  "assistant_chat",
  "human_dm",
  "human_group",
  "app_exchange",
  "drive_file",
  "native_memory",
  "owner_statement",
]);

export const ManagedRecallFiltersSchema = z.object({
  sourceKinds: z.array(ManagedRecallSourceKindSchema).min(1).max(7)
    .refine((values) => new Set(values).size === values.length, "source kinds must be unique")
    .optional(),
  since: maxSafeInteger.optional(),
  until: maxSafeInteger.optional(),
}).strict().superRefine((value, context) => {
  if (value.since !== undefined && value.until !== undefined && value.since > value.until) {
    context.addIssue({ code: "custom", path: ["until"], message: "until precedes since" });
  }
});

export const ManagedRecallRequestSchema = z.object({
  requestId: uuid,
  audience: ManagedRecallAudienceSchema,
  agentPrincipal: uuid,
  query: unicodeString(1, MANAGED_RECALL_LIMITS.maxQueryChars),
  limits: z.object({
    maxItems: z.number().int().min(1).max(MANAGED_RECALL_LIMITS.maxItems),
    maxContentBytes: z.number().int().min(1).max(MANAGED_RECALL_LIMITS.maxContentBytes),
  }).strict(),
  filters: ManagedRecallFiltersSchema.optional(),
}).strict();

export const ManagedRecallCitationSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("matrix_event"), roomId, eventId }).strict(),
  z.object({ kind: z.literal("drive_file"), fileId: asciiRef, version: asciiRef }).strict(),
  z.object({ kind: z.literal("memory"), agentPrincipal: uuid, revision: positiveSafeInteger }).strict(),
]);

const sourceRef = z.object({
  kind: ManagedRecallSourceKindSchema,
  id: asciiRef,
  agentPrincipal: uuid.optional(),
}).strict();

const objectRef = z.object({
  kind: z.enum(["message", "edit", "redaction", "file_version", "memory_revision"]),
  id: asciiRef,
  revision: positiveSafeInteger,
}).strict();

const author = z.object({
  kind: z.enum(["owner", "human", "agent", "app"]),
  id: asciiRef,
}).strict();

const scope = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("private") }).strict(),
  z.object({ kind: z.literal("room"), roomId }).strict(),
]);

export const ManagedRecallEvidenceSchema = z.object({
  evidenceId: uuid,
  source: sourceRef,
  object: objectRef,
  author,
  eventTime: maxSafeInteger,
  observedTime: maxSafeInteger,
  policyEpoch: positiveSafeInteger,
  scope,
  epistemic: z.enum([
    "statement",
    "question",
    "quotation",
    "proposal",
    "decision",
    "commitment",
    "correction",
    "unknown",
  ]),
  derivation: z.object({
    parents: z.array(uuid).max(32)
      .refine((values) => new Set(values).size === values.length, "parents must be unique"),
    sourceRefs: z.array(objectRef).max(32),
  }).strict(),
  digest: sha256,
  citation: ManagedRecallCitationSchema,
  content: unicodeString(0, 8_192),
  untrustedInput: z.literal(true),
  expiresAt: maxSafeInteger.optional(),
  provenance: z.object({ google: z.literal(true) }).strict().optional(),
}).strict();

const coverageReason = z.enum([
  "google_fence",
  "cloud_access_ended",
  "owner_paused",
  "keys_missing",
  "backfill_pending",
  "unsupported_media",
  "service_unavailable",
  "device_offline",
  "excluded_by_owner",
  "temporary_conversation",
]);

export const ManagedRecallCoverageSchema = z.object({
  source: sourceRef,
  state: z.enum(["ready", "catching_up", "partial", "offline", "excluded", "needs_keys", "paused", "error"]),
  reasons: z.array(coverageReason).max(10)
    .refine((values) => new Set(values).size === values.length, "coverage reasons must be unique"),
  asOf: maxSafeInteger,
  processedThrough: maxSafeInteger.optional(),
  backfill: z.object({
    priorityWindowDays: z.literal(30),
    complete: z.boolean(),
    oldestIndexedAt: maxSafeInteger.optional(),
  }).strict().optional(),
}).strict().superRefine((value, context) => {
  if (value.state === "ready" ? value.reasons.length !== 0 : value.reasons.length === 0) {
    context.addIssue({ code: "custom", path: ["reasons"], message: "coverage state and reasons disagree" });
  }
});

const successfulResponse = z.object({
  requestId: uuid,
  audience: ManagedRecallAudienceSchema,
  status: z.enum(["ok", "degraded"]),
  items: z.array(ManagedRecallEvidenceSchema).max(MANAGED_RECALL_LIMITS.maxItems),
  coverage: z.array(ManagedRecallCoverageSchema).max(200),
  contentBytes: z.number().int().min(0).max(MANAGED_RECALL_LIMITS.maxContentBytes),
}).strict();

const unavailableResponse = z.object({
  requestId: uuid,
  audience: ManagedRecallAudienceSchema,
  status: z.literal("unavailable"),
  items: z.tuple([]),
  coverage: z.array(ManagedRecallCoverageSchema).max(200),
  contentBytes: z.literal(0),
  errors: z.array(z.enum([
    "service_unavailable",
    "index_unavailable",
    "model_unavailable",
    "key_unavailable",
    "timeout",
  ])).min(1).max(5).refine((values) => new Set(values).size === values.length, "errors must be unique"),
}).strict();

export const ManagedRecallResponseSchema = z.discriminatedUnion("status", [
  successfulResponse,
  unavailableResponse,
]).superRefine((value, context) => {
  if (value.status === "unavailable") return;
  const encoder = new TextEncoder();
  const bytes = value.items.reduce((total, item) => total + encoder.encode(item.content).byteLength, 0);
  if (bytes !== value.contentBytes) {
    context.addIssue({ code: "custom", path: ["contentBytes"], message: "content byte count does not match items" });
  }
});

export const ManagedRecallErrorResponseSchema = z.object({
  error: z.enum(["invalid", "unavailable"]),
}).strict();

export type ManagedRecallAudience = z.infer<typeof ManagedRecallAudienceSchema>;
export type ManagedRecallRequest = z.infer<typeof ManagedRecallRequestSchema>;
export type ManagedRecallResponse = z.infer<typeof ManagedRecallResponseSchema>;
export type ManagedRecallErrorResponse = z.infer<typeof ManagedRecallErrorResponseSchema>;

/** Validate the response's cross-message bindings, not only its standalone shape. */
export function parseManagedRecallResponse(value: unknown, request: ManagedRecallRequest): ManagedRecallResponse {
  const parsed = ManagedRecallResponseSchema.parse(value);
  if (parsed.requestId !== request.requestId || parsed.audience.class !== request.audience.class
    || parsed.items.length > request.limits.maxItems || parsed.contentBytes > request.limits.maxContentBytes) {
    throw new z.ZodError([{
      code: "custom",
      path: [],
      message: "response does not match its request",
      input: value,
    }]);
  }
  return parsed;
}

/**
 * `atum.awareness/2` is additive: the exports above remain the v1 transport.
 * V2 binds every run to external privacy authority and adds lineage without
 * changing the frozen v1 envelope or citation schemas.
 */
export const MANAGED_RECALL_V2_PROFILE = "atum.awareness/2" as const;
export const MANAGED_RECALL_RUN_V2_PROFILE = "atum.awareness-run/2" as const;

export const ManagedRecallControlSnapshotSchema = z.object({
  state: z.enum(["on", "off", "forgotten"]),
  revision: positiveSafeInteger,
  policyGeneration: positiveSafeInteger,
  keyGeneration: positiveSafeInteger,
  serviceGeneration: positiveSafeInteger,
}).strict();

const controlCounters = ["revision", "policyGeneration", "keyGeneration", "serviceGeneration"] as const;

export const ManagedRecallOwnerSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("personal"), ownerPrincipal: uuid }).strict(),
  z.object({ kind: z.literal("company"), companyId: uuid }).strict(),
]);

export const ManagedRecallV2AudienceSchema = z.discriminatedUnion("class", [
  z.object({ class: z.literal("private_owner"), ownerPrincipal: uuid }).strict(),
  z.object({ class: z.literal("background_private"), ownerPrincipal: uuid }).strict(),
  z.object({ class: z.literal("company_channel"), companyId: uuid, channelId: uuid }).strict(),
]);

export const ManagedRecallEmbeddingPolicySchema = z.discriminatedUnion("mode", [
  z.object({ mode: z.literal("keyword"), billable: z.literal(false), fallback: z.literal("keyword") }).strict(),
  z.object({
    mode: z.literal("metered"),
    billable: z.literal(true),
    meterContract: z.literal("atum.brain-embedding-meter/2"),
    providerRoute: z.literal("openrouter:baai/bge-m3"),
    dimensions: z.literal(1_024),
    payerClass: z.literal("account"),
    approvedCeilingMicroProtons: z.number().int().min(1).max(500_000_000),
    noticeRevision: positiveSafeInteger,
    fallback: z.literal("keyword"),
  }).strict(),
]);

const admittedControlSnapshot = ManagedRecallControlSnapshotSchema.extend({ state: z.literal("on") }).strict();
const runBindingBase = {
  profile: z.literal(MANAGED_RECALL_RUN_V2_PROFILE),
  runId: uuid,
  agentPrincipal: uuid,
  sessionId: uuid,
  capabilityVersion: z.literal(MANAGED_RECALL_V2_PROFILE),
  capabilityDigest: sha256,
  control: admittedControlSnapshot,
  embedding: ManagedRecallEmbeddingPolicySchema,
};

const personalRunBinding = z.object({
  ...runBindingBase,
  owner: z.object({ kind: z.literal("personal"), ownerPrincipal: uuid }).strict(),
  audience: z.discriminatedUnion("class", [
    z.object({ class: z.literal("private_owner"), ownerPrincipal: uuid }).strict(),
    z.object({ class: z.literal("background_private"), ownerPrincipal: uuid }).strict(),
  ]),
}).strict().superRefine((value, context) => {
  if (value.owner.ownerPrincipal !== value.audience.ownerPrincipal) {
    context.addIssue({ code: "custom", path: ["audience", "ownerPrincipal"], message: "audience owner does not match run owner" });
  }
});

const companyRunBinding = z.object({
  ...runBindingBase,
  owner: z.object({ kind: z.literal("company"), companyId: uuid }).strict(),
  audience: z.object({ class: z.literal("company_channel"), companyId: uuid, channelId: uuid }).strict(),
}).strict().superRefine((value, context) => {
  if (value.owner.companyId !== value.audience.companyId) {
    context.addIssue({ code: "custom", path: ["audience", "companyId"], message: "audience company does not match run owner" });
  }
});

export const ManagedRecallRunBindingSchema = z.union([personalRunBinding, companyRunBinding]);

export const ManagedRecallEvidenceLineageSchema = z.discriminatedUnion("kind", [
  z.object({
    kind: z.literal("personal"),
    ownerPrincipal: uuid,
    sourcePolicyGeneration: positiveSafeInteger,
  }).strict(),
  z.object({
    kind: z.literal("company"),
    companyId: uuid,
    sourcePolicyGeneration: positiveSafeInteger,
    membershipGeneration: positiveSafeInteger,
    sourceAudience: z.object({ kind: z.literal("company_channel"), channelId: uuid }).strict(),
  }).strict(),
]);

export const ManagedRecallV2EvidenceSchema = ManagedRecallEvidenceSchema.extend({
  lineage: ManagedRecallEvidenceLineageSchema,
}).strict();

export const ManagedRecallV2ToolArgsSchema = z.object({
  query: unicodeString(1, MANAGED_RECALL_LIMITS.maxQueryChars),
  limit: z.number().int().min(1).max(MANAGED_RECALL_LIMITS.maxItems),
  filters: ManagedRecallFiltersSchema.optional(),
}).strict();

export const ManagedRecallV2RequestSchema = z.object({
  requestId: uuid,
  binding: ManagedRecallRunBindingSchema,
  query: unicodeString(1, MANAGED_RECALL_LIMITS.maxQueryChars),
  limits: z.object({
    maxItems: z.number().int().min(1).max(MANAGED_RECALL_LIMITS.maxItems),
    maxContentBytes: z.number().int().min(1).max(MANAGED_RECALL_LIMITS.maxContentBytes),
  }).strict(),
  filters: ManagedRecallFiltersSchema.optional(),
}).strict();

const successfulV2Response = z.object({
  requestId: uuid,
  runId: uuid,
  capabilityVersion: z.literal(MANAGED_RECALL_V2_PROFILE),
  status: z.enum(["ok", "degraded"]),
  items: z.array(ManagedRecallV2EvidenceSchema).max(MANAGED_RECALL_LIMITS.maxItems),
  coverage: z.array(ManagedRecallCoverageSchema).max(200),
  contentBytes: z.number().int().min(0).max(MANAGED_RECALL_LIMITS.maxContentBytes),
}).strict();

const unavailableV2Response = z.object({
  requestId: uuid,
  runId: uuid,
  capabilityVersion: z.literal(MANAGED_RECALL_V2_PROFILE),
  status: z.literal("unavailable"),
  items: z.tuple([]),
  coverage: z.array(ManagedRecallCoverageSchema).max(200),
  contentBytes: z.literal(0),
  errors: z.array(z.enum([
    "service_unavailable",
    "index_unavailable",
    "model_unavailable",
    "key_unavailable",
    "timeout",
  ])).min(1).max(5).refine((values) => new Set(values).size === values.length, "errors must be unique"),
}).strict();

export const ManagedRecallV2ResponseSchema = z.discriminatedUnion("status", [
  successfulV2Response,
  unavailableV2Response,
]).superRefine((value, context) => {
  if (value.status === "unavailable") return;
  const encoder = new TextEncoder();
  const bytes = value.items.reduce((total, item) => total + encoder.encode(item.content).byteLength, 0);
  if (bytes !== value.contentBytes) {
    context.addIssue({ code: "custom", path: ["contentBytes"], message: "content byte count does not match items" });
  }
});

export const ManagedRecallControlAdvanceSchema = z.object({
  owner: ManagedRecallOwnerSchema,
  previous: ManagedRecallControlSnapshotSchema,
  current: ManagedRecallControlSnapshotSchema,
}).strict().superRefine((value, context) => {
  if (value.current.revision <= value.previous.revision) {
    context.addIssue({ code: "custom", path: ["current", "revision"], message: "control revision must strictly advance" });
  }
  for (const field of controlCounters.slice(1)) {
    if (value.current[field] < value.previous[field]) {
      context.addIssue({ code: "custom", path: ["current", field], message: `${field} cannot regress` });
    }
  }
  if (value.previous.state === "forgotten" && value.current.state !== "forgotten") {
    context.addIssue({ code: "custom", path: ["current", "state"], message: "forgotten is terminal" });
  }
});

export const ManagedRecallControlCommandSchema = z.object({
  profile: z.literal("atum.awareness-control/2"),
  requestId: uuid,
  expectedRevision: positiveSafeInteger,
  action: z.enum(["on", "off"]),
}).strict();

export const ManagedRecallForgetCommandSchema = z.object({
  profile: z.literal("atum.awareness-control/2"),
  requestId: uuid,
  expectedRevision: positiveSafeInteger,
  action: z.literal("forget"),
  target: z.discriminatedUnion("kind", [
    z.object({ kind: z.literal("fact"), evidenceId: uuid }).strict(),
    z.object({ kind: z.literal("source"), source: sourceRef }).strict(),
  ]),
}).strict();

export const ManagedRecallTerminalEraseCommandSchema = z.object({
  profile: z.literal("atum.awareness-control/2"),
  requestId: uuid,
  expectedRevision: positiveSafeInteger,
  action: z.literal("terminal_erase"),
  confirmation: z.literal("terminal"),
}).strict();

export const ManagedRecallInvalidationEventSchema = z.object({
  profile: z.literal("atum.awareness-invalidation/2"),
  eventId: uuid,
  owner: ManagedRecallOwnerSchema,
  cause: z.enum([
    "off",
    "fact_forget",
    "source_forget",
    "terminal_erase",
    "policy_changed",
    "key_changed",
    "service_changed",
    "membership_revoked",
    "source_visibility_changed",
  ]),
  target: z.discriminatedUnion("kind", [
    z.object({ kind: z.literal("account") }).strict(),
    z.object({ kind: z.literal("session"), sessionId: uuid }).strict(),
    z.object({ kind: z.literal("source"), source: sourceRef }).strict(),
    z.object({ kind: z.literal("evidence"), evidenceId: uuid }).strict(),
  ]),
  control: ManagedRecallControlSnapshotSchema,
  occurredAt: maxSafeInteger,
}).strict().superRefine((value, context) => {
  if (value.cause === "off" && value.control.state !== "off") {
    context.addIssue({ code: "custom", path: ["control", "state"], message: "Off invalidation must carry Off control" });
  }
  if (value.cause === "terminal_erase" && value.control.state !== "forgotten") {
    context.addIssue({ code: "custom", path: ["control", "state"], message: "terminal erase must carry Forgotten control" });
  }
});

const purgeOperation = z.discriminatedUnion("operationKind", [
  z.object({
    operationKind: z.literal("fact_forget"),
    target: z.object({ kind: z.literal("fact"), evidenceId: uuid }).strict(),
  }).strict(),
  z.object({
    operationKind: z.literal("source_forget"),
    target: z.object({ kind: z.literal("source"), source: sourceRef }).strict(),
  }).strict(),
  z.object({
    operationKind: z.literal("terminal_erase"),
    target: z.object({ kind: z.literal("account"), owner: ManagedRecallOwnerSchema }).strict(),
  }).strict(),
]);

const purgeReceiptBase = {
  profile: z.literal("atum.awareness-purge/2"),
  purgeId: uuid,
  owner: ManagedRecallOwnerSchema,
  operation: purgeOperation,
  suppressionRecordedAt: maxSafeInteger,
  purgeBy: maxSafeInteger,
  updatedAt: maxSafeInteger,
  recallBlocked: z.literal(true),
};
const unprovenReceipt = (state: "recorded" | "active_purge_pending") => z.object({
  ...purgeReceiptBase,
  state: z.literal(state),
  activeStorage: z.literal("pending"),
  recoverableCopies: z.literal("not_proven"),
  physicalPurge: z.literal("not_proven"),
  complete: z.literal(false),
}).strict();

export const ManagedRecallPurgeReceiptSchema = z.union([
  unprovenReceipt("recorded"),
  unprovenReceipt("active_purge_pending"),
  z.object({ ...purgeReceiptBase, state: z.literal("active_purged"), activeStorage: z.literal("purged"), recoverableCopies: z.literal("not_proven"), physicalPurge: z.literal("not_proven"), complete: z.literal(false) }).strict(),
  z.object({ ...purgeReceiptBase, state: z.literal("recoverable_copies_pending"), activeStorage: z.literal("purged"), recoverableCopies: z.literal("pending"), physicalPurge: z.literal("not_proven"), complete: z.literal(false) }).strict(),
  z.object({
    ...purgeReceiptBase,
    state: z.literal("blocked"),
    activeStorage: z.enum(["pending", "purged"]),
    recoverableCopies: z.enum(["not_proven", "pending"]),
    physicalPurge: z.literal("not_proven"),
    complete: z.literal(false),
    blocker: z.enum(["device_offline", "backup_retention", "wal_retention", "replica_retention", "archive_retention", "inventory_unavailable", "purge_failed"]),
  }).strict(),
  z.object({ ...purgeReceiptBase, state: z.literal("complete"), activeStorage: z.literal("purged"), recoverableCopies: z.literal("purged"), physicalPurge: z.literal("verified"), complete: z.literal(true) }).strict(),
]).superRefine((value, context) => {
  if (value.purgeBy > value.suppressionRecordedAt + 86_400_000) {
    context.addIssue({ code: "custom", path: ["purgeBy"], message: "purge deadline exceeds 24 hours" });
  }
  if (value.updatedAt < value.suppressionRecordedAt) {
    context.addIssue({ code: "custom", path: ["updatedAt"], message: "receipt predates suppression" });
  }
  if (value.operation.operationKind === "terminal_erase" && !sameRecallOwner(value.owner, value.operation.target.owner)) {
    context.addIssue({ code: "custom", path: ["operation", "target", "owner"], message: "terminal erase owner mismatch" });
  }
});

function sameRecallOwner(left: z.infer<typeof ManagedRecallOwnerSchema>, right: z.infer<typeof ManagedRecallOwnerSchema>): boolean {
  return left.kind === right.kind && (left.kind === "personal"
    ? left.ownerPrincipal === (right.kind === "personal" ? right.ownerPrincipal : undefined)
    : left.companyId === (right.kind === "company" ? right.companyId : undefined));
}

function snapshotDoesNotRegress(current: ManagedRecallControlSnapshot, previous: ManagedRecallControlSnapshot): boolean {
  return controlCounters.every((field) => current[field] >= previous[field]);
}

function snapshotIsNewer(current: ManagedRecallControlSnapshot, previous: ManagedRecallControlSnapshot): boolean {
  return snapshotDoesNotRegress(current, previous)
    && controlCounters.some((field) => current[field] > previous[field]);
}

export type ManagedRecallControlSnapshot = z.infer<typeof ManagedRecallControlSnapshotSchema>;
export type ManagedRecallRunBinding = z.infer<typeof ManagedRecallRunBindingSchema>;
export type ManagedRecallV2Request = z.infer<typeof ManagedRecallV2RequestSchema>;
export type ManagedRecallV2Response = z.infer<typeof ManagedRecallV2ResponseSchema>;
export type ManagedRecallInvalidationEvent = z.infer<typeof ManagedRecallInvalidationEventSchema>;
export type ManagedRecallPurgeReceipt = z.infer<typeof ManagedRecallPurgeReceiptSchema>;

/** Validate response bindings and company-lineage containment for one v2 run. */
export function parseManagedRecallV2Response(value: unknown, request: ManagedRecallV2Request): ManagedRecallV2Response {
  const parsed = ManagedRecallV2ResponseSchema.parse(value);
  if (parsed.requestId !== request.requestId || parsed.runId !== request.binding.runId
    || parsed.capabilityVersion !== request.binding.capabilityVersion
    || parsed.items.length > request.limits.maxItems || parsed.contentBytes > request.limits.maxContentBytes) {
    throw new z.ZodError([{ code: "custom", path: [], message: "response does not match its bound request", input: value }]);
  }
  if (request.binding.owner.kind === "company" && parsed.status !== "unavailable") {
    if (request.binding.audience.class !== "company_channel") {
      throw new z.ZodError([{ code: "custom", path: ["binding", "audience"], message: "company run lacks a company audience", input: request }]);
    }
    const companyId = request.binding.owner.companyId;
    const channelId = request.binding.audience.channelId;
    if (parsed.items.some((item) => item.lineage.kind !== "company"
      || item.lineage.companyId !== companyId || item.lineage.sourceAudience.channelId !== channelId)) {
      throw new z.ZodError([{ code: "custom", path: ["items"], message: "company evidence escaped its bound lineage", input: value }]);
    }
  } else if (request.binding.owner.kind === "personal" && parsed.status !== "unavailable") {
    const ownerPrincipal = request.binding.owner.ownerPrincipal;
    if (parsed.items.some((item) => item.lineage.kind === "personal"
      && item.lineage.ownerPrincipal !== ownerPrincipal)) {
      throw new z.ZodError([{ code: "custom", path: ["items"], message: "personal evidence escaped its bound owner", input: value }]);
    }
  }
  return parsed;
}

/** Validate an authority event against the exact run it cancels. */
export function parseManagedRecallInvalidation(value: unknown, binding: ManagedRecallRunBinding): ManagedRecallInvalidationEvent {
  const parsed = ManagedRecallInvalidationEventSchema.parse(value);
  if (!sameRecallOwner(parsed.owner, binding.owner)
    || (parsed.target.kind === "session" && parsed.target.sessionId !== binding.sessionId)
    || !snapshotIsNewer(parsed.control, binding.control)) {
    throw new z.ZodError([{ code: "custom", path: [], message: "invalidation does not supersede its bound run", input: value }]);
  }
  return parsed;
}

const purgeTransitions = new Set([
  "recorded:active_purge_pending",
  "recorded:active_purged",
  "active_purge_pending:active_purged",
  "active_purge_pending:blocked",
  "blocked:active_purge_pending",
  "blocked:recoverable_copies_pending",
  "active_purged:recoverable_copies_pending",
  "active_purged:complete",
  "recoverable_copies_pending:complete",
  "recoverable_copies_pending:blocked",
]);

/** Enforce the frozen monotonic purge-receipt state machine. */
export function parseManagedRecallPurgeTransition(previous: ManagedRecallPurgeReceipt, value: unknown): ManagedRecallPurgeReceipt {
  const prior = ManagedRecallPurgeReceiptSchema.parse(previous);
  const current = ManagedRecallPurgeReceiptSchema.parse(value);
  if (current.purgeId !== prior.purgeId || !sameRecallOwner(current.owner, prior.owner)
    || current.suppressionRecordedAt !== prior.suppressionRecordedAt
    || JSON.stringify(current.operation) !== JSON.stringify(prior.operation)
    || (prior.activeStorage === "purged" && current.activeStorage !== "purged")
    || (prior.recoverableCopies === "pending" && current.recoverableCopies === "not_proven")
    || !purgeTransitions.has(`${prior.state}:${current.state}`)) {
    throw new z.ZodError([{ code: "custom", path: [], message: "invalid purge receipt transition", input: value }]);
  }
  return current;
}
