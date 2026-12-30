import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import { OccurrenceOutcomeReceiptSchema } from "./occurrence-outcome.js";

/**
 * `atum.agent-home/1` — the controller `agent` resource: the per-agent FIFO queue, the durable
 * home generation pointer, the status outbox, the S3 object layout, the home manifest and the
 * hydration allowlist (S1 build plan §3.5; frozen in `spec/agent-home/v1`).
 *
 * One writer, one queue per agent. `commit` runs the pointer update, its history, the outbox row
 * and the invocation `complete` in one DA transaction, fenced by the lease term and the expected
 * home generation. An occurrence may instead commit with the negotiated silent-delivery profile;
 * ordinary turns and all other occurrence outcomes still publish through the outbox. These schemas
 * mirror the pack.
 */
export const AGENT_HOME_PROFILE = "atum.agent-home/1" as const;
export const AGENT_HOME_LIVENESS_PROFILE = "atum.agent-home/1.5" as const;
export const AGENT_HOME_DAILY_CAP_PROFILE = "atum.agent-home/1.7" as const;
export const AGENT_HOME_SILENT_DELIVERY_PROFILE = "atum.agent-home/1.8" as const;
export const AGENT_HOME_OCCURRENCE_OUTCOME_PROFILE = "atum.agent-home/1.9" as const;

export const AGENT_QUEUE_LIMITS = {
  liveItemsPerAgent: 100, liveItemsPerOwner: 200, claimMs: 120_000, claimHeartbeatMs: 30_000,
} as const;
export const AGENT_HOME_CAPS = { maxBytes: 2_147_483_648, maxFiles: 20_000, maxPathBytes: 512 } as const;

export const STATUS_CODES = [
  "stopped", "failed", "deadline", "couldnt_confirm", "unfunded", "trial_expired", "queue_full",
  "memory_not_saved", "couldnt_verify_mac", "resuming_on_device", "attachment_unsupported", "thread_unsupported",
  "saved_to_drive", "saved_as_copy", "save_unconfirmed", "reply_unreadable",
  "turn_limit", "reminder_missed", "stuck", "access_final", "daily_cap", "daily_cap_warning",
] as const;
export const QUEUE_STATES = ["queued", "waiting_device", "taken", "done", "dropped"] as const;
export const AGENT_HOME_REASONS = [
  "invalid", "not_eligible", "stale_term", "stale_generation", "queue_full", "not_taken", "already_dispatched", "wrong_state",
] as const;

export const StatusCodeSchema = z.enum(STATUS_CODES);
export type StatusCode = z.infer<typeof StatusCodeSchema>;
export const QueueStateSchema = z.enum(QUEUE_STATES);
export type QueueState = z.infer<typeof QueueStateSchema>;

const uuidSchema = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const sha256HexSchema = z.string().regex(/^[0-9a-f]{64}$/u);
const b64uSha256Schema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const roomIdSchema = z.string().check(utf16Min(2)).check(utf16Max(1_024)).regex(/^![!-~]+$/u);
const eventIdSchema = z.string().check(utf16Min(2)).check(utf16Max(1_024)).regex(/^[$][!-~]+$/u);
const deviceIdSchema = z.string().min(1).check(utf16Max(255)).regex(/^[!-~]+$/u);
const digestSchema = z.string().regex(/^sha256:[0-9a-f]{64}$/u);
const timestampSchema = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const seqSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const generationSchema = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);

export const QueueOriginSchema = z.discriminatedUnion("kind", [
  z.object({ kind: z.literal("device"), deviceServiceId: uuidSchema, assertionHash: b64uSha256Schema }).strict(),
  z.object({ kind: z.literal("other") }).strict(),
  z.object({ kind: z.literal("schedule") }).strict(),
]);
export type QueueOrigin = z.infer<typeof QueueOriginSchema>;

export const HomeRefSchema = z.object({
  generation: generationSchema,
  manifestKey: z.string(),
  manifestSha256: sha256HexSchema,
  sizeBytes: z.number().int().min(0).max(AGENT_HOME_CAPS.maxBytes),
  imageDigest: digestSchema,
  configDigest: digestSchema,
  quiesced: z.boolean(),
}).strict();
export type HomeRef = z.infer<typeof HomeRefSchema>;

