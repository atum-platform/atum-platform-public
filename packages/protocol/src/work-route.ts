import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex } from "@noble/hashes/utils.js";
import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import { ACCOUNT_PLAN_PROVIDERS, AccountPlanModelsSchema } from "./account-connections/index.js";

// Mirror of spec/work-route/v1 (atum.work-route/1), self-work slice A lane P0. Lanes P (platform route),
// G (the Work gate) and C (the cloud `work` profile) import these; the pack's fixtures are the oracle
// (test/work-route.test.ts). Decision D20 (owner, 2026-11-21): one Atum service token at the edge; the
// Mac's grant tells agents apart. Values marked provisional in the pack may change by amendment.

export const WORK_ROUTE_CONTRACT = "atum.work-route/1" as const;
export const WORK_ROUTE_SURFACE_ID = "work" as const;
export const WORK_GATE_PATH = "/agent/mcp" as const;
export const WORK_TOOLS = ["launch", "interrupt", "read", "wait", "list", "request"] as const;
export const WORK_DEFERRED_TOOLS = ["send", "schedule_task", "create_threads", "t3_thread_update"] as const;
export const WORK_TERMINAL_THREAD_STATUSES = ["completed", "failed", "cancelled", "interrupted", "rolled_back"] as const;

export const WORK_WAIT_MAX_MS = 50_000;
export const WORK_WAIT_ANSWER_MAX_MS = 55_000;
export const WORK_EDGE_IDLE_LIMIT_SECONDS = 100;
export const WORK_REQUEST_BODY_MAX_BYTES = 65_536;
export const WORK_TASK_MAX_CODE_POINTS = 16_000;
export const WORK_DERIVED_TITLE_MAX_CODE_POINTS = 60;
export const WORK_CALL_MESSAGE_MAX_CODE_POINTS = 24_000;
export const WORK_READ_PASSTHROUGH_MAX_ENCODED_BYTES = 262_144;
export const WORK_LIST_MAX_THREADS = 100;
export const WORK_GRANT_RANDOM_BYTES = 32;
export const WORK_ENTITLED_AGENTS_MAX = 256;
export const WORK_SYNC_PAGE_CHANGES_MAX = 256;
export const WORK_THREAD_ID_PREFIX = "mcp:launch:" as const;
// atum.work-route/1.1 (settlement amendment, owner 2026-11-21): parameters of spec/work-route/v1.1.
export const WORK_SETTLEMENT_REPORTS_MAX = 64;
export const WORK_SETTLEMENT_RETENTION_DAYS = 30;

/** Provisional: proposals for the load-bearing review and for measurement. Changed by amendment, never in place. */
export const WORK_PROVISIONAL = {
  launchDeadlineSeconds: 120,
  clockSkewToleranceSeconds: 60,
  ownerEventMaxAgeSeconds: 900,
  entitlementFreshnessBoundSeconds: 300,
  entitlementSyncIntervalSeconds: 60,
  grantLifetimeSeconds: 2_592_000,
  socketPathMaxBytes: 100,
  assertionSessionDurationSeconds: 3_600,
} as const;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const HOST = "[a-z0-9][a-z0-9.-]{1,251}[a-z0-9]";
const safe = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positive = safe.min(1);
const uuid = z.string().regex(UUID);
const sha = z.string().regex(/^[0-9a-f]{64}$/u);
const idString = z.string().min(1).check(utf16Max(200)).regex(/^[A-Za-z0-9:._-]{1,200}$/u);
const text = (min: number, max: number) => z.string().refine(value => {
  const size = [...value].length;
  return size >= min && size <= max;
}, "length in code points");

export const WorkRequestIdSchema = z.string().regex(/^[A-Za-z0-9_-]{22,64}$/u);
export const WorkOwnerEventSchema = z.string().check(utf16Min(2)).check(utf16Max(255)).regex(/^[$][A-Za-z0-9_+/=-]{1,254}$/u);
export const WorkThreadIdSchema = idString;
export const WorkRunIdSchema = idString;
export const WorkGrantBearerSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
export const WorkAccessClientIdSchema = z.string().regex(/^[A-Za-z0-9]{16,64}[.]access$/u);
export const WorkHostnameSchema = z.string().check(utf16Min(3)).check(utf16Max(253)).regex(new RegExp(`^${HOST}$`, "u"));
export const WorkUrlSchema = z.string().check(utf16Min(20)).check(utf16Max(270)).regex(new RegExp(`^https://${HOST}/agent/mcp$`, "u"));
export const WorkSocketPathSchema = z.string().check(utf16Min(2)).check(utf16Max(WORK_PROVISIONAL.socketPathMaxBytes)).regex(/^\/[A-Za-z0-9._/-]{1,99}$/u);
const t3Name = z.string().min(1).check(utf16Max(200)).regex(/^[A-Za-z0-9:._/-]{1,200}$/u);
const t3Code = z.string().min(1).check(utf16Max(64)).regex(/^[a-z0-9_]{1,64}$/u);

