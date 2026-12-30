import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import { AccountPlanModelsSchema } from "./account-connections/index.js";
import { WORK_PLAN_PROVIDERS, WorkGateIdSchema, WorkOwnerEventSchema, WorkRequestIdSchema, WorkRunIdSchema, WorkThreadIdSchema, WorkConsentRecordSchema, WorkConsentSetSchema, WorkConsentRevokeSchema, AccountPlanFactReportSchema, AccountPlanFactReportReplySchema, WorkSubscriptionStateSchema, WorkSubscriptionFactSchema, WorkAgentSubscriptionSchema, WorkSyncPullSchema, WorkSyncChangeSchema, WorkConsentSnapshotSchema, WorkToolsCallRequestSchema } from "./work-route.js";

/** Additive 1.3 readers. The 1/1.1/1.2 readers and wire negotiation stay unchanged. */
export const WORK_RELAY_CONTRACT = "atum.work-route/1.3" as const;
export const WORK_RELAY_PLANS = WORK_PLAN_PROVIDERS;
export const WORK_RELAY_ENABLED_PLANS = WORK_RELAY_PLANS;
export const WORK_RELAY_TOOLS = ["send", "status", "close", "reset", "question"] as const;
export const WORK_RELAY_PREFLIGHT_MAX_MS = 5_000;
export const WorkRelayPlanSchema = z.enum(WORK_RELAY_PLANS);
const counter = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positive = counter.min(1);
const uuid = z.string().uuid();
const room = z.string().check(utf16Min(3)).check(utf16Max(255)).regex(/^![^\s:]+:[^\s]+$/u);
const digest = z.string().regex(/^[a-f0-9]{64}$/u);
const model = z.string().min(1).check(utf16Max(200));
// Compatibility exports share the account-level wire message and validation.
export const WorkRelaySubscriptionReportSchema = AccountPlanFactReportSchema;
export const WorkRelaySubscriptionReportReplySchema = AccountPlanFactReportReplySchema;
export const WorkRelayConsentSetSchema = WorkConsentSetSchema.extend({ provider: WorkRelayPlanSchema }).strict();
export const WorkRelayConsentRevokeSchema = WorkConsentRevokeSchema.extend({ provider: WorkRelayPlanSchema }).strict();
export const WorkRelayConsentRecordSchema = WorkConsentRecordSchema.extend({ provider: WorkRelayPlanSchema }).strict();
export const WorkRelaySubscriptionStateSchema = WorkSubscriptionStateSchema.extend({
  consent: WorkRelayConsentRecordSchema,
  facts: z.array(WorkSubscriptionFactSchema.extend({provider:WorkRelayPlanSchema, models:AccountPlanModelsSchema.optional()}).strict()).max(64)
}).strict();
export const WorkRelayAgentSubscriptionSchema = WorkAgentSubscriptionSchema.extend({ provider: WorkRelayPlanSchema }).strict();
export const WORK_RELAY_EFFORTS = ["low", "medium", "high"] as const;
/** `atum.work-route/1.5` (spec/work-route/v1.5): the owner's chosen Mac rides the selection. Absent means Automatic. */
export const WORK_RELAY_MAC_CHOICE_CONTRACT = "atum.work-route/1.5" as const;
/** The most Macs a plan's ranked `machines` read lists (the same cap as the agent's MCP server list). */
export const WORK_RELAY_MACHINES_MAX = 16;
export const WorkRelaySelectionSchema = z.object({
  provider: z.literal("atum-work"), plan: WorkRelayPlanSchema, model, revision: positive,
  effort: z.enum(WORK_RELAY_EFFORTS).optional(),
  deviceServiceId: uuid.optional(),
}).strict();
/** Ranked best first, by the platform's one Automatic order (spec/work-route/v1.5 §ranking). */
export const WorkRelayMachinesSchema = z.array(uuid).max(WORK_RELAY_MACHINES_MAX)
  .refine(items => new Set(items).size === items.length, "unique Macs");