export const OutboxRefSchema = z.discriminatedUnion("kind", [
  z.object({ outboxId: uuidSchema, kind: z.literal("answer"), statusCode: z.enum(["memory_not_saved", "saved_to_drive", "saved_as_copy", "save_unconfirmed"]).optional(), bodySha256: sha256HexSchema, bodyKey: z.string() }).strict(),
  z.object({ outboxId: uuidSchema, kind: z.literal("status"), statusCode: StatusCodeSchema, bodySha256: sha256HexSchema, bodyKey: z.string() }).strict(),
  z.object({ outboxId: uuidSchema, kind: z.literal("file"), bodySha256: sha256HexSchema, bodyKey: z.string() }).strict(),
]);
export type OutboxRef = z.infer<typeof OutboxRefSchema>;

const agentCommitCommon = {
  executorId: uuidSchema,
  operation: z.literal("commit"),
  seq: seqSchema,
  leaseToken: uuidSchema,
  leaseGeneration: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  usage: z.object({ computeSeconds: z.number().int().min(0).max(86_400) }).strict(),
  expectedGeneration: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER - 1),
  home: HomeRefSchema.optional(),
};

const AgentDeliveredCommitRequestSchema = z.union([
  z.object({
    ...agentCommitCommon,
    invocationId: uuidSchema,
    outcome: z.enum(["answered", "stopped", "failed", "uncertain"]),
    outbox: OutboxRefSchema,
  }).strict(),
  z.object({
    ...agentCommitCommon,
    occurrenceId: uuidSchema,
    outcome: z.enum(["answered", "stopped", "failed", "uncertain"]),
    outbox: OutboxRefSchema,
  }).strict(),
]);

const AgentSilentCommitRequestSchema = z.object({
  ...agentCommitCommon,
  occurrenceId: uuidSchema,
  outcome: z.literal("answered"),
  delivery: z.literal("silent"),
}).strict();

/**
 * `atum.agent-home/1.8` commit request. The legacy delivered variants remain
 * exact and require an outbox. The new variant is occurrence-only, answered,
 * explicitly silent, and cannot carry an outbox.
 */
export const AgentCommitRequestSchema = z.union([
  AgentDeliveredCommitRequestSchema,
  AgentSilentCommitRequestSchema,
]).superRefine((value, context) => {
  if (value.home !== undefined && value.home.generation !== value.expectedGeneration + 1) {
    context.addIssue({ code: "custom", message: "home generation must advance expectedGeneration by one", path: ["home", "generation"] });
  }
});
export type AgentCommitRequest = z.infer<typeof AgentCommitRequestSchema>;

const AgentDeliveredOccurrenceOutcomeCommitRequestSchema = z.object({
  ...agentCommitCommon,
  occurrenceId: uuidSchema,
  outcome: z.enum(["answered", "stopped", "failed", "uncertain"]),
  outbox: OutboxRefSchema,
  occurrenceOutcome: OccurrenceOutcomeReceiptSchema,
}).strict();

const AgentSilentOccurrenceOutcomeCommitRequestSchema = z.object({
  ...agentCommitCommon,
  occurrenceId: uuidSchema,
  outcome: z.literal("answered"),
  delivery: z.literal("silent"),
  occurrenceOutcome: OccurrenceOutcomeReceiptSchema,
}).strict();

/** `atum.agent-home/1.9`: only occurrence commits gain the shared typed receipt. */
export const AgentOccurrenceOutcomeCommitRequestSchema = z.union([
  AgentDeliveredOccurrenceOutcomeCommitRequestSchema,
  AgentSilentOccurrenceOutcomeCommitRequestSchema,
]).superRefine((value, context) => {
  if (value.home !== undefined && value.home.generation !== value.expectedGeneration + 1) {
    context.addIssue({ code: "custom", message: "home generation must advance expectedGeneration by one", path: ["home", "generation"] });
  }
  const expected = value.outcome === "answered"
    ? ("delivery" in value ? "silent" : "delivered")
    : value.outcome;
  if (value.occurrenceOutcome.disposition !== expected) {
    context.addIssue({ code: "custom", path: ["occurrenceOutcome", "disposition"], message: "receipt disposition must match the commit" });
  }
});
export type AgentOccurrenceOutcomeCommitRequest = z.infer<typeof AgentOccurrenceOutcomeCommitRequestSchema>;