export const WorkGateIdSchema = z.object({
  deviceServiceId: uuid,
  accountId: uuid,
  routeEpoch: positive,
}).strict();
export type WorkGateId = z.infer<typeof WorkGateIdSchema>;

/** Identity match is device and account; the epoch is informational and must never be behind the record. */
export function workGateIdMatchesRecord(reply: WorkGateId, record: WorkGateId): boolean {
  return reply.deviceServiceId === record.deviceServiceId
    && reply.accountId === record.accountId
    && reply.routeEpoch >= record.routeEpoch;
}

export const WORK_THREAD_STATUSES = [
  "no_run_yet", "queued", "preparing", "starting", "running", "waiting", "idle",
  ...WORK_TERMINAL_THREAD_STATUSES,
] as const;
const threadStatus = z.enum(WORK_THREAD_STATUSES);

export const WORK_REFUSAL_REASONS = [
  "unknown_field", "invalid_field", "expired", "deadline_too_long", "params_mismatch", "balance_empty",
  "event_already_used", "owner_event_not_found", "owner_event_redacted", "owner_event_not_owner",
  "owner_event_wrong_room", "owner_event_too_old", "owner_event_future", "owner_event_undecryptable",
  "owner_event_device_not_owner",
] as const;
export const WORK_REJECTION_REASONS = [
  "t3_invalid_request", "t3_model_unavailable", "t3_runtime_mode_escalation_denied", "t3_invalid_mode_limit",
  "t3_unauthorized", "t3_schema_error",
] as const;

/** Admission failures: HTTP errors, never receipts. `agent_mismatch` is reserved (D20 option 2 does not produce it). */
export const WORK_ADMISSION_ERRORS = [
  { type: "wrong_host", status: 404 }, { type: "no_route", status: 404 }, { type: "method_not_allowed", status: 405 },
  { type: "origin_header", status: 403 }, { type: "cookie", status: 403 }, { type: "no_assertion", status: 401 },
  { type: "bad_assertion", status: 401 }, { type: "no_grant", status: 401 }, { type: "unknown_grant", status: 401 },
  { type: "agent_mismatch", status: 403 }, { type: "revoked", status: 403 }, { type: "stale_entitlements", status: 503 },
  { type: "body_too_large", status: 413 }, { type: "bad_request", status: 400 }, { type: "tool_not_allowed", status: 403 },
  { type: "internal", status: 500 },
] as const;
export type WorkAdmissionErrorType = (typeof WORK_ADMISSION_ERRORS)[number]["type"];

export const WorkGateErrorSchema = z.object({
  gateId: WorkGateIdSchema,
  error: z.object({ type: z.enum(WORK_ADMISSION_ERRORS.map(entry => entry.type) as [WorkAdmissionErrorType, ...WorkAdmissionErrorType[]]) }).strict(),
}).strict();

// ----- agent -> gate
export const WorkLaunchArgumentsSchema = z.object({
  requestId: WorkRequestIdSchema,
  projectId: idString,
  task: text(1, WORK_TASK_MAX_CODE_POINTS),
  ownerEvent: WorkOwnerEventSchema,
  notAfter: safe,
}).strict();
export const WorkInterruptArgumentsSchema = z.object({ threadId: WorkThreadIdSchema }).strict();
export const WorkReadArgumentsSchema = z.object({ threadId: WorkThreadIdSchema }).strict();
export const WorkWaitArgumentsSchema = z.object({
  threadId: WorkThreadIdSchema,
  timeoutMs: z.number().int().min(1000).max(WORK_WAIT_MAX_MS).optional(),
}).strict();
export const WorkListArgumentsSchema = z.object({
  limit: z.number().int().min(1).max(WORK_LIST_MAX_THREADS).optional(),
  cursor: z.string().min(1).check(utf16Max(200)).regex(/^[A-Za-z0-9_-]{1,200}$/u).optional(),
}).strict();
export const WorkRequestArgumentsSchema = z.object({
  requestId: WorkRequestIdSchema,
  action: z.enum(["status", "void"]),
}).strict();

