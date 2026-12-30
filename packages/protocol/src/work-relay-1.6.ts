import { z } from "zod";
import { AccountPlanModelsSchema } from "./account-connections/index.js";
import {
  WORK_RELAY_PLANS, WorkRelayAgentSubscriptionSchema, WorkRelayConsentRecordSchema,
  WorkRelayConsentRevokeSchema, WorkRelayConsentSetSchema, WorkRelayPlanMachinesSchema,
  WorkRelaySelectionSchema, WorkRelaySelectionSetSchema, WorkRelaySubscriptionStateSchema,
  WorkRelaySyncPageSchema, WorkRelaySyncPullSchema, workRelaySyncPageConsistent,
} from "./work-relay.js";
import {
  AccountPlanFactReportSchema, AccountPlanFactReportReplySchema, WORK_CONSENT_DEVICES_MAX,
  WorkSubscriptionFactSchema, WorkSubscriptionReportSchema, WorkSubscriptionReportReplySchema,
} from "./work-route.js";

export const WORK_RELAY_OPENCODE_GO_CONTRACT = "atum.work-route/1.6" as const;
export const WORK_RELAY_OPENCODE_GO_HEADER = "x-atum-work-opencode-go";
export const WORK_RELAY_OPENCODE_GO_PLAN = "opencode-go" as const;
export const WORK_RELAY_PLANS_16 = [...WORK_RELAY_PLANS, WORK_RELAY_OPENCODE_GO_PLAN] as const;
export const WorkRelayPlan16Schema = z.enum(WORK_RELAY_PLANS_16);
const openCodeGo = z.literal(WORK_RELAY_OPENCODE_GO_PLAN);
const foreground = z.literal(false);
export const WorkRelayOpenCodeGoModelSchema = z.string().max(200).regex(/^opencode-go\/[A-Za-z0-9][A-Za-z0-9._-]*$/u);
const openCodeGoModels = AccountPlanModelsSchema.refine(models =>
  models.every(model => WorkRelayOpenCodeGoModelSchema.safeParse(model.id).success), "native OpenCode Go model IDs");

export const WorkRelaySubscriptionReport16Schema = z.union([
  AccountPlanFactReportSchema,
  WorkSubscriptionReportSchema.extend({ provider: openCodeGo, models: openCodeGoModels.optional() })
    .refine(report => report.state === "connected" || !report.models?.length, "disconnect has no models"),
]);
export const WorkRelaySubscriptionReportReply16Schema = z.union([
  AccountPlanFactReportReplySchema,
  WorkSubscriptionReportReplySchema.extend({ provider: openCodeGo }),
]);

const openCodeGoConsentSet = WorkRelayConsentSetSchema.extend({ provider: openCodeGo, alsoWhenScheduled: foreground });
const openCodeGoConsentRecord = WorkRelayConsentRecordSchema.extend({ provider: openCodeGo, alsoWhenScheduled: foreground });
export const WorkRelayConsentSet16Schema = z.union([WorkRelayConsentSetSchema, openCodeGoConsentSet]);
export const WorkRelayConsentRevoke16Schema = WorkRelayConsentRevokeSchema.extend({ provider: WorkRelayPlan16Schema });
export const WorkRelayConsentRecord16Schema = z.union([WorkRelayConsentRecordSchema, openCodeGoConsentRecord]);
export const WorkRelaySubscriptionState16Schema = z.union([
  WorkRelaySubscriptionStateSchema,
  WorkRelaySubscriptionStateSchema.extend({
    consent: openCodeGoConsentRecord,
    facts: z.array(WorkSubscriptionFactSchema.extend({ provider: openCodeGo, models: openCodeGoModels.optional() })).max(64),
  }),
]);
export const WorkRelayAgentSubscription16Schema = z.union([
  WorkRelayAgentSubscriptionSchema,
  WorkRelayAgentSubscriptionSchema.extend({ provider: openCodeGo, alsoWhenScheduled: foreground }),
]);
export const WorkRelayAgentSubscriptions16Schema = z.strictObject({
  subscriptions: z.array(WorkRelayAgentSubscription16Schema).max(WORK_CONSENT_DEVICES_MAX * WORK_RELAY_PLANS_16.length),
});

const openCodeGoSelection = WorkRelaySelectionSchema.omit({ effort: true }).extend({
  plan: openCodeGo, model: WorkRelayOpenCodeGoModelSchema,
});
const legacySelectionWrite = WorkRelaySelectionSetSchema.shape.selection;
export const WorkRelaySelection16Schema = z.discriminatedUnion("plan", [WorkRelaySelectionSchema, openCodeGoSelection]);
export const WorkRelaySelectionSet16Schema = WorkRelaySelectionSetSchema.extend({
  selection: z.discriminatedUnion("plan", [
    legacySelectionWrite,
    legacySelectionWrite.omit({ effort: true }).extend({ plan: openCodeGo, model: WorkRelayOpenCodeGoModelSchema }),
  ]),
});
export const WorkRelaySelectionBody16Schema = z.discriminatedUnion("plan", [
  WorkRelaySelectionSchema.omit({ revision: true }),
  openCodeGoSelection.omit({ revision: true }),
]);

const planMachines = WorkRelayPlanMachinesSchema.shape.plans.element;
export const WorkRelayPlanMachines16Schema = WorkRelayPlanMachinesSchema.extend({
  plans: z.array(planMachines.extend({ plan: WorkRelayPlan16Schema })).length(WORK_RELAY_PLANS_16.length)
    .refine(rows => rows.every((row, index) => row.plan === WORK_RELAY_PLANS_16[index]), "catalogue order"),
});
export const WorkRelayPlanEligibility16Schema = z.strictObject({
  plans: z.array(z.strictObject({
    plan: WorkRelayPlan16Schema,
    status: z.enum(["selectable", "connect", "unavailable"]),
    models: z.array(AccountPlanModelsSchema.element),
  }).refine(({ plan, status, models }) =>
    (status === "selectable") === (models.length > 0)
    && new Set(models.map(model => model.id)).size === models.length
    && (plan !== WORK_RELAY_OPENCODE_GO_PLAN || models.every(model => WorkRelayOpenCodeGoModelSchema.safeParse(model.id).success)),
  "plan models must match the eligibility and provider")).length(WORK_RELAY_PLANS_16.length)
    .refine(rows => rows.every((row, index) => row.plan === WORK_RELAY_PLANS_16[index]), "catalogue order"),
});

/** The legacy body is also accepted with the 1.6 header. The 1.6 marker is forwarded only after header negotiation. */
export const WorkRelaySyncPull16Schema = WorkRelaySyncPullSchema.extend({ contract: z.enum(["1.3", "1.6"]) });
const planConsent = WorkRelaySyncPageSchema.shape.planConsents.unwrap().element;
export const WorkRelaySyncPage16Schema = z.strictObject({
  ...WorkRelaySyncPageSchema.shape,
  planConsents: z.array(z.discriminatedUnion("provider", [
    planConsent,
    planConsent.extend({ provider: openCodeGo, alsoWhenScheduled: foreground, scheduledAgents: z.tuple([]) }),
  ])).length(WORK_RELAY_PLANS_16.length)
    .refine(rows => new Set(rows.map(row => row.provider)).size === rows.length, "unique plans").optional(),
  selections: z.array(WorkRelaySyncPageSchema.shape.selections.element.extend({ selection: WorkRelaySelection16Schema })).max(256),
}).refine(workRelaySyncPageConsistent, "sync preserves head and entitlement invariants");
