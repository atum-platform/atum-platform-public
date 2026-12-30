import { z } from "zod";
import { ACCOUNT_CONNECTIONS_PROFILE, ACCOUNT_PLAN_MODELS_MAX, ACCOUNT_PLAN_PROVIDERS, AccountPlanModelsSchema } from "./account-connections/index.js";
import { ChatGptRelayStatusSchema } from "./chatgpt-relay.js";
import { ModelChoiceProviderSnapshotSchema, ModelDestinationSnapshotSchema } from "./model-choice.js";
import { ProviderConnectionsStatusSchema } from "./provider-connections.js";
import { utf16Max } from "./utf16-string-bounds.ts";
import { WorkAccountConsentRecordSchema } from "./work-account-consent.js";
import {
  WORK_RELAY_OPENCODE_GO_PLAN,
  WORK_RELAY_PLANS_16,
  WorkRelayConsentRecord16Schema,
  WorkRelayOpenCodeGoModelSchema,
  WorkRelayPlan16Schema,
} from "./work-relay-1.6.js";
import { WORK_MODEL_EFFORTS, WorkRelayStoredSelectionBodySchema } from "./work-relay-effort-v2.js";
import { WORK_RELAY_PLANS, WorkRelayMachinesSchema, WorkRelayPlanSchema } from "./work-relay.js";

/**
 * REQ-SUBSCRIPTION-RELAY-10X-01 Slice 1:
 * Additive contracts for real-time 30 s Work Mac heartbeat liveness, single-RPC
 * `work_account_snapshot`, merged `planEligibility` with live-ranked machines,
 * and consolidated `GET /api/matrix/v1/agents/model-bootstrap`.
 *
 * Zero secrets, OAuth tokens, or Google content may ever appear in any payload.
 */
export const WORK_LIVENESS_STATES = ["online", "degraded", "sleeping", "offline"] as const;
export type WorkLivenessState = (typeof WORK_LIVENESS_STATES)[number];
export const WorkLivenessStateSchema = z.enum(WORK_LIVENESS_STATES);

export const WORK_LIVENESS_SOURCES = ["heartbeat", "legacy_fact"] as const;
export type WorkLivenessSource = (typeof WORK_LIVENESS_SOURCES)[number];
export const WorkLivenessSourceSchema = z.enum(WORK_LIVENESS_SOURCES);

export const WORK_HEARTBEAT_INTERVAL_SECONDS = 30;
export const WORK_HEARTBEAT_ONLINE_WINDOW_SECONDS = 90;
export const WORK_HEARTBEAT_DEGRADED_WINDOW_SECONDS = 300;
export const WORK_LEGACY_FACT_ONLINE_WINDOW_SECONDS = 5_400;
export const WORK_HEARTBEAT_MAX_RTT_MS = 600_000;

export const WORK_ACCOUNT_SNAPSHOT_PROFILE = "atum.work-account-snapshot/1" as const;
export const AGENT_MODEL_BOOTSTRAP_PROFILE = "atum.agent-model-bootstrap/1" as const;
export const AGENT_MODEL_BOOTSTRAP_AGENTS_MAX = 64;

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const safe = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positive = safe.min(1);
const routeEpoch = z.number().int().min(1).max(999_999_999);
const rttMs = z.number().int().min(0).max(WORK_HEARTBEAT_MAX_RTT_MS);
const effort = z.enum(WORK_MODEL_EFFORTS);

const forbiddenBootstrapKey = /secret|token|api_key|authorization|password|credential/iu;
const forbiddenBootstrapExact = new Set(["baseUrl", "endpoint", "url"]);

/** Defense-in-depth guard: reject any credential, OAuth token, or secret field anywhere in bootstrap/snapshot data. */
function withoutSecrets<T extends z.ZodType>(schema: T) {
  return z.unknown().superRefine((input, ctx) => {
    const walk = (value: unknown, path: (string | number)[]): void => {
      if (Array.isArray(value)) {
        value.forEach((child, index) => walk(child, [...path, index]));
      } else if (value !== null && typeof value === "object") {
        for (const [key, child] of Object.entries(value)) {
          if (forbiddenBootstrapKey.test(key) || forbiddenBootstrapExact.has(key)) {
            ctx.addIssue({ code: "custom", message: "forbidden_field", path: [...path, key] });
          }
          walk(child, [...path, key]);
        }
      }
    };
    walk(input, []);
  }).pipe(schema);
}

// ── 1. Real-time Mac heartbeat (`work_heartbeat`) ───────────────────────────────────────────────────