const rpcId = z.union([safe, z.string().min(1).check(utf16Max(64))]);
const toolCall = <N extends string, S extends z.ZodTypeAny>(name: N, args: S) =>
  z.object({ name: z.literal(name), arguments: args }).strict();
export const WorkToolsCallRequestSchema = z.object({
  jsonrpc: z.literal("2.0"),
  id: rpcId,
  method: z.literal("tools/call"),
  params: z.union([
    toolCall("launch", WorkLaunchArgumentsSchema), toolCall("interrupt", WorkInterruptArgumentsSchema),
    toolCall("read", WorkReadArgumentsSchema), toolCall("wait", WorkWaitArgumentsSchema),
    toolCall("list", WorkListArgumentsSchema), toolCall("request", WorkRequestArgumentsSchema),
  ]),
}).strict();
export const WorkRpcRequestSchema = z.object({
  jsonrpc: z.literal("2.0"),
  id: rpcId,
  method: z.enum(["initialize", "ping", "tools/list"]),
  params: z.record(z.string(), z.unknown()).optional(),
}).strict();

// ----- what the gate builds for T3 (the caller's arguments and headers are never forwarded)
export const WorkT3LaunchCallSchema = z.object({
  projectId: idString,
  workspaceStrategy: z.object({ type: z.literal("root") }).strict(),
  modelSelection: z.object({ instanceId: t3Name, model: t3Name }).strict(),
  message: text(1, WORK_CALL_MESSAGE_MAX_CODE_POINTS),
  title: text(1, WORK_DERIVED_TITLE_MAX_CODE_POINTS),
  clientRequestId: WorkRequestIdSchema,
}).strict();

// ----- answers: a variant per class, so a field that must be absent in a class is rejected
const head = { gateId: WorkGateIdSchema, requestId: WorkRequestIdSchema };
const variant = <S extends z.ZodRawShape>(shape: S) => z.object({ ...head, ...shape }).strict();
export const WorkAnswerSchemas = {
  none: variant({ class: z.literal("none"), receipt: z.literal("none") }),
  pending: variant({ class: z.literal("pending"), receipt: z.literal("admitted"), forwarded: z.boolean() }),
  accepted: variant({
    class: z.literal("accepted"), receipt: z.literal("launched"), threadId: WorkThreadIdSchema,
    runId: WorkRunIdSchema.optional(), threadStatus: threadStatus.optional(),
  }),
  refused: variant({ class: z.literal("refused"), receipt: z.literal("refused"), reason: z.enum(WORK_REFUSAL_REASONS) }),
  rejected: variant({ class: z.literal("refused"), receipt: z.literal("rejected"), reason: z.enum(WORK_REJECTION_REASONS) }),
  void: variant({ class: z.literal("refused"), receipt: z.literal("void"), reason: z.literal("void_by_agent") }),
  ambiguous: variant({
    class: z.literal("ambiguous"), receipt: z.literal("admitted"), forwarded: z.boolean(),
    cause: z.enum(["session_replaced", "deadline_passed", "setting_changed", "not_found"]),
  }),
  revoked: variant({ class: z.literal("revoked"), receipt: z.literal("revoked"), scope: z.enum(["route", "agent"]) }),
  unavailable: variant({
    class: z.literal("unavailable"), receipt: z.literal("none"),
    reason: z.enum(["provider_not_ready", "owner_event_unverifiable"]),
  }),
  revocation_pending: variant({ class: z.literal("revocation_pending"), receipt: z.literal("none") }),
} as const;
export const WorkLaunchAnswerSchema = z.union([
  WorkAnswerSchemas.pending, WorkAnswerSchemas.accepted, WorkAnswerSchemas.refused, WorkAnswerSchemas.rejected,
  WorkAnswerSchemas.void, WorkAnswerSchemas.ambiguous, WorkAnswerSchemas.revoked, WorkAnswerSchemas.unavailable,
  WorkAnswerSchemas.revocation_pending,
]);
export const WorkRequestAnswerSchema = z.union([WorkAnswerSchemas.none, WorkLaunchAnswerSchema]);
export type WorkRequestAnswer = z.infer<typeof WorkRequestAnswerSchema>;
export type WorkOutcomeClass = WorkRequestAnswer["class"];