export const AgentCommitResponseSchema = z.object({
  transactionId: uuidSchema,
  homeGeneration: generationSchema,
}).strict();
export type AgentCommitResponse = z.infer<typeof AgentCommitResponseSchema>;

export const QueuedItemSchema = z.object({
  seq: seqSchema,
  source: z.enum(["matrix", "occurrence", "followup"]),
  hashVersion: z.literal(2),
  origin: QueueOriginSchema,
  enqueuedAt: timestampSchema,
  takenLeaseGeneration: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  roomId: roomIdSchema.optional(),
  eventId: eventIdSchema.optional(),
  occurrenceId: uuidSchema.optional(),
  parentInvocationId: uuidSchema.optional(),
  waitDeviceServiceId: uuidSchema.optional(),
  requestHash: sha256HexSchema.optional(),
  senderDevice: deviceIdSchema.optional(),
  originReceiptEvent: eventIdSchema.optional(),
}).strict();
export type QueuedItem = z.infer<typeof QueuedItemSchema>;

/** Additive agent-home/1.1 identity for a turn taken under an old lease. */
export const StaleItemSchema = z.object({
  seq: seqSchema, source: z.enum(["matrix", "occurrence", "followup"]),
  takenLeaseGeneration: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER), dispatched: z.boolean(),
  roomId: roomIdSchema.optional(), eventId: eventIdSchema.optional(), occurrenceId: uuidSchema.optional(),
  parentInvocationId: uuidSchema.optional(), waitDeviceServiceId: uuidSchema.optional(), invocationId: uuidSchema.optional(),
}).strict();
export type StaleItem = z.infer<typeof StaleItemSchema>;
export const AgentTakeResponseSchema = z.object({
  item: QueuedItemSchema.nullable(), stale: z.array(seqSchema).max(100), staleItems: z.array(StaleItemSchema).max(100).optional(),
}).strict().refine(value => new Set(value.stale).size === value.stale.length
  && (value.staleItems === undefined || JSON.stringify(value.stale) === JSON.stringify(value.staleItems.map(item => item.seq))));
export type AgentTakeResponse = z.infer<typeof AgentTakeResponseSchema>;

const statusBodyFields = { v: z.literal(1), kind: z.literal("status"), roomId: roomIdSchema,
  eventId: eventIdSchema.optional(), devices: z.array(z.string().min(1).check(utf16Max(64))).max(8).optional() };
export const OutboxBodySchema = z.union([
  z.object({ v: z.literal(1), kind: z.literal("answer"), roomId: roomIdSchema, text: z.string().min(1).check(utf16Max(65_536)),
    eventId: eventIdSchema.optional(), statusCode: z.enum(["memory_not_saved", "saved_to_drive", "saved_as_copy", "save_unconfirmed"]).optional() }).strict(),
  z.object({ ...statusBodyFields, statusCode: StatusCodeSchema }).strict(),
  z.object({ ...statusBodyFields, statusCode: z.literal("resuming_on_device"),
    stopEvent: z.string().regex(new RegExp("^(?:[$]atum-(?:followup-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.][0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|occurrence-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}))$", "u")) }).strict(),
  z.object({ v: z.literal(1), kind: z.literal("file"), roomId: roomIdSchema, name: z.string().min(1).check(utf16Max(255)),
    size: z.number().int().min(0).max(8_388_608), sha256: sha256HexSchema, artifactKey: z.string().min(1).check(utf16Max(512)), eventId: eventIdSchema.optional() }).strict(),
]);
export type OutboxBody = z.infer<typeof OutboxBodySchema>;

export const ManifestFileSchema = z.object({
  path: z.string().min(1).check(utf16Max(512)).regex(/^hermes\/[^\0]+$/u),
  sha256: sha256HexSchema,
  size: z.number().int().min(0).max(AGENT_HOME_CAPS.maxBytes),
  mode: z.number().int().min(0).max(511),
  kind: z.enum(["sqlite", "file"]),
}).strict();