/** Request body for `operation: "work_heartbeat"`. Bound to owner + active Work route epoch; timestamps are server-owned. */
export const WorkHeartbeatRequestSchema = z.object({
  deviceServiceId: uuid,
  accountId: uuid,
  routeEpoch,
  tunnelState: WorkLivenessStateSchema,
  avgRttMs: rttMs.optional(),
}).strict();
export const WorkHeartbeatSchema = WorkHeartbeatRequestSchema;
export type WorkHeartbeatRequest = z.infer<typeof WorkHeartbeatRequestSchema>;
export type WorkHeartbeat = WorkHeartbeatRequest;

export const WorkHeartbeatReplySchema = z.object({
  deviceServiceId: uuid,
  routeEpoch,
  tunnelState: WorkLivenessStateSchema,
  liveness: WorkLivenessStateSchema,
  livenessSource: z.literal("heartbeat"),
  lastHeartbeatAt: safe,
  recordedAt: safe,
  avgRttMs: rttMs.optional(),
}).strict();
export type WorkHeartbeatReply = z.infer<typeof WorkHeartbeatReplySchema>;

// ── 2. Account-level Work & subscriptions snapshot (`work_account_snapshot`) ───────────────────────

export const WorkAccountSnapshotRequestSchema = z.object({}).strict();
export type WorkAccountSnapshotRequest = z.infer<typeof WorkAccountSnapshotRequestSchema>;

export const WorkSnapshotModelSchema = AccountPlanModelsSchema.element.extend({
  efforts: z.array(effort).min(1).max(WORK_MODEL_EFFORTS.length)
    .refine(levels => new Set(levels).size === levels.length, "unique effort levels").optional(),
  defaultEffort: effort.optional(),
}).strict().refine(
  model => model.defaultEffort === undefined || Boolean(model.efforts?.includes(model.defaultEffort)),
  "defaultEffort must be advertised in efforts",
);
export type WorkSnapshotModel = z.infer<typeof WorkSnapshotModelSchema>;

const snapshotModels = z.array(WorkSnapshotModelSchema).max(ACCOUNT_PLAN_MODELS_MAX)
  .refine(models => new Set(models.map(m => m.id)).size === models.length, "unique model IDs");

const openCodeGoSnapshotModels = AccountPlanModelsSchema.refine(
  models => models.every(model => WorkRelayOpenCodeGoModelSchema.safeParse(model.id).success),
  "native OpenCode Go model IDs",
);

const planFactBase = {
  deviceServiceId: uuid,
  status: z.enum(["connected", "disconnected", "stale"]),
  observedAt: safe.optional(),
  displayName: z.string().min(1).check(utf16Max(64)).optional(),
  liveness: WorkLivenessStateSchema,
  livenessSource: WorkLivenessSourceSchema,
  lastHeartbeatAt: safe.optional(),
  avgRttMs: rttMs.optional(),
};

function refinePlanFactLiveness<T extends { livenessSource: WorkLivenessSource; lastHeartbeatAt?: number | undefined; avgRttMs?: number | undefined }>(
  schema: z.ZodType<T>,
) {
  return schema.superRefine((value, ctx) => {
    if (value.livenessSource === "heartbeat" && value.lastHeartbeatAt === undefined) {
      ctx.addIssue({ code: "custom", path: ["lastHeartbeatAt"], message: "heartbeat liveness requires lastHeartbeatAt" });
    }
    if (value.livenessSource === "legacy_fact" && (value.lastHeartbeatAt !== undefined || value.avgRttMs !== undefined)) {
      ctx.addIssue({ code: "custom", path: ["livenessSource"], message: "legacy_fact has no heartbeat telemetry" });
    }
  });
}

function makePlanSnapshotEntrySchema<P extends (typeof WORK_RELAY_PLANS_16)[number]>(plan: P) {
  const isGo = plan === WORK_RELAY_OPENCODE_GO_PLAN;
  const factSchema = refinePlanFactLiveness(z.object({
    ...planFactBase,
    provider: z.literal(plan),
    models: (isGo ? openCodeGoSnapshotModels : snapshotModels).optional(),
  }).strict());
  const consentSchema = WorkRelayConsentRecord16Schema.refine(
    record => record.provider === plan && (!isGo || record.alsoWhenScheduled === false),
    `consent must match plan ${plan}`,
  );
  return z.object({
    consent: consentSchema,
    facts: z.array(factSchema).max(64),
    rankedMachines: WorkRelayMachinesSchema,
  }).strict();
}

export const WorkSnapshotPlanFactSchema = refinePlanFactLiveness(z.object({
  ...planFactBase,
  provider: WorkRelayPlan16Schema,
  models: snapshotModels.optional(),
}).strict());
export type WorkSnapshotPlanFact = z.infer<typeof WorkSnapshotPlanFactSchema>;