const threadHead = { gateId: WorkGateIdSchema, threadId: WorkThreadIdSchema };
const threadRevoked = z.object({
  gateId: WorkGateIdSchema, class: z.literal("revoked"), scope: z.enum(["route", "agent"]), threadId: WorkThreadIdSchema.optional(),
}).strict();
const threadError = z.object({
  gateId: WorkGateIdSchema, class: z.literal("t3_error"), code: t3Code, threadId: WorkThreadIdSchema.optional(),
}).strict();
const threadRefused = z.object({
  ...threadHead, class: z.literal("refused"),
  reason: z.enum(["not_in_ledger", "thread_from_earlier_session", "invalid_arguments"]),
}).strict();
export const WorkInterruptAnswerSchema = z.union([
  z.object({ ...threadHead, class: z.literal("ok"), stopped: z.boolean(), status: threadStatus }).strict(),
  threadRefused, threadRevoked, threadError,
]);
const runSummary = z.object({ runId: WorkRunIdSchema, ordinal: positive, status: threadStatus }).strict();
export const WorkReadAnswerSchema = z.union([
  z.object({
    ...threadHead, class: z.literal("ok"), status: threadStatus, activeRunId: WorkRunIdSchema.optional(),
    runs: z.array(runSummary).max(100),
    t3: z.record(z.string(), z.unknown()).refine(
      value => new TextEncoder().encode(JSON.stringify(value)).length <= WORK_READ_PASSTHROUGH_MAX_ENCODED_BYTES,
      "pass-through body is bounded",
    ),
  }).strict(),
  threadRefused, threadRevoked, threadError,
]);
export const WorkWaitAnswerSchema = z.union([
  z.object({
    ...threadHead, class: z.literal("ok"), status: threadStatus, runId: WorkRunIdSchema.optional(),
    waitedMs: z.number().int().min(0).max(WORK_WAIT_ANSWER_MAX_MS),
  }).strict(),
  threadRefused, threadRevoked, threadError,
]);
export const WorkListAnswerSchema = z.union([
  z.object({
    gateId: WorkGateIdSchema, class: z.literal("ok"), nextCursor: z.string().min(1).check(utf16Max(200)).regex(/^[A-Za-z0-9_-]{1,200}$/u).optional(),
    threads: z.array(z.object({
      threadId: WorkThreadIdSchema, status: threadStatus, mine: z.boolean(), title: text(1, 200).optional(),
    }).strict()).max(WORK_LIST_MAX_THREADS),
  }).strict(),
  z.object({ gateId: WorkGateIdSchema, class: z.literal("refused"), reason: z.literal("invalid_arguments") }).strict(),
  threadRevoked, threadError,
]);
const envelope = <S extends z.ZodTypeAny>(answer: S) => z.object({
  content: z.array(z.object({ type: z.literal("text"), text: text(1, 500) }).strict()).min(1).max(1),
  structuredContent: answer,
  isError: z.boolean(),
}).strict();
export const WorkLaunchResultSchema = envelope(WorkLaunchAnswerSchema);
export const WorkRequestResultSchema = envelope(WorkRequestAnswerSchema);
export const WorkInterruptResultSchema = envelope(WorkInterruptAnswerSchema);
export const WorkReadResultSchema = envelope(WorkReadAnswerSchema);
export const WorkWaitResultSchema = envelope(WorkWaitAnswerSchema);
export const WorkListResultSchema = envelope(WorkListAnswerSchema);

/** `isError` is true unless the class is ok, accepted, none or pending. */
export function workResultIsError(answerClass: string): boolean {
  return !["ok", "accepted", "none", "pending"].includes(answerClass);
}

// ----- the Mac's receipt row, grant, enrollment, sync
const stopOwed = z.object({ scope: z.enum(["route", "agent"]), at: safe }).strict();
const receiptCommon = {
  agentPrincipal: uuid, requestId: WorkRequestIdSchema, paramsHash: sha, createdAt: safe, updatedAt: safe,
};
const admitted = {
  ownerEvent: WorkOwnerEventSchema, notAfter: safe, call: WorkT3LaunchCallSchema, settingsFingerprint: sha,
  t3SessionId: idString, threadId: WorkThreadIdSchema, forwarded: z.boolean(), forwardCount: safe,
  routeEpochAtAdmit: positive, agentGenerationAtAdmit: positive,
};
const markers = { stopOwed: stopOwed.optional(), settled: z.enum(["stopped", "never_sent", "nothing_started"]).optional() };
export const WorkReceiptSchema = z.union([
  z.object({ ...receiptCommon, state: z.literal("admitted"), ...admitted, ...markers }).strict(),
  z.object({ ...receiptCommon, state: z.literal("launched"), ...admitted, ...markers, runId: WorkRunIdSchema.optional() }).strict(),
  z.object({ ...receiptCommon, state: z.literal("rejected"), reason: z.enum(WORK_REJECTION_REASONS), ...admitted, ...markers }).strict(),
  z.object({
    ...receiptCommon, state: z.literal("refused"), reason: z.enum(WORK_REFUSAL_REASONS),
    ownerEvent: WorkOwnerEventSchema.optional(), notAfter: safe.optional(),
  }).strict(),
  z.object({ ...receiptCommon, state: z.literal("void"), reason: z.literal("void_by_agent") }).strict(),
]).superRefine((value, context) => {
  if ("call" in value && value.call.clientRequestId !== value.requestId) {
    context.addIssue({ code: "custom", path: ["call", "clientRequestId"], message: "the stored call carries this request id" });
  }
});