/** The plan eligibility read's `machines`, one row per plan in catalogue order (sent only with `x-atum-work-selection-device: 1`). */
export const WorkRelayPlanMachinesSchema = z.object({
  plans: z.array(z.object({ plan: WorkRelayPlanSchema, machines: WorkRelayMachinesSchema }).strict()).length(WORK_RELAY_PLANS.length),
}).strict();
export const WorkRelayConsentSchema = WorkConsentRecordSchema.extend({ provider: WorkRelayPlanSchema }).strict().superRefine((v,c) => {
  if (v.state === "off" && (v.agents === "all" || v.agents.length || v.devices.length || v.alsoWhenScheduled)) c.addIssue({code:"custom",message:"off has no scope"});
  if (v.state === "on" && (!v.agents.length || !v.devices.length || v.grantedAt === undefined || !v.revision || v.revokedAt !== undefined)) c.addIssue({code:"custom",message:"on requires scoped, dated consent"});
});
/** IDs only. This exact spelling follows plan §3.3. Unknown keys fail closed. */
export const WorkRelayOwnerArgumentsSchema = z.object({
  request_id: WorkRequestIdSchema, event_id: WorkOwnerEventSchema, room_id: room, selection_rev: positive,
}).strict();
/** R1s standing authority: matched against current Mac consent before admission. */
export const WorkRelayStandingPermitSchema = z.object({
  agentPrincipal:uuid, deviceServiceId:uuid, plan:WorkRelayPlanSchema, consentRevision:positive, alsoWhenScheduled:z.literal(true),
}).strict();
export const WorkRelayScheduledArgumentsSchema = z.object({
  request_id:WorkRequestIdSchema, job_id:z.string().min(1).check(utf16Max(200)), occurrence_id:z.string().min(1).check(utf16Max(200)),
  scheduled_at:counter, job_name:z.string().min(1).check(utf16Max(200)),
  selection_rev:positive, permit:WorkRelayStandingPermitSchema, prompt:z.string().min(1).check(utf16Max(120_000)),
}).strict();
export const WorkRelaySendArgumentsSchema = z.union([WorkRelayOwnerArgumentsSchema, WorkRelayScheduledArgumentsSchema]);
export type WorkRelaySendArguments = z.infer<typeof WorkRelaySendArgumentsSchema>;
export const WorkRelayRequestArgumentsSchema = z.object({request_id: WorkRequestIdSchema}).strict();
const nativeQuestionId = z.string().min(1).check(utf16Max(512));
export const WorkRelayQuestionArgumentsSchema = z.discriminatedUnion("action", [
  WorkRelayRequestArgumentsSchema.extend({ action: z.literal("read") }).strict(),
  WorkRelayRequestArgumentsSchema.extend({
    action: z.literal("respond"),
    question_id: nativeQuestionId,
    question_event_id: WorkOwnerEventSchema,
    event_id: WorkOwnerEventSchema,
  }).strict(),
]);
export const WorkRelayQuestionSchema = z.object({
  id: z.string().min(1).check(utf16Max(512)),
  question: z.string().min(1).check(utf16Max(2400)),
  options: z.array(z.object({
    label: z.string().min(1).check(utf16Max(200)),
    value: z.string().min(1).check(utf16Max(200)).optional(),
  }).strict()).max(12),
  multiSelect: z.boolean().optional(),
  allowCustomAnswer: z.boolean().optional(),
}).strict();
export const WorkRelayQuestionResultSchema = z.discriminatedUnion("questionStatus", [
  z.object({
    gateId: WorkGateIdSchema, requestId: WorkRequestIdSchema, class: z.literal("question"),
    questionStatus: z.literal("pending"), questionId: nativeQuestionId,
    questionText: z.string().min(1).check(utf16Max(18_000)),
    questions: z.tuple([WorkRelayQuestionSchema]),
  }).strict(),
  z.object({
    gateId: WorkGateIdSchema, requestId: WorkRequestIdSchema, class: z.literal("question"),
    questionStatus: z.enum(["none", "answered", "closed", "invalid_answer", "held"]),
  }).strict(),
]);
export const WorkRelayCloseArgumentsSchema = WorkRelayRequestArgumentsSchema;
export const WorkRelayResetArgumentsSchema = WorkRelayRequestArgumentsSchema.extend({room_id:room,floor_event_id:WorkOwnerEventSchema.optional()}).strict();
export const WorkRelayWaitArgumentsSchema = WorkRelayRequestArgumentsSchema.extend({timeoutMs:z.number().int().min(1000).max(50_000).optional()}).strict();
export const WorkRelayResetSchema = z.object({epoch:counter, historyFloor:WorkOwnerEventSchema.nullable()}).strict().superRefine((v,c) => {
  if ((v.epoch === 0) !== (v.historyFloor === null)) c.addIssue({code:"custom",message:"only initial epoch has no floor"});
});
export const WorkRelayBindingSchema = z.object({
  accountId:uuid, agentPrincipal:uuid, roomId:room, deviceServiceId:uuid, routeEpoch:positive, agentGeneration:positive,
  t3SessionId:z.string().min(1), threadId:WorkThreadIdSchema, reset:WorkRelayResetSchema,
  selection:WorkRelaySelectionSchema, providerInstance:z.string().min(1).check(utf16Max(200)), personaRevision:positive,
  accepted:WorkOwnerEventSchema.nullable(), delivered:WorkOwnerEventSchema.nullable(), openRequestId:WorkRequestIdSchema.nullable(),
}).strict();
export const WorkRelayLimitSchema = z.object({
  plan:WorkRelayPlanSchema, state:z.enum(["available","exhausted","unknown"]), observedAt:counter,
  resetsAt:counter.optional(), usedPercent:z.number().min(0).max(100).optional(),
}).strict();
export const WorkRelayFrozenAnswerSchema = z.object({
  runId:WorkRunIdSchema, resultRunId:WorkRunIdSchema, itemId:z.string().min(1).check(utf16Max(200)),
  text:z.string().min(1), sha256:digest, finishedAt:counter,
}).strict();
export const WORK_RELAY_HOLDS = ["waiting_for_mac","approval","question","question_invalid","plan_limit","stop_pending"] as const;
export const WorkRelayOperationSchema = z.object({
  requestId:WorkRequestIdSchema, plan:WorkRelayPlanSchema.optional(), eventId:WorkOwnerEventSchema, roomId:room, resetEpoch:counter,
  phase:z.enum(["admitted","running","held","answered","stopped","failed","empty","cut"]),
  forwarded:z.boolean(), threadId:WorkThreadIdSchema, runId:WorkRunIdSchema.optional(),
  hold:z.enum(WORK_RELAY_HOLDS).optional(), stopOwed:z.boolean(),
}).strict();
const head = {gateId:WorkGateIdSchema, requestId:WorkRequestIdSchema};
/** epoch is the reserved new epoch; stopConfirmed:false never advances gate state. */
export const WorkRelayResetReceiptSchema = z.object({...head,class:z.literal("reset"),receipt:z.literal("reset"),epoch:positive,stopConfirmed:z.boolean()}).strict();
export const WorkRelayReceiptSchema = z.discriminatedUnion("class",[
  WorkRelayResetReceiptSchema,
  z.object({...head,class:z.literal("closed"),receipt:z.literal("closed")}).strict(),
  z.object({...head,class:z.literal("none"),receipt:z.literal("none")}).strict(),
  z.object({...head,class:z.literal("pending"),receipt:z.literal("admitted"),operation:WorkRelayOperationSchema}).strict(),
  z.object({...head,class:z.literal("accepted"),receipt:z.literal("sent"),operation:WorkRelayOperationSchema.extend({runId:WorkRunIdSchema})}).strict(),
  z.object({...head,class:z.literal("refused"),receipt:z.enum(["refused","rejected","void"]),forwarded:z.literal(false),reason:z.string().min(1).check(utf16Max(200))}).strict(),
  z.object({...head,class:z.literal("ambiguous"),receipt:z.literal("admitted"),forwarded:z.boolean(),reason:z.string().min(1).check(utf16Max(200))}).strict(),
  z.object({...head,class:z.literal("revoked"),receipt:z.literal("revoked"),stopConfirmed:z.boolean()}).strict(),
  z.object({...head,class:z.literal("completed"),receipt:z.literal("answered"),answer:WorkRelayFrozenAnswerSchema}).strict(),
  z.object({...head,class:z.literal("terminal"),receipt:z.enum(["empty","failed","stopped","cut"]),finishedAt:counter,stopConfirmed:z.boolean(),reason:z.string().check(utf16Max(200)).optional()}).strict(),
]);
export const WorkRelayStatusArgumentsSchema = z.union([z.object({room_id:room}).strict(), z.object({job_id:z.string().min(1).check(utf16Max(200))}).strict()]);
export const WorkRelayStatusSchema = z.object({
  gateId:WorkGateIdSchema, agentPrincipal:uuid.optional(), scheduledUsage:z.object({runs:counter,windowStart:counter,resetsAt:counter.optional()}).strict().optional(), selection:WorkRelaySelectionSchema.nullable(), reset:WorkRelayResetSchema,
  openOperation:WorkRelayOperationSchema.nullable(), limits:z.array(WorkRelayLimitSchema).max(3),
  consent:WorkRelayConsentSchema, connected:z.boolean(), localSwitch:z.boolean(),
}).strict();
/** Local-only immutable row saved atomically with event claim, before forwarded is marked. */
export const WorkRelayFrozenCallSchema = z.object({
  envelope:WorkRelaySendArgumentsSchema, binding:WorkRelayBindingSchema, paramsHash:digest,
  call:z.discriminatedUnion("tool",[
    z.object({tool:z.literal("t3_thread_launch"),arguments:z.object({projectId:z.string().min(1),message:z.string().min(1),title:z.string().min(1).check(utf16Max(60)),modelSelection:z.object({instanceId:z.string().min(1),model}).strict(),workspaceStrategy:z.object({type:z.literal("root")}).strict(),clientRequestId:WorkRequestIdSchema}).strict()}).strict(),
    z.object({tool:z.literal("t3_thread_send"),arguments:z.object({threadId:WorkThreadIdSchema,message:z.string().min(1),clientRequestId:WorkRequestIdSchema}).strict()}).strict(),
  ]),
  history:z.object({eventIds:z.array(WorkOwnerEventSchema),lowerCursor:WorkOwnerEventSchema.nullable(),floor:WorkOwnerEventSchema.nullable(),upperCutoff:WorkOwnerEventSchema,omittedMessages:counter,omittedBytes:counter}).strict(),
}).strict().superRefine((v,c) => {
  if(v.envelope.request_id !== v.call.arguments.clientRequestId || ("event_id" in v.envelope && v.envelope.event_id !== v.history.upperCutoff) || v.envelope.selection_rev !== v.binding.selection.revision || ("room_id" in v.envelope && v.envelope.room_id !== v.binding.roomId) || v.history.floor !== v.binding.reset.historyFloor) c.addIssue({code:"custom",message:"frozen call must bind exact envelope, selection and history boundary"});
});
export const WorkRelaySyncPullSchema = WorkSyncPullSchema.extend({contract:z.literal("1.3"),planConsent:z.literal(true).optional()}).strict();
/** Never infer non-dispatch from a timeout, absence, terminal failure or ambiguity. */
export function workRelayFallbackAllowed(receipt: z.infer<typeof WorkRelayReceiptSchema>): boolean {
  return receipt.class === "refused" && receipt.forwarded === false;
}