export const HomeManifestSchema = z.object({
  v: z.literal(1),
  owner: uuidSchema,
  agent: uuidSchema,
  generation: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  parent: generationSchema,
  createdAt: timestampSchema,
  imageDigest: digestSchema,
  configDigest: digestSchema,
  quiesced: z.boolean(),
  hermes: z.object({ version: z.string().min(1).check(utf16Max(64)), stateDbUserVersion: z.number().int().min(0).max(1_000_000) }).strict(),
  files: z.array(ManifestFileSchema).max(AGENT_HOME_CAPS.maxFiles),
  controller: z.object({
    conversations: z.array(z.object({
      room: roomIdSchema,
      storedSession: z.string().min(1).check(utf16Max(128)),
      unsubmittedInvocation: uuidSchema.nullable(),
      snapshot: z.object({
        imageDigest: digestSchema, configDigest: digestSchema, toolsDigest: digestSchema, systemDigest: digestSchema,
        contextLength: z.number().int().min(4_096).max(2_000_000),
      }).strict(),
    }).strict()).max(1_000),
    schedules: z.array(z.object({
      scheduleId: z.string().min(1).check(utf16Max(64)),
      definitionDigest: sha256HexSchema,
      nextOccurrenceAt: timestampSchema,
      catchupWindowMs: z.number().int().min(120_000).max(7_200_000),
    }).strict()).max(16),
  }).strict(),
}).strict();
export type HomeManifest = z.infer<typeof HomeManifestSchema>;

/** The `hermes/` paths the controller hydrates into the sandbox, relative to `HERMES_HOME`.
 * Everything else — `config.yaml`, `.env`, `auth.json`, `plugins/`, sidecars, non-regular files,
 * anything outside this list — is denied. */
export const HYDRATION_ALLOWLIST = {
  databases: ["state.db", "kanban.db", "projects.db"],
  files: ["SOUL.md", "cron/jobs.json"],
  trees: ["memories/", "skills/"],
} as const;

/** The controller-owned S3 object paths (bucket `atum-agent-homes-<account>`, versioned, no delete). */
export function agentHomeS3Keys(owner: string, agent: string) {
  const base = `v1/${owner}/${agent}`;
  return {
    blob: (sha256Lower: string) => `${base}/blobs/${sha256Lower}`,
    manifest: (generation: number) => `${base}/generations/${generation}.manifest`,
    outbox: (outboxId: string) => `${base}/outbox/${outboxId}`,
    staging: (migrationId: string, deviceServiceId: string, path: string) => `${base}/staging/${migrationId}/${deviceServiceId}/${path}`,
  };
}

/**
 * `atum.agent-home/1.3` "A dispatched cloud turn can be put back in the queue" (`spec/agent-home/v1.3`,
 * migration 0239): the controller `agent` operation `requeue`, its answer, and the `resume` facts the next
 * claim, dispatch and recover of the message (and every response about its occurrence) return. Names only:
 * no tool arguments, results or message content ever cross.
 */
export const AGENT_HOME_REQUEUE_PROFILE = "atum.agent-home/1.3" as const;

/** An item may be put back at most twice (three runs in all). */
export const AGENT_REQUEUE_LIMIT = 2 as const;
export const AGENT_REQUEUE_TOOLS_MAX = 12 as const;
/** What the spent run is known to have done. */
export const AGENT_REQUEUE_EFFECTS = ["none", "read_only", "side_effect_possible"] as const;
export type AgentRequeueEffect = (typeof AGENT_REQUEUE_EFFECTS)[number];

const requeueEffectSchema = z.enum(AGENT_REQUEUE_EFFECTS);
const requeueToolSchema = z.string().regex(/^[A-Za-z0-9_.:/-]{1,64}$/u);
const requeueFields = {
  executorId: uuidSchema,
  operation: z.literal("requeue"),
  seq: seqSchema,
  leaseToken: uuidSchema,
  leaseGeneration: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  effect: requeueEffectSchema,
  tools: z.array(requeueToolSchema).max(AGENT_REQUEUE_TOOLS_MAX),
};