const grantWindow = (value: { mintedAt: number; expiresAt: number }, context: z.RefinementCtx) => {
  if (value.expiresAt < value.mintedAt) context.addIssue({ code: "custom", path: ["expiresAt"], message: "a grant does not expire before it is minted" });
  if (value.expiresAt > value.mintedAt + WORK_PROVISIONAL.grantLifetimeSeconds * 1000) {
    context.addIssue({ code: "custom", path: ["expiresAt"], message: "a grant lives at most the grant lifetime" });
  }
};
export const WorkGrantRecordSchema = z.object({
  grantHash: sha, accountId: uuid, deviceServiceId: uuid, agentPrincipal: uuid,
  routeEpoch: positive, agentGeneration: positive, mintedAt: safe, expiresAt: safe,
}).strict().superRefine(grantWindow);
export const WorkGrantCarrySchema = z.object({
  gateId: WorkGateIdSchema, agentPrincipal: uuid, grant: WorkGrantBearerSchema,
  agentGeneration: positive, mintedAt: safe, expiresAt: safe,
}).strict().superRefine(grantWindow);
export const WorkAgentEnrollmentSchema = z.object({
  workUrl: WorkUrlSchema, gateId: WorkGateIdSchema, agentPrincipal: uuid, accessClientId: WorkAccessClientIdSchema,
  grant: WorkGrantBearerSchema, agentGeneration: positive, mintedAt: safe, expiresAt: safe,
  launchDeadlineSeconds: z.number().int().min(1).max(600),
}).strict().superRefine(grantWindow);
export const WorkEnrollmentFactsSchema = z.object({
  surface: z.literal(WORK_ROUTE_SURFACE_ID),
  workHostname: WorkHostnameSchema,
  workUrl: WorkUrlSchema,
  accessTeamDomain: z.string().check(utf16Min(20)).check(utf16Max(160)).regex(/^[a-z0-9][a-z0-9.-]{1,120}[.]cloudflareaccess[.]com$/u),
  accessAudienceTag: z.string().regex(/^[0-9a-f]{64}$/u),
  accessClientIds: z.array(WorkAccessClientIdSchema).min(1).max(2).refine(ids => new Set(ids).size === ids.length, "unique"),
  sessionDurationSeconds: z.number().int().min(60).max(86_400),
  socketPath: WorkSocketPathSchema,
  gateId: WorkGateIdSchema,
  workGrant: z.object({ acceptedAt: safe, routeEpoch: positive }).strict().optional(),
}).strict();

export const WorkSyncPullSchema = z.object({
  deviceServiceId: uuid, accountId: uuid, appliedSeq: safe, routeEpoch: positive,
}).strict();
export const WorkSyncChangeSchema = z.union([
  z.object({ seq: positive, kind: z.literal("agent_added"), agentPrincipal: uuid, at: safe }).strict(),
  z.object({ seq: positive, kind: z.literal("agent_removed"), agentPrincipal: uuid, scope: z.enum(["owner", "this_mac"]), at: safe }).strict(),
  z.object({ seq: positive, kind: z.literal("device_revoked"), at: safe }).strict(),
]);
export const WorkSyncPageSchema = z.object({
  deviceServiceId: uuid, accountId: uuid, issuedAt: safe, fromSeq: safe, headSeq: safe,
  entitled: z.array(uuid).max(WORK_ENTITLED_AGENTS_MAX).refine(items => new Set(items).size === items.length, "unique"),
  changes: z.array(WorkSyncChangeSchema).max(WORK_SYNC_PAGE_CHANGES_MAX),
  hasMore: z.boolean(),
}).strict().superRefine((value, context) => {
  if (value.fromSeq > value.headSeq) context.addIssue({ code: "custom", path: ["fromSeq"], message: "a page never starts after the head" });
});
export const WorkSyncAckSchema = z.object({
  deviceServiceId: uuid, accountId: uuid, appliedSeq: safe, settledSeq: safe, routeEpoch: positive, appliedAt: safe,
}).strict().superRefine((value, context) => {
  if (value.settledSeq > value.appliedSeq) context.addIssue({ code: "custom", path: ["settledSeq"], message: "settled cannot pass applied" });
});
export const WorkMacEventSchema = z.object({
  deviceServiceId: uuid, accountId: uuid, kind: z.enum(["route_closed", "route_opened", "agent_closed", "agent_opened"]),
  routeEpoch: positive, at: safe, agentPrincipal: uuid.optional(), agentGeneration: positive.optional(),
}).strict();