export const WorkAccountSnapshotPlansSchema = z.object({
  codex: makePlanSnapshotEntrySchema("codex"),
  claude: makePlanSnapshotEntrySchema("claude"),
  antigravity: makePlanSnapshotEntrySchema("antigravity"),
  "opencode-go": makePlanSnapshotEntrySchema("opencode-go"),
}).strict();
export type WorkAccountSnapshotPlans = z.infer<typeof WorkAccountSnapshotPlansSchema>;

export const WorkAccountSnapshotSubscriptionsSchema = z.object({
  chatGptRelay: ChatGptRelayStatusSchema,
  openCodeGo: ProviderConnectionsStatusSchema,
}).strict();
export type WorkAccountSnapshotSubscriptions = z.infer<typeof WorkAccountSnapshotSubscriptionsSchema>;

const connectionStatus = z.enum(["connected", "needs_attention", "not_connected"]);
const connectionLabel = (max: number) => z.string().min(1).check(utf16Max(max)).regex(/^[^@\p{Cc}]+$/u);
const connectionModel = z.object({
  id: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$/u),
  displayName: connectionLabel(200),
}).strict();
const connectionDevice = z.object({
  deviceServiceId: uuid,
  displayName: connectionLabel(128),
  status: z.enum(["connected", "stale"]),
  observedAt: safe,
}).strict();
const connectionReach = z.object({
  chat: z.enum(["direct", "relay", "none"]),
  work: z.enum(["native", "none"]),
  agents: z.literal("all"),
}).strict();
const workPlanConnectionId = z.enum(ACCOUNT_PLAN_PROVIDERS);

/**
 * Strictly non-Google Work & model provider connection summaries.
 * Google integration/admission status and other non-model connections are forbidden on this surface.
 */
export const WorkSnapshotAccountConnectionSchema = z.union([
  z.object({
    id: workPlanConnectionId,
    kind: z.literal("plan"),
    provider: workPlanConnectionId,
    custody: z.literal("device"),
    status: connectionStatus,
    devices: z.array(connectionDevice).max(64),
    models: z.array(connectionModel),
    reach: connectionReach,
  }).strict(),
  z.object({
    id: z.literal("opencode_go"),
    kind: z.literal("apiKey"),
    provider: z.literal("opencode_go"),
    custody: z.literal("cloud"),
    status: connectionStatus,
    models: z.array(connectionModel).optional(),
    reach: connectionReach,
  }).strict(),
]).refine(connection => connection.id === connection.provider, "stable connection ID");
export type WorkSnapshotAccountConnection = z.infer<typeof WorkSnapshotAccountConnectionSchema>;

export const WorkSnapshotAccountConnectionsSchema = z.object({
  profile: z.literal(ACCOUNT_CONNECTIONS_PROFILE),
  connections: z.array(WorkSnapshotAccountConnectionSchema)
    .refine(rows => new Set(rows.map(row => row.id)).size === rows.length, "unique connection IDs"),
}).strict();
export type WorkSnapshotAccountConnections = z.infer<typeof WorkSnapshotAccountConnectionsSchema>;

export const WorkAccountSnapshotSchema = withoutSecrets(z.object({
  profile: z.literal(WORK_ACCOUNT_SNAPSHOT_PROFILE),
  issuedAt: safe,
  snapshotRevision: safe,
  accountConsent: WorkAccountConsentRecordSchema,
  plans: WorkAccountSnapshotPlansSchema,
  accountConnections: WorkSnapshotAccountConnectionsSchema,
  subscriptions: WorkAccountSnapshotSubscriptionsSchema,
}).strict());
export type WorkAccountSnapshot = z.infer<typeof WorkAccountSnapshotSchema>;

// ── 3. Merged plan eligibility + live-ranked machines ──────────────────────────────────────────────

const eligibilityRowConsistent = ({ plan, status, models }: { plan: string; status: string; models: Array<{ id: string }> }) =>
  (status === "selectable") === (models.length > 0)
  && new Set(models.map(model => model.id)).size === models.length
  && (plan !== WORK_RELAY_OPENCODE_GO_PLAN || models.every(model => WorkRelayOpenCodeGoModelSchema.safeParse(model.id).success));

const workPlanEligibilityWithMachinesRowBase = z.object({
  plan: WorkRelayPlan16Schema,
  status: z.enum(["selectable", "connect", "unavailable"]),
  models: z.array(AccountPlanModelsSchema.element),
  machines: WorkRelayMachinesSchema,
}).strict();