/** The body of `POST …/cloud/controller/agent` with `operation: "requeue"`: a message (`invocationId`) or a schedule's occurrence (`occurrenceId`), never both. */
export const AgentRequeueRequestSchema = z.union([
  z.object({ ...requeueFields, invocationId: uuidSchema }).strict(),
  z.object({ ...requeueFields, occurrenceId: uuidSchema }).strict(),
]);
export type AgentRequeueRequest = z.infer<typeof AgentRequeueRequestSchema>;

/** DA's answer: the item is queued again, and this is its attempt (1 or 2). */
export const AgentRequeueResponseSchema = z.object({
  seq: seqSchema,
  state: z.literal("queued"),
  attempt: z.number().int().min(1).max(AGENT_REQUEUE_LIMIT),
}).strict();
export type AgentRequeueResponse = z.infer<typeof AgentRequeueResponseSchema>;

/** Returned once an item has been put back (never before) by its next claim, dispatch and recover, and by every response about its occurrence. */
export const AgentResumeSchema = z.object({
  attempt: z.number().int().min(1).max(AGENT_REQUEUE_LIMIT),
  effect: requeueEffectSchema,
  tools: z.array(requeueToolSchema).max(AGENT_REQUEUE_TOOLS_MAX),
}).strict();
export type AgentResume = z.infer<typeof AgentResumeSchema>;

/** Optional agent-home/1.5 heartbeat for a dispatched local turn. */
const claimHeartbeatFields = {
  operation: z.literal("heartbeat"), executorId: uuidSchema, roomId: roomIdSchema, eventId: eventIdSchema,
  requestHash: sha256HexSchema, senderDevice: deviceIdSchema, invocationId: uuidSchema, protocol: z.literal(2),
};
export const AgentClaimHeartbeatRequestSchema = z.union([
  z.object({ ...claimHeartbeatFields, admission: z.literal("interactive") }).strict(),
  z.object({ ...claimHeartbeatFields, admission: z.literal("automatic"), leaseToken: uuidSchema }).strict(),
]);
export type AgentClaimHeartbeatRequest = z.infer<typeof AgentClaimHeartbeatRequestSchema>;

export const AgentClaimLivenessVectorsSchema = z.object({ vectors: z.array(z.object({
  holder: z.enum(["live", "silent", "legacy"]), heartbeat: z.enum(["accepted", "absent"]),
  state: z.literal("dispatched"), result: z.enum(["rearmed_same_fence", "recoverable_after_claim_ms", "unchanged"]),
  boundMs: z.number().int().min(0).max(AGENT_QUEUE_LIMITS.claimMs),
}).strict()).length(3) }).strict();
export type AgentClaimLivenessVectors = z.infer<typeof AgentClaimLivenessVectorsSchema>;

/**
 * `atum.agent-home/1.6`: runs with `effect: none` use age windows instead of the
 * two-requeue policy. The supported controller's delays keep attempts below this widened
 * wire envelope; effectful runs retain `AGENT_REQUEUE_LIMIT` as a behavioral fence.
 */
export const AGENT_HOME_REQUEUE_BY_AGE_PROFILE = "atum.agent-home/1.6" as const;
export const AGENT_NONE_REQUEUE_ATTEMPT_MAX = 100 as const;
export const AGENT_NONE_REQUEUE_WINDOWS_MS = { chat: 30 * 60_000, occurrence: 5 * 60_000 } as const;

export const AgentRequeueByAgeResponseSchema = z.object({
  seq: seqSchema,
  state: z.literal("queued"),
  attempt: z.number().int().min(1).max(AGENT_NONE_REQUEUE_ATTEMPT_MAX),
}).strict();
export type AgentRequeueByAgeResponse = z.infer<typeof AgentRequeueByAgeResponseSchema>;

export const AgentResumeByAgeSchema = z.object({
  attempt: z.number().int().min(1).max(AGENT_NONE_REQUEUE_ATTEMPT_MAX),
  effect: requeueEffectSchema,
  tools: z.array(requeueToolSchema).max(AGENT_REQUEUE_TOOLS_MAX),
}).strict();
export type AgentResumeByAge = z.infer<typeof AgentResumeByAgeSchema>;