// ----- reference rules (the vectors pin these)
/** The Mac's freshness rule: age on its monotonic clock since the last good pull, and no head regression. */
export function workEntitlementsFresh(ageSeconds: number, headRegressed: boolean, boundSeconds: number = WORK_PROVISIONAL.entitlementFreshnessBoundSeconds): boolean {
  return !headRegressed && ageSeconds <= boundSeconds;
}
export function workOwnerEventAge(ageSeconds: number, maxAgeSeconds: number = WORK_PROVISIONAL.ownerEventMaxAgeSeconds, skewSeconds: number = WORK_PROVISIONAL.clockSkewToleranceSeconds): "ok" | "owner_event_too_old" | "owner_event_future" {
  if (ageSeconds < -skewSeconds) return "owner_event_future";
  return ageSeconds > maxAgeSeconds ? "owner_event_too_old" : "ok";
}
export function workDeadline(notAfterMinusNowSeconds: number, launchDeadlineSeconds: number = WORK_PROVISIONAL.launchDeadlineSeconds, skewSeconds: number = WORK_PROVISIONAL.clockSkewToleranceSeconds): "ok" | "expired" | "deadline_too_long" {
  if (notAfterMinusNowSeconds < 0) return "expired";
  return notAfterMinusNowSeconds > launchDeadlineSeconds + skewSeconds ? "deadline_too_long" : "ok";
}

const utf8 = new TextEncoder();
const hex = (value: string) => bytesToHex(sha256(utf8.encode(value)));
/** SHA-256 of the immutable launch parameters; a retry must match (the notAfter is compared separately). */
export function workParamsHash(projectId: string, task: string, ownerEvent: string): string {
  return hex(JSON.stringify([projectId, task, ownerEvent]));
}
/** T3 derives the launch's thread id from the session and the request id; the gate stores it before it forwards. */
export function workExpectedThreadId(t3SessionId: string, requestId: string): string {
  return `${WORK_THREAD_ID_PREFIX}${hex(JSON.stringify([`client:${t3SessionId}`, requestId]))}`;
}

// ----- atum.work-route/1.1: settlement reports (Mac -> platform) and the agent's read of its own request's outcome.
// Content-free: no thread id, no text, no owner event, no call. The request id is the one correlation the platform learns.
export const WORK_SETTLEMENT_SCOPES = ["route", "agent"] as const;
export const WORK_SETTLEMENT_OUTCOMES = ["stopped", "never_sent", "nothing_started"] as const;
export const WorkStopReportSchema = z.object({
  agentPrincipal: uuid,
  requestId: WorkRequestIdSchema,
  routeEpochAtAdmit: positive,
  agentGenerationAtAdmit: positive,
  scope: z.enum(WORK_SETTLEMENT_SCOPES),
  outcome: z.enum(WORK_SETTLEMENT_OUTCOMES),
  revocationId: positive,
  settledAt: safe,
}).strict();
export type WorkStopReport = z.infer<typeof WorkStopReportSchema>;
/** work.mac.settlements: the Mac's current epoch is stale-checked like every Work operation; no report may be admitted above it. */
export const WorkSettlementsReportSchema = z.object({
  deviceServiceId: uuid,
  accountId: uuid,
  routeEpoch: positive,
  reports: z.array(WorkStopReportSchema).min(1).max(WORK_SETTLEMENT_REPORTS_MAX),
}).strict().superRefine((value, context) => {
  value.reports.forEach((report, index) => {
    if (report.routeEpochAtAdmit > value.routeEpoch) {
      context.addIssue({ code: "custom", path: ["reports", index, "routeEpochAtAdmit"], message: "a request was not admitted above the Mac's current epoch" });
    }
  });
});
export const WorkSettlementsReplySchema = z.object({
  deviceServiceId: uuid,
  accepted: z.number().int().min(0).max(WORK_SETTLEMENT_REPORTS_MAX),
  ignored: z.number().int().min(0).max(WORK_SETTLEMENT_REPORTS_MAX),
}).strict();
export const WorkSettlementSchema = z.object({
  deviceServiceId: uuid,
  requestId: WorkRequestIdSchema,
  scope: z.enum(WORK_SETTLEMENT_SCOPES),
  outcome: z.enum(WORK_SETTLEMENT_OUTCOMES),
  routeEpochAtAdmit: positive,
  agentGenerationAtAdmit: positive,
  settledAt: safe,
}).strict();
export type WorkSettlement = z.infer<typeof WorkSettlementSchema>;
export const WorkAgentSettlementsSchema = z.object({
  settlements: z.array(WorkSettlementSchema).max(WORK_SETTLEMENT_REPORTS_MAX),
}).strict();