export const WorkPlanEligibilityWithMachinesRowSchema = workPlanEligibilityWithMachinesRowBase.refine(
  eligibilityRowConsistent,
  "plan models must match eligibility and provider",
);
export type WorkPlanEligibilityWithMachinesRow = z.infer<typeof WorkPlanEligibilityWithMachinesRowSchema>;

const legacyWorkPlanEligibilityWithMachinesRow = workPlanEligibilityWithMachinesRowBase.extend({
  plan: WorkRelayPlanSchema,
}).strict().refine(eligibilityRowConsistent, "plan models must match eligibility and provider");

export const WorkPlanEligibilityWithMachinesSchema = z.object({
  plans: z.array(legacyWorkPlanEligibilityWithMachinesRow)
    .length(WORK_RELAY_PLANS.length)
    .refine(rows => rows.every((row, index) => row.plan === WORK_RELAY_PLANS[index]), "catalogue order"),
}).strict();
export type WorkPlanEligibilityWithMachines = z.infer<typeof WorkPlanEligibilityWithMachinesSchema>;

export const WorkPlanEligibilityWithMachines16Schema = z.object({
  plans: z.array(WorkPlanEligibilityWithMachinesRowSchema)
    .length(WORK_RELAY_PLANS_16.length)
    .refine(rows => rows.every((row, index) => row.plan === WORK_RELAY_PLANS_16[index]), "catalogue order"),
}).strict();
export type WorkPlanEligibilityWithMachines16 = z.infer<typeof WorkPlanEligibilityWithMachines16Schema>;

// ── 4. Consolidated `GET /api/matrix/v1/agents/model-bootstrap` ────────────────────────────────────

export const AgentHomePlacementSummarySchema = z.object({
  locationKind: z.enum(["cloud", "mac"]),
  deviceServiceId: uuid.nullable(),
  homeEpoch: positive,
  placementRevision: positive,
  moveInProgress: z.boolean(),
}).strict().superRefine((value, ctx) => {
  if ((value.locationKind === "cloud") !== (value.deviceServiceId === null)) {
    ctx.addIssue({
      code: "custom",
      path: ["deviceServiceId"],
      message: "cloud placement has null deviceServiceId; mac placement requires deviceServiceId",
    });
  }
});
export type AgentHomePlacementSummary = z.infer<typeof AgentHomePlacementSummarySchema>;

export const AgentModelBootstrapWorkSelectionSchema = z.object({
  revision: safe,
  selection: WorkRelayStoredSelectionBodySchema.nullable(),
  efforts: z.array(effort).min(1).max(WORK_MODEL_EFFORTS.length)
    .refine(levels => new Set(levels).size === levels.length, "unique efforts"),
}).strict();
export type AgentModelBootstrapWorkSelection = z.infer<typeof AgentModelBootstrapWorkSelectionSchema>;

export const AgentModelBootstrapEntrySchema = z.object({
  agentPrincipal: uuid,
  cloudOffer: ModelChoiceProviderSnapshotSchema,
  destinations: ModelDestinationSnapshotSchema,
  workSelection: AgentModelBootstrapWorkSelectionSchema,
  planEligibility: WorkPlanEligibilityWithMachines16Schema,
  homePlacementSummary: AgentHomePlacementSummarySchema.nullable(),
}).strict().superRefine((value, ctx) => {
  if (value.cloudOffer.agentPrincipal !== value.agentPrincipal) {
    ctx.addIssue({ code: "custom", path: ["cloudOffer", "agentPrincipal"], message: "agentPrincipal mismatch" });
  }
  if (value.destinations.agentPrincipal !== value.agentPrincipal) {
    ctx.addIssue({ code: "custom", path: ["destinations", "agentPrincipal"], message: "agentPrincipal mismatch" });
  }
});
export type AgentModelBootstrapEntry = z.infer<typeof AgentModelBootstrapEntrySchema>;

export const AgentModelBootstrapSchema = withoutSecrets(z.object({
  profile: z.literal(AGENT_MODEL_BOOTSTRAP_PROFILE),
  issuedAt: safe,
  snapshotRevision: safe,
  agents: z.array(AgentModelBootstrapEntrySchema).max(AGENT_MODEL_BOOTSTRAP_AGENTS_MAX)
    .refine(rows => new Set(rows.map(row => row.agentPrincipal)).size === rows.length, "unique agents"),
  accountSnapshot: WorkAccountSnapshotSchema.optional(),
}).strict());
export type AgentModelBootstrap = z.infer<typeof AgentModelBootstrapSchema>;