/** `deviceServiceId` absent keeps the stored Mac (an older client never clears it); `null` means Automatic; a UUID names the Mac. */
export const WorkRelaySelectionSetSchema = z.object({agentPrincipal:uuid,expectedRevision:counter,
  selection:WorkRelaySelectionSchema.omit({revision:true,deviceServiceId:true}).extend({deviceServiceId:uuid.nullable().optional()}).strict()}).strict();
/** Invariants shared by the negotiated sync-page formats. */
export function workRelaySyncPageConsistent(page: {
  fromSeq: number; headSeq: number; entitled: string[]; selections: { agentPrincipal: string }[];
}): boolean {
  const entitled = new Set(page.entitled);
  return page.fromSeq <= page.headSeq && entitled.size === page.entitled.length
    && page.selections.every(row => entitled.has(row.agentPrincipal))
    && new Set(page.selections.map(row => row.agentPrincipal)).size === page.selections.length;
}
export const WorkRelaySyncPageSchema = z.object({
 deviceServiceId:uuid,accountId:uuid,issuedAt:counter,fromSeq:counter,headSeq:counter,
 entitled:z.array(uuid).max(256),changes:z.array(WorkSyncChangeSchema).max(256),hasMore:z.boolean(),
 consent:WorkConsentSnapshotSchema,
 planConsents:z.array(WorkConsentSnapshotSchema.extend({provider: WorkRelayPlanSchema, scheduledAgents:z.array(uuid).max(256)})).length(WORK_RELAY_PLANS.length)
   .refine(items => new Set(items.map(item => item.provider)).size === items.length, "unique plans").optional(),
 selections:z.array(z.object({agentPrincipal:uuid,selection:WorkRelaySelectionSchema}).strict()).max(256),
}).strict().superRefine((v,c) => {
 if (!workRelaySyncPageConsistent(v)) c.addIssue({code:"custom",message:"sync preserves head and entitlement invariants"});
});

/** Additional 1.3 overloads; every 1/1.2 tools/call is still accepted unchanged. */
const relayTool = <N extends string,S extends z.ZodTypeAny>(name:N,args:S) => z.object({name:z.literal(name),arguments:args}).strict();
export const WorkRelayToolsCallRequestSchema = z.union([WorkToolsCallRequestSchema,z.object({
 jsonrpc:z.literal("2.0"),id:z.union([counter,z.string().min(1).check(utf16Max(64))]),method:z.literal("tools/call"),params:z.union([
  relayTool("send",WorkRelaySendArgumentsSchema),relayTool("status",WorkRelayStatusArgumentsSchema),
  relayTool("close",WorkRelayCloseArgumentsSchema),relayTool("reset",WorkRelayResetArgumentsSchema),relayTool("request",WorkRelayRequestArgumentsSchema),
  relayTool("question",WorkRelayQuestionArgumentsSchema),relayTool("read",WorkRelayRequestArgumentsSchema),relayTool("wait",WorkRelayWaitArgumentsSchema),
 ]),
}).strict()]);