// ----- atum.work-route/1.2: subscriptions (self-work slice B, owner 2026-11-22). Gate 4a (G9: a token-free fact that the plan is
// connected on a Mac) and gate 4b (a default-off, revocable consent record the Mac reads with the owner's session and the cloud
// reads for its handoff decision). No token, login, email or plan name ever appears in any of these.
export const WORK_PLAN_PROVIDERS = ACCOUNT_PLAN_PROVIDERS;
export const WORK_SUBSCRIPTION_FACT_REFRESH_SECONDS = 3_600;
export const WORK_SUBSCRIPTION_FACT_MAX_AGE_SECONDS = 86_400;
export const WORK_CONSENT_FRESHNESS_BOUND_SECONDS = 300;
export const WORK_CONSENT_AGENTS_MAX = 256;
export const WORK_CONSENT_DEVICES_MAX = 32;
export const WORK_PLAN_REFUSAL_REASONS = ["plan_consent_stale", "plan_consent_off", "plan_switch_off", "plan_not_scheduled"] as const;
export type WorkPlanRefusalReason = (typeof WORK_PLAN_REFUSAL_REASONS)[number];

const planProvider = z.literal("codex");
const uniqueUuids = (max: number, min: number) => z.array(uuid).min(min).max(max).refine(items => new Set(items).size === items.length, "unique");

/** work.mac.subscription: a boolean and a time. The Mac's login never leaves the Mac. */
export const WorkSubscriptionReportSchema = z.object({
  deviceServiceId: uuid, accountId: uuid, routeEpoch: positive, provider: planProvider,
  state: z.enum(["connected", "disconnected"]), observedAt: safe,
}).strict();
export const WorkSubscriptionReportReplySchema = z.object({
  deviceServiceId: uuid, provider: planProvider, state: z.enum(["connected", "disconnected"]), observedAt: safe, recordedAt: safe,
}).strict();
/** The additive account capability format shares the 1.2 transport and acknowledgement fields. */
export const AccountPlanFactReportSchema = WorkSubscriptionReportSchema.extend({
  provider: z.enum(ACCOUNT_PLAN_PROVIDERS), models: AccountPlanModelsSchema.optional(),
}).refine(report => report.state === "connected" || !report.models?.length, "disconnect has no models");
export const AccountPlanFactReportReplySchema = WorkSubscriptionReportReplySchema.extend({
  provider: z.enum(ACCOUNT_PLAN_PROVIDERS),
});
/** work.consent.set: the account is the owner's session, never a field. */
export const WorkConsentSetSchema = z.object({
  provider: planProvider,
  agents: z.union([z.literal("all"), uniqueUuids(WORK_CONSENT_AGENTS_MAX, 1)]),
  devices: uniqueUuids(WORK_CONSENT_DEVICES_MAX, 1),
  alsoWhenScheduled: z.boolean(),
}).strict();
export const WorkConsentRevokeSchema = z.object({ provider: planProvider }).strict();
export const WorkConsentRecordSchema = z.object({
  provider: planProvider, state: z.enum(["on", "off"]),
  agents: z.union([z.literal("all"), uniqueUuids(WORK_CONSENT_AGENTS_MAX, 0)]), devices: uniqueUuids(WORK_CONSENT_DEVICES_MAX, 0),
  alsoWhenScheduled: z.boolean(), revision: safe, grantedAt: safe.optional(), revokedAt: safe.optional(),
}).strict();
export type WorkConsentRecord = z.infer<typeof WorkConsentRecordSchema>;
export const WorkSubscriptionFactSchema = z.object({
  deviceServiceId: uuid, provider: planProvider, status: z.enum(["connected", "disconnected", "stale"]), observedAt: safe.optional(),
  /** The owner's own label for the Mac, as the device-service registry stores it: a display name only. */
  displayName: z.string().min(1).check(utf16Max(64)).optional(),
}).strict();
export const WorkSubscriptionStateSchema = z.object({
  issuedAt: safe, consent: WorkConsentRecordSchema, facts: z.array(WorkSubscriptionFactSchema).max(64),
}).strict();
/** This Mac's slice of the record, carried by the sync page (state, not a log). */
export const WorkConsentSnapshotSchema = z.object({
  provider: planProvider, state: z.enum(["on", "off"]), revision: safe, agents: uniqueUuids(WORK_CONSENT_AGENTS_MAX, 0),
  alsoWhenScheduled: z.boolean(), grantedAt: safe.optional(),
}).strict();
export type WorkConsentSnapshot = z.infer<typeof WorkConsentSnapshotSchema>;
export const WorkAgentSubscriptionSchema = z.object({
  deviceServiceId: uuid, provider: planProvider, consented: z.boolean(), alsoWhenScheduled: z.boolean(), connected: z.boolean(),
  consentRevision: safe, appliedRevision: safe,
}).strict();
export const WorkAgentSubscriptionsSchema = z.object({ subscriptions: z.array(WorkAgentSubscriptionSchema).max(WORK_CONSENT_DEVICES_MAX) }).strict();

// The widened 1.1 messages: one optional key each, so a 1.1 reader is never sent a key it does not know (a 1.2 Mac asks for it).
export const WorkSyncPull12Schema = WorkSyncPullSchema.extend({ contract: z.literal("1.2").optional() }).strict();
export const WorkSyncPage12Schema = z.object({
  deviceServiceId: uuid, accountId: uuid, issuedAt: safe, fromSeq: safe, headSeq: safe,
  entitled: z.array(uuid).max(WORK_ENTITLED_AGENTS_MAX).refine(items => new Set(items).size === items.length, "unique"),
  changes: z.array(WorkSyncChangeSchema).max(WORK_SYNC_PAGE_CHANGES_MAX),
  hasMore: z.boolean(),
  consent: WorkConsentSnapshotSchema.optional(),
}).strict().superRefine((value, context) => {
  if (value.fromSeq > value.headSeq) context.addIssue({ code: "custom", path: ["fromSeq"], message: "a page never starts after the head" });
});
export const WorkSyncAck12Schema = z.object({
  deviceServiceId: uuid, accountId: uuid, appliedSeq: safe, settledSeq: safe, routeEpoch: positive, appliedAt: safe, consentRevision: safe.optional(),
}).strict().superRefine((value, context) => {
  if (value.settledSeq > value.appliedSeq) context.addIssue({ code: "custom", path: ["settledSeq"], message: "settled cannot pass applied" });
});
export const WorkLaunchArguments12Schema = WorkLaunchArgumentsSchema.extend({ plan: planProvider.optional() }).strict();
export const WorkPlanRefusedAnswerSchema = variant({
  class: z.literal("refused"), receipt: z.literal("refused"), reason: z.enum(WORK_PLAN_REFUSAL_REASONS),
});

export interface WorkPlanLaunchInput {
  consent: "on" | "off"; agentNamed: boolean; macNamed: boolean; snapshotAgeSeconds: number; boundSeconds?: number;
  headRegressed: boolean; localSwitch: boolean; scheduled: boolean; alsoWhenScheduled: boolean;
}
/**
 * Gate 4b-3, the Mac's rule, first failure answers: a snapshot the Mac cannot call fresh refuses everything (fail closed);
 * then consent off or this assistant or Mac not named; then the Mac's own switch; then a launch with no fresh owner message
 * that the consent did not allow. Atum launches never call this.
 */
export function workPlanLaunchDecision(input: WorkPlanLaunchInput): "allowed" | WorkPlanRefusalReason {
  const bound = input.boundSeconds ?? WORK_CONSENT_FRESHNESS_BOUND_SECONDS;
  if (input.headRegressed || input.snapshotAgeSeconds > bound) return "plan_consent_stale";
  if (input.consent !== "on" || !input.agentNamed || !input.macNamed) return "plan_consent_off";
  if (!input.localSwitch) return "plan_switch_off";
  if (input.scheduled && !input.alsoWhenScheduled) return "plan_not_scheduled";
  return "allowed";
}
/** The cloud asks for the plan only when it can succeed; it never retries with another provider. */
export function workCloudPlanDecision(input: { consented: boolean; connected: boolean; consentRevision: number; appliedRevision: number }): "ask" | "hold_consent" | "hold_connect" | "hold_applying" {
  if (!input.consented) return "hold_consent";
  if (!input.connected) return "hold_connect";
  return input.appliedRevision >= input.consentRevision ? "ask" : "hold_applying";
}
