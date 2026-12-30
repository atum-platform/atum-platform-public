import { z } from "zod";
import { utf16Length, utf16Max, utf16Min } from "./utf16-string-bounds.ts";

import {
  AgentHomeExecutorLeaseFenceSchema,
  AgentHomeExecutorSignedMetaSchema,
  AgentHomeLocationSchema,
  AgentHomeMoveCommitSchema,
  AgentHomePlacementRecordSchema,
  type AgentHomeLocation,
  type AgentHomePlacementRecord,
} from "./agent-home-placement.js";

export const AGENT_HOME_PLACEMENT_CONNECTION_PREVIOUS_PROFILE = "atum.agent-home/2.4" as const;
export const AGENT_HOME_PLACEMENT_CONNECTION_PROFILE = "atum.agent-home/2.5" as const;
export const AGENT_HOME_PLACEMENT_CONNECTION_PROFILES = [
  AGENT_HOME_PLACEMENT_CONNECTION_PREVIOUS_PROFILE,
  AGENT_HOME_PLACEMENT_CONNECTION_PROFILE,
] as const;
export const AgentHomePlacementConnectionProfileSchema = z.enum(AGENT_HOME_PLACEMENT_CONNECTION_PROFILES);
export const AGENT_HOME_OFFLINE_POLICY = "wait_for_home" as const;
export const ATUM_MANAGED_CONNECTION_REF = "conn_atummanaged000001" as const;
export const AGENT_HOME_OWNER_SURFACES = ["phone", "desktop"] as const;
export const AGENT_HOME_OWNER_WRITE_MESSAGES = [
  "owner.home.move.preflight-request",
  "owner.home.move.request",
  "owner.home.move.cancel",
  "owner.home.model-choice.write",
] as const;
export const MAC_CATALOG_CLOCK_SKEW_MS = 300_000;
export const MAC_CATALOG_FRESHNESS_MAX_MS = 300_000;
export const AGENT_HOME_FEATURE_LOSS_CODES = [
  "google_protected_route",
  "protected_private_skill",
  "cloud_browser_session",
  "cloud_computer",
  "drive_publication",
  "routine_execution",
  "push_delivery",
  "changes_since_last_checkpoint_lost",
  "model_source_changes_to_atum",
  "local_tools_unavailable",
  "local_files_unavailable",
  "local_browser_sessions_unavailable",
  "conversation_overrides_cleared",
] as const;
export const AGENT_HOME_PREFLIGHT_BLOCK_REASONS = [
  "unknown_export_class",
  "target_unavailable",
  "connection_unavailable",
  "catalog_stale",
  "not_eligible",
  "cloud_controller_version_unsupported",
] as const;
export const AGENT_HOME_OWNER_REFUSAL_REASONS = [
  "another_move_in_progress",
  "stale",
  "not_eligible",
  "preflight_required",
  "preflight_expired",
  "feature_losses_changed",
  "cloud_controller_version_unsupported",
  "catalog_stale",
  "idempotency_conflict",
  "committed_epoch_preserved",
  "surface_mismatch",
] as const;
export const AGENT_HOME_MOVE_FAILURE_REASONS = [
  "preflight_stale",
  "target_unavailable",
  "source_unreachable",
  "drain_failed",
  "archive_export_failed",
  "archive_conversion_failed",
  "archive_import_failed",
  "integrity_check_failed",
  "placement_conflict",
  "model_unavailable",
  "owner_cancelled",
  "superseded",
  "sleep_budget_elapsed",
  "destination_unreachable",
] as const;
export const MAC_CONNECTION_PROVIDER_LABELS = [
  "Atum",
  "ChatGPT",
  "OpenAI API",
  "Anthropic API",
  "Google API",
  "OpenRouter API",
  "Local model",
] as const;

const forbiddenPrivateKey = /secret|token|api_key|authorization|password|credential|account.*id|workload.*key/iu;
const safePrivateAssertions = new Set(["workloadKeysExposed", "credentialMaterialIncluded"]);

function sanitizedMessage<T extends z.ZodType>(schema: T) {
  return z.unknown().superRefine((input, context) => {
    const walk = (value: unknown, path: (string | number)[]): void => {
      if (Array.isArray(value)) value.forEach((child, index) => walk(child, [...path, index]));
      else if (value !== null && typeof value === "object") {
        for (const [key, child] of Object.entries(value)) {
          if (!safePrivateAssertions.has(key) && forbiddenPrivateKey.test(key)) {
            context.addIssue({ code: "custom", message: "forbidden_field", path: [...path, key] });
          }
          walk(child, [...path, key]);
        }
      }
    };
    walk(input, []);
  }).pipe(schema);
}

const positiveInteger = z.number().int().positive().max(Number.MAX_SAFE_INTEGER);
const nonnegativeInteger = z.number().int().nonnegative().max(Number.MAX_SAFE_INTEGER);
const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const sha256 = z.string().regex(/^[0-9a-f]{64}$/u);
const b64uSha256 = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const signature = z.string().regex(/^[A-Za-z0-9_-]{86}$/u);
const userId = z.string().check(utf16Min(4)).check(utf16Max(1024)).regex(/^@[!-9;-~]+:[!-~]+$/u);
const boundedText = (maximum: number) => z.string().refine(
  value => [...value].length >= 1 && [...value].length <= maximum,
  "bounded Unicode text",
);
const modelRef = boundedText(200).pipe(z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._/-]*$/u));
const effort = z.enum(["low", "medium", "high", "max"]);
const managedEffort = z.enum(["low", "medium", "high"]);
const connectionRef = z.string().check(utf16Min(21)).check(utf16Max(69)).regex(/^conn_[A-Za-z0-9_-]{16,64}$/u);
const modelSource = z.union([
  z.literal("atum"),
  z.literal("chatgpt_plan"),
  z.string().check(utf16Min(9)).check(utf16Max(80)).regex(/^own_key:[a-z0-9][a-z0-9_-]*$/u),
]);
const ownerSurface = z.enum(AGENT_HOME_OWNER_SURFACES);

const signedMetaBase = {
  requestId: uuid,
  commandId: uuid,
  signerKeyId: b64uSha256,
  sequence: positiveInteger,
  issuedAt: nonnegativeInteger,
  expiresAt: nonnegativeInteger,
  nonce: b64uSha256,
  signature,
};
const PlatformSignedMetaSchema = z.object({ ...signedMetaBase, signer: z.literal("platform_controller") }).strict();
const CloudWorkloadSignedMetaSchema = z.object({ ...signedMetaBase, signer: z.literal("cloud_workload") }).strict();
export const AgentHomeOwnerClientSignedMetaSchema = z.object({
  ...signedMetaBase,
  signer: z.literal("owner_client"),
  surface: ownerSurface,
  authenticatedChannel: ownerSurface,
}).strict().superRefine((value, context) => {
  if (value.surface !== value.authenticatedChannel) {
    context.addIssue({ code: "custom", message: "surface_mismatch", path: ["authenticatedChannel"] });
  }
});
export const AgentHomeOwnerBearerMetaSchema = z.object({
  requestId: uuid,
  surface: ownerSurface,
  authenticatedChannel: ownerSurface,
}).strict().superRefine((value, context) => {
  if (value.surface !== value.authenticatedChannel) {
    context.addIssue({ code: "custom", message: "surface_mismatch", path: ["authenticatedChannel"] });
  }
});
export const AgentHomeOwnerWriteMetaSchema = z.union([
  AgentHomeOwnerClientSignedMetaSchema,
  AgentHomeOwnerBearerMetaSchema,
]);
export type AgentHomeOwnerWriteMeta = z.infer<typeof AgentHomeOwnerWriteMetaSchema>;
const MacExecutorSignedMetaSchema = AgentHomeExecutorSignedMetaSchema.refine(
  value => value.signer === "mac_executor",
  { message: "mac_executor_required", path: ["signer"] },
);

function checkSignedLifetime(meta: { issuedAt: number; expiresAt: number }, context: z.RefinementCtx): void {
  if (meta.expiresAt <= meta.issuedAt || meta.expiresAt > meta.issuedAt + 7_200_000) {
    context.addIssue({ code: "custom", message: "signed_message_window", path: ["meta", "expiresAt"] });
  }
}

function isOwnerClientSignedMeta(
  meta: AgentHomeOwnerWriteMeta,
): meta is z.infer<typeof AgentHomeOwnerClientSignedMetaSchema> {
  return "signature" in meta;
}

function locationEqual(left: AgentHomeLocation, right: AgentHomeLocation): boolean {
  return left.kind === right.kind
    && (left.kind === "cloud" || left.deviceServiceId === (right as { kind: "mac"; deviceServiceId: string }).deviceServiceId);
}
function destinationFor(location: AgentHomeLocation): string {
  return location.kind === "cloud" ? "cloud" : `mac:${location.deviceServiceId}`;
}
function sameJson(left: unknown, right: unknown): boolean {
  return JSON.stringify(left) === JSON.stringify(right);
}
function sortedUnique<T extends string>(values: readonly T[]): boolean {
  if (new Set(values).size !== values.length) return false;
  return values.every((value, index) => index === 0 || values[index - 1]! < value);
}

export const AgentHomeOwnerSurfaceSchema = ownerSurface;
export const AgentHomeFeatureLossCodeSchema = z.enum(AGENT_HOME_FEATURE_LOSS_CODES);
export const AgentHomeMoveFailureReasonSchema = z.enum(AGENT_HOME_MOVE_FAILURE_REASONS);
const FeatureLossSetSchema = z.array(AgentHomeFeatureLossCodeSchema)
  .max(AGENT_HOME_FEATURE_LOSS_CODES.length)
  .refine(sortedUnique, "sorted_unique_feature_losses");
const CheckpointLossDisclosureSchema = z.discriminatedUnion("state", [
  z.object({ state: z.literal("not_required") }).strict(),
  z.object({
    state: z.literal("disclosed"),
    lossCode: z.literal("changes_since_last_checkpoint_lost"),
    lastCheckpointAtPlatform: nonnegativeInteger,
  }).strict(),
]);

export const PlacementModelChoiceSchema = z.union([
  z.object({
    destination: z.literal("cloud"),
    source: z.literal("atum"),
    connectionRef: z.literal(ATUM_MANAGED_CONNECTION_REF),
    model: modelRef,
    effort: managedEffort,
  }).strict(),
  z.object({
    destination: z.string().check(utf16Length(40)).regex(/^mac:[0-9a-f-]{36}$/u),
    deviceServiceId: uuid,
    source: z.literal("atum"),
    connectionRef,
    model: modelRef,
    effort: managedEffort,
  }).strict(),
  z.object({
    destination: z.string().check(utf16Length(40)).regex(/^mac:[0-9a-f-]{36}$/u),
    deviceServiceId: uuid,
    source: z.literal("chatgpt_plan"),
    connectionRef,
    model: modelRef,
    effort,
  }).strict(),
  z.object({
    destination: z.string().check(utf16Length(40)).regex(/^mac:[0-9a-f-]{36}$/u),
    deviceServiceId: uuid,
    source: z.string().check(utf16Min(9)).check(utf16Max(80)).regex(/^own_key:[a-z0-9][a-z0-9_-]*$/u),
    connectionRef,
    model: modelRef,
    effort,
  }).strict(),
]).superRefine((value, context) => {
  if ("deviceServiceId" in value && value.destination !== `mac:${value.deviceServiceId}`) {
    context.addIssue({ code: "custom", message: "choice_destination_device_mismatch", path: ["destination"] });
  }
});
export type PlacementModelChoice = z.infer<typeof PlacementModelChoiceSchema>;

const OwnerActiveMoveSchema = z.object({
  moveId: uuid,
  status: z.enum(["requested", "draining", "ready_to_commit"]),
  source: AgentHomeLocationSchema,
  target: AgentHomeLocationSchema,
}).strict();
const OwnerPlacementSchema = z.object({
  ownerUserId: userId,
  agentPrincipal: uuid,
  homeId: uuid,
  location: AgentHomeLocationSchema,
  homeEpoch: positiveInteger,
  activeMove: OwnerActiveMoveSchema.nullable(),
}).strict();
export const AgentHomeOwnerReachabilitySchema = z.discriminatedUnion("state", [
  z.object({ state: z.literal("reachable"), lastSeenAtPlatform: nonnegativeInteger }).strict(),
  z.object({ state: z.literal("asleep"), lastSeenAtPlatform: nonnegativeInteger }).strict(),
  z.object({ state: z.literal("offline"), lastSeenAtPlatform: nonnegativeInteger.nullable() }).strict(),
]);
export const AgentHomeEligibleNamedDeviceSchema = z.discriminatedUnion("eligibility", [
  z.object({ deviceServiceId: uuid, displayName: boundedText(120), eligibility: z.literal("ready") }).strict(),
  z.object({
    deviceServiceId: uuid,
    displayName: boundedText(120),
    eligibility: z.literal("unavailable"),
    reason: z.enum(["offline", "not_enrolled", "version_unsupported", "home_conflict", "catalog_unavailable"]),
  }).strict(),
]);
const MoveCapabilitySchema = z.discriminatedUnion("state", [
  z.object({ state: z.literal("available"), profile: AgentHomePlacementConnectionProfileSchema }).strict(),
  z.object({ state: z.literal("unavailable"), reason: z.enum(["client_update_required", "platform_not_ready"]) }).strict(),
]);
export const AgentHomeOwnerPlacementSnapshotSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  profile: AgentHomePlacementConnectionProfileSchema,
  ownerUserId: userId,
  agentPrincipal: uuid,
  placement: OwnerPlacementSchema,
  currentHomeReachability: AgentHomeOwnerReachabilitySchema,
  eligibleDevices: z.array(AgentHomeEligibleNamedDeviceSchema).max(64),
  moveCapability: MoveCapabilitySchema,
  observedAtPlatform: nonnegativeInteger,
}).strict().superRefine((value, context) => {
  checkSignedLifetime(value.meta, context);
  if (value.ownerUserId !== value.placement.ownerUserId) {
    context.addIssue({ code: "custom", message: "owner_binding_mismatch", path: ["placement", "ownerUserId"] });
  }
  if (value.agentPrincipal !== value.placement.agentPrincipal) {
    context.addIssue({ code: "custom", message: "agent_binding_mismatch", path: ["placement", "agentPrincipal"] });
  }
  const devices = value.eligibleDevices.map(device => device.deviceServiceId);
  if (new Set(devices).size !== devices.length) {
    context.addIssue({ code: "custom", message: "duplicate_device", path: ["eligibleDevices"] });
  }
}));

export const AgentHomeOwnerPreflightRequestSchema = sanitizedMessage(z.object({
  meta: AgentHomeOwnerWriteMetaSchema,
  idempotencyKey: uuid,
  agentPrincipal: uuid,
  target: AgentHomeLocationSchema,
  chosenModel: PlacementModelChoiceSchema,
  catalogRevision: nonnegativeInteger,
  expectedHomeEpoch: positiveInteger,
  expectedActiveMoveId: uuid.nullable(),
}).strict().superRefine((value, context) => {
  if (isOwnerClientSignedMeta(value.meta)) checkSignedLifetime(value.meta, context);
  if (value.chosenModel.destination !== destinationFor(value.target)) {
    context.addIssue({ code: "custom", message: "model_target_mismatch", path: ["chosenModel", "destination"] });
  }
  if (value.target.kind === "cloud" && value.catalogRevision !== 0) {
    context.addIssue({ code: "custom", message: "cloud_catalog_revision_zero", path: ["catalogRevision"] });
  }
}));

const PreflightCommonSchema = z.object({
  meta: PlatformSignedMetaSchema,
  requestId: uuid,
  preflightId: uuid,
  preflightRevision: positiveInteger,
  ownerUserId: userId,
  agentPrincipal: uuid,
  source: AgentHomeLocationSchema,
  target: AgentHomeLocationSchema,
  chosenModel: PlacementModelChoiceSchema,
  catalogRevision: nonnegativeInteger,
  expectedHomeEpoch: positiveInteger,
  expectedActiveMoveId: uuid.nullable(),
  featureInventoryRevision: positiveInteger,
  evaluatedAtPlatform: nonnegativeInteger,
  expiresAtPlatform: nonnegativeInteger,
  sourceReachability: AgentHomeOwnerReachabilitySchema,
  lastCheckpointAtPlatform: nonnegativeInteger.nullable(),
  checkpointLoss: CheckpointLossDisclosureSchema,
  conversationOverrideCount: nonnegativeInteger,
  featureLosses: FeatureLossSetSchema,
}).strict().superRefine((value, context) => {
  checkSignedLifetime(value.meta, context);
  if (locationEqual(value.source, value.target)) {
    context.addIssue({ code: "custom", message: "move_target_matches_source", path: ["target"] });
  }
  if (value.expiresAtPlatform <= value.evaluatedAtPlatform) {
    context.addIssue({ code: "custom", message: "preflight_expiry", path: ["expiresAtPlatform"] });
  }
  if (value.chosenModel.destination !== destinationFor(value.target)) {
    context.addIssue({ code: "custom", message: "model_target_mismatch", path: ["chosenModel", "destination"] });
  }
  if (value.target.kind === "cloud" && value.catalogRevision !== 0) {
    context.addIssue({ code: "custom", message: "cloud_catalog_revision_zero", path: ["catalogRevision"] });
  }
  const lossSet = new Set(value.featureLosses);
  if (value.source.kind === "mac" && value.sourceReachability.state !== "reachable") {
    if (!lossSet.has("changes_since_last_checkpoint_lost") || value.lastCheckpointAtPlatform === null
      || value.checkpointLoss.state !== "disclosed"
      || value.checkpointLoss.lastCheckpointAtPlatform !== value.lastCheckpointAtPlatform) {
      context.addIssue({ code: "custom", message: "unreachable_checkpoint_loss_disclosure", path: ["featureLosses"] });
    }
  }
  if (value.target.kind === "cloud") {
    for (const loss of ["model_source_changes_to_atum", "local_tools_unavailable", "local_files_unavailable", "local_browser_sessions_unavailable"] as const) {
      if (!lossSet.has(loss)) context.addIssue({ code: "custom", message: "mac_to_cloud_disclosure", path: ["featureLosses"] });
    }
  }
  if ((value.conversationOverrideCount > 0) !== lossSet.has("conversation_overrides_cleared")) {
    context.addIssue({ code: "custom", message: "conversation_override_disclosure", path: ["featureLosses"] });
  }
});
export const AgentHomeOwnerMovePreflightSchema = sanitizedMessage(z.discriminatedUnion("outcome", [
  z.object({ common: PreflightCommonSchema, outcome: z.literal("ready"), reason: z.null() }).strict(),
  z.object({
    common: PreflightCommonSchema,
    outcome: z.literal("blocked"),
    reason: z.enum(AGENT_HOME_PREFLIGHT_BLOCK_REASONS),
  }).strict(),
]));
export type AgentHomeOwnerMovePreflight = z.infer<typeof AgentHomeOwnerMovePreflightSchema>;

const AcceptedPreflightSchema = z.object({
  preflightId: uuid,
  preflightRevision: positiveInteger,
  expiresAtPlatform: nonnegativeInteger,
  featureInventoryRevision: positiveInteger,
  catalogRevision: nonnegativeInteger,
  chosenModel: PlacementModelChoiceSchema,
  featureLosses: FeatureLossSetSchema,
  lastCheckpointAtPlatform: nonnegativeInteger.nullable(),
  conversationOverrideCount: nonnegativeInteger,
  checkpointLoss: CheckpointLossDisclosureSchema,
}).strict();
export const AgentHomeOwnerMoveRequestSchema = sanitizedMessage(z.object({
  meta: AgentHomeOwnerWriteMetaSchema,
  moveId: uuid,
  idempotencyKey: uuid,
  agentPrincipal: uuid,
  target: AgentHomeLocationSchema,
  expectedHomeEpoch: positiveInteger,
  expectedActiveMoveId: uuid.nullable(),
  acceptedPreflight: AcceptedPreflightSchema,
  acceptCheckpointLoss: z.boolean(),
}).strict().superRefine((value, context) => {
  if (isOwnerClientSignedMeta(value.meta)) checkSignedLifetime(value.meta, context);
  if (value.acceptedPreflight.chosenModel.destination !== destinationFor(value.target)) {
    context.addIssue({ code: "custom", message: "model_target_mismatch", path: ["acceptedPreflight", "chosenModel"] });
  }
  if (value.target.kind === "cloud" && value.acceptedPreflight.catalogRevision !== 0) {
    context.addIssue({ code: "custom", message: "cloud_catalog_revision_zero", path: ["acceptedPreflight", "catalogRevision"] });
  }
  const hasLoss = value.acceptedPreflight.featureLosses.includes("changes_since_last_checkpoint_lost");
  if (value.acceptCheckpointLoss && (!hasLoss || value.acceptedPreflight.lastCheckpointAtPlatform === null
    || value.acceptedPreflight.checkpointLoss.state !== "disclosed"
    || value.acceptedPreflight.checkpointLoss.lastCheckpointAtPlatform
      !== value.acceptedPreflight.lastCheckpointAtPlatform)) {
    context.addIssue({ code: "custom", message: "checkpoint_loss_acceptance_unbound", path: ["acceptCheckpointLoss"] });
  }
}));
export type AgentHomeOwnerMoveRequest = z.infer<typeof AgentHomeOwnerMoveRequestSchema>;

export const AgentHomeOwnerMoveCancelSchema = sanitizedMessage(z.object({
  meta: AgentHomeOwnerWriteMetaSchema,
  cancelId: uuid,
  idempotencyKey: uuid,
  agentPrincipal: uuid,
  moveId: uuid,
  expectedHomeEpoch: positiveInteger,
  expectedActiveMoveId: uuid,
}).strict().superRefine((value, context) => {
  if (isOwnerClientSignedMeta(value.meta)) checkSignedLifetime(value.meta, context);
  if (value.expectedActiveMoveId !== value.moveId) {
    context.addIssue({ code: "custom", message: "cancel_active_move_mismatch", path: ["expectedActiveMoveId"] });
  }
}));

export const AgentHomeOwnerMoveRefusalSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  operation: z.enum(["request", "cancel"]),
  requestId: uuid,
  moveId: uuid.nullable(),
  outcome: z.literal("refused"),
  reason: z.enum(AGENT_HOME_OWNER_REFUSAL_REASONS),
  currentHomeEpoch: positiveInteger,
  currentActiveMoveId: uuid.nullable(),
}).strict());

export const AgentHomeOwnerModelChoiceWriteSchema = sanitizedMessage(z.object({
  meta: AgentHomeOwnerWriteMetaSchema,
  idempotencyKey: uuid,
  agentPrincipal: uuid,
  currentHome: AgentHomeLocationSchema,
  expectedHomeId: uuid,
  expectedHomeEpoch: positiveInteger,
  expectedActiveMoveId: uuid.nullable(),
  expectedChoiceRevision: nonnegativeInteger,
  choice: PlacementModelChoiceSchema,
}).strict().superRefine((value, context) => {
  if (isOwnerClientSignedMeta(value.meta)) checkSignedLifetime(value.meta, context);
  if (value.choice.destination !== destinationFor(value.currentHome)) {
    context.addIssue({ code: "custom", message: "model_choice_not_current_home", path: ["choice", "destination"] });
  }
}));
export const AgentHomeOwnerModelChoiceReceiptSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  requestId: uuid,
  idempotencyKey: uuid,
  choiceRevision: positiveInteger,
  choice: PlacementModelChoiceSchema,
  outcome: z.enum(["applied", "replay"]),
  applicationBoundary: z.literal("next_turn_boundary"),
}).strict());
export const AgentHomeOwnerModelChoiceRefusalSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  requestId: uuid,
  idempotencyKey: uuid,
  outcome: z.literal("refused"),
  reason: z.enum(["stale_home", "active_move_changed", "stale_choice_revision", "catalog_stale",
    "connection_unavailable", "model_unavailable", "idempotency_conflict", "destination_not_current",
    "surface_mismatch"]),
  currentHome: AgentHomeLocationSchema,
  currentHomeEpoch: positiveInteger,
  currentActiveMoveId: uuid.nullable(),
  currentChoiceRevision: nonnegativeInteger,
}).strict());

const OwnerDeviceIdentityKeyFactSchema = z.discriminatedUnion("state", [
  z.object({
    state: z.literal("active"),
    ownerUserId: userId,
    signerKeyId: b64uSha256,
    signatureValid: z.boolean(),
  }).strict(),
  z.object({
    state: z.literal("revoked"),
    ownerUserId: userId,
    signerKeyId: b64uSha256,
    signatureValid: z.literal(false),
  }).strict(),
]);
export const AgentHomeOwnerWriteAuthorizationFactsSchema = z.object({
  message: z.enum(AGENT_HOME_OWNER_WRITE_MESSAGES),
  meta: AgentHomeOwnerWriteMetaSchema,
  authenticated: z.object({
    ownerUserId: userId,
    surface: ownerSurface,
    nowPlatform: nonnegativeInteger,
  }).strict(),
  resolvedKey: OwnerDeviceIdentityKeyFactSchema.nullable(),
}).strict();
export type AgentHomeOwnerWriteAuthorizationFacts = z.infer<typeof AgentHomeOwnerWriteAuthorizationFactsSchema>;
export type AgentHomeOwnerWriteAuthorizationDecision =
  | { outcome: "accepted"; reason: "bearer_authority" | "active_same_owner_device_key" }
  | { outcome: "refused"; reason: "surface_mismatch" | "signature_expired" | "bad_signature" };

export function decideAgentHomeOwnerWriteAuthorization(
  input: AgentHomeOwnerWriteAuthorizationFacts,
): AgentHomeOwnerWriteAuthorizationDecision {
  if (input.meta.surface !== input.authenticated.surface
    || input.meta.authenticatedChannel !== input.authenticated.surface) {
    return { outcome: "refused", reason: "surface_mismatch" };
  }
  if (!isOwnerClientSignedMeta(input.meta)) {
    return input.resolvedKey === null
      ? { outcome: "accepted", reason: "bearer_authority" }
      : { outcome: "refused", reason: "bad_signature" };
  }
  if (input.meta.issuedAt > input.authenticated.nowPlatform
    || input.meta.expiresAt <= input.authenticated.nowPlatform
    || input.meta.expiresAt > input.meta.issuedAt + 7_200_000) {
    return { outcome: "refused", reason: "signature_expired" };
  }
  const key = input.resolvedKey;
  if (key === null || key.state !== "active"
    || key.ownerUserId !== input.authenticated.ownerUserId
    || key.signerKeyId !== input.meta.signerKeyId
    || !key.signatureValid) {
    return { outcome: "refused", reason: "bad_signature" };
  }
  return { outcome: "accepted", reason: "active_same_owner_device_key" };
}

export const AgentHomeOwnerWriteAuthorizationCaseSchema = sanitizedMessage(
  AgentHomeOwnerWriteAuthorizationFactsSchema.superRefine((value, context) => {
    const decision = decideAgentHomeOwnerWriteAuthorization(value);
    if (decision.outcome === "refused") {
      context.addIssue({ code: "custom", message: decision.reason, path: [] });
    }
  }),
);

const progressBase = {
  profile: AgentHomePlacementConnectionProfileSchema,
  ownerUserId: userId,
  agentPrincipal: uuid,
  moveId: uuid,
  sequence: positiveInteger,
  source: AgentHomeLocationSchema,
  target: AgentHomeLocationSchema,
  updatedAtPlatform: nonnegativeInteger,
};
export const AgentHomeOwnerMoveProgressSchema = sanitizedMessage(z.discriminatedUnion("state", [
  z.object({
    ...progressBase,
    state: z.literal("finishing_current_work"),
    baseMoveStatus: z.enum(["requested", "draining"]),
    reason: z.null(),
    authoritativeHome: AgentHomeLocationSchema,
  }).strict(),
  z.object({
    ...progressBase,
    state: z.literal("moving"),
    baseMoveStatus: z.literal("ready_to_commit"),
    reason: z.null(),
    authoritativeHome: AgentHomeLocationSchema,
  }).strict(),
  z.object({
    ...progressBase,
    state: z.literal("waiting_for_destination"),
    baseMoveStatus: z.literal("committed"),
    reason: z.literal("destination_not_serving"),
    authoritativeHome: AgentHomeLocationSchema,
  }).strict(),
  z.object({
    ...progressBase,
    state: z.literal("reconciling"),
    baseMoveStatus: z.enum(["requested", "draining", "ready_to_commit", "committed"]),
    reason: z.literal("effect_unknown"),
    authoritativeHome: AgentHomeLocationSchema,
  }).strict(),
  z.object({
    ...progressBase,
    state: z.literal("ready"),
    baseMoveStatus: z.literal("committed"),
    reason: z.null(),
    authoritativeHome: AgentHomeLocationSchema,
    servingSigner: z.enum(["cloud_workload", "mac_executor"]),
    modelApplication: z.enum(["not_selected", "pending_next_turn", "applied", "unavailable"]),
    conversationOverridesCleared: z.boolean(),
  }).strict(),
  z.object({
    ...progressBase,
    state: z.literal("failed"),
    baseMoveStatus: z.enum(["aborted", "superseded", "committed"]),
    reason: AgentHomeMoveFailureReasonSchema,
    currentAuthoritativeHome: AgentHomeLocationSchema,
    oldHomeResumed: z.boolean(),
  }).strict(),
]).superRefine((value, context) => {
  if (locationEqual(value.source, value.target)) {
    context.addIssue({ code: "custom", message: "progress_source_matches_target", path: ["target"] });
  }
  if ((value.state === "finishing_current_work" || value.state === "moving")
    && !locationEqual(value.authoritativeHome, value.source)) {
    context.addIssue({ code: "custom", message: "precommit_authority_must_be_source", path: ["authoritativeHome"] });
  }
  if (value.state === "waiting_for_destination" && !locationEqual(value.authoritativeHome, value.target)) {
    context.addIssue({ code: "custom", message: "postcommit_authority_must_be_target", path: ["authoritativeHome"] });
  }
  if (value.state === "reconciling") {
    const expected = value.baseMoveStatus === "committed" ? value.target : value.source;
    if (!locationEqual(value.authoritativeHome, expected)) {
      context.addIssue({ code: "custom", message: "reconciling_authority_mismatch", path: ["authoritativeHome"] });
    }
  }
  if (value.state === "ready") {
    if (!locationEqual(value.authoritativeHome, value.target)) {
      context.addIssue({ code: "custom", message: "ready_target_not_authoritative", path: ["authoritativeHome"] });
    }
    if (value.target.kind === "cloud" && value.servingSigner !== "cloud_workload") {
      context.addIssue({ code: "custom", message: "cloud_ready_requires_cloud_signer", path: ["servingSigner"] });
    }
    if (value.target.kind === "mac" && value.servingSigner !== "mac_executor") {
      context.addIssue({ code: "custom", message: "mac_ready_requires_mac_signer", path: ["servingSigner"] });
    }
  }
  if (value.state === "failed") {
    const precommitReasons = new Set([
      "preflight_stale", "target_unavailable", "source_unreachable", "drain_failed",
      "archive_export_failed", "archive_conversion_failed", "archive_import_failed",
      "integrity_check_failed", "placement_conflict", "model_unavailable",
      "owner_cancelled", "sleep_budget_elapsed",
    ]);
    const coherent = value.reason === "superseded"
      ? value.baseMoveStatus === "superseded"
      : value.reason === "destination_unreachable"
        ? value.baseMoveStatus === "committed"
        : precommitReasons.has(value.reason) && value.baseMoveStatus === "aborted";
    if (!coherent) context.addIssue({ code: "custom", message: "failed_reason_base_status_mismatch", path: ["baseMoveStatus"] });
    const authorityMatchesSource = locationEqual(value.currentAuthoritativeHome, value.source);
    const authorityMatchesTarget = locationEqual(value.currentAuthoritativeHome, value.target);
    if (value.oldHomeResumed !== authorityMatchesSource || (!value.oldHomeResumed && !authorityMatchesTarget)) {
      context.addIssue({ code: "custom", message: "failed_authority_resume_mismatch", path: ["currentAuthoritativeHome"] });
    }
  }
}));

export const AgentHomePortablePlacementLineageSchema = z.object({
  ownerUserId: userId,
  agentPrincipal: uuid,
  homeId: uuid,
  source: AgentHomeLocationSchema,
  homeEpoch: positiveInteger,
  placementRevision: positiveInteger,
  generation: positiveInteger,
  parentGeneration: positiveInteger,
  manifestSha256: sha256,
}).strict().superRefine((value, context) => {
  if (value.parentGeneration >= value.generation) {
    context.addIssue({ code: "custom", message: "generation_parent_must_precede", path: ["parentGeneration"] });
  }
});

export const AgentHomeCloudArchiveExportSchema = sanitizedMessage(z.object({
  meta: CloudWorkloadSignedMetaSchema,
  fence: AgentHomeExecutorLeaseFenceSchema,
  moveId: uuid,
  expectedActiveMoveId: uuid,
  lineage: AgentHomePortablePlacementLineageSchema,
  exportAdapter: z.literal("cloud_home_store_v1"),
  sourceArchiveSha256: sha256,
  sourceSealing: z.literal("controller_workload_key_custody"),
  workloadKeysExposed: z.literal(false),
}).strict().superRefine((value, context) => {
  checkSignedLifetime(value.meta, context);
  if (value.lineage.source.kind !== "cloud") {
    context.addIssue({ code: "custom", message: "cloud_export_requires_cloud_lineage", path: ["lineage", "source"] });
  }
  if (value.expectedActiveMoveId !== value.moveId) {
    context.addIssue({ code: "custom", message: "active_move_mismatch", path: ["expectedActiveMoveId"] });
  }
  if (value.fence.ownerUserId !== value.lineage.ownerUserId
    || value.fence.agentPrincipal !== value.lineage.agentPrincipal
    || value.fence.homeId !== value.lineage.homeId
    || value.fence.homeEpoch !== value.lineage.homeEpoch) {
    context.addIssue({ code: "custom", message: "lineage_fence_mismatch", path: ["lineage"] });
  }
}));
export const AgentHomeArchiveExportReceiptSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  moveId: uuid,
  sourceArchiveSha256: sha256,
  lineage: AgentHomePortablePlacementLineageSchema,
  outcome: z.enum(["exported", "replay", "refused"]),
  reason: z.enum(["stale_home", "active_move_changed", "source_archive_unavailable", "idempotency_conflict"]).nullable(),
}).strict());
export const AgentHomeControllerArchiveConversionSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  moveId: uuid,
  lineage: AgentHomePortablePlacementLineageSchema,
  conversionAdapter: z.literal("trusted_controller_portable_archive_v1"),
  sourceArchiveSha256: sha256,
  portableArchiveSha256: sha256,
  portableManifestSha256: sha256,
  outputSealing: z.literal("owner_agent_home"),
  workloadKeysExposed: z.literal(false),
  verified: z.literal(true),
}).strict().superRefine((value, context) => {
  checkSignedLifetime(value.meta, context);
  if (value.lineage.source.kind !== "cloud") {
    context.addIssue({ code: "custom", message: "conversion_requires_cloud_lineage", path: ["lineage", "source"] });
  }
  if (value.lineage.manifestSha256 !== value.portableManifestSha256) {
    context.addIssue({ code: "custom", message: "portable_manifest_lineage_mismatch", path: ["portableManifestSha256"] });
  }
}));
export const AgentHomeArchiveConversionReceiptSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  moveId: uuid,
  sourceArchiveSha256: sha256,
  portableArchiveSha256: sha256.nullable(),
  lineage: AgentHomePortablePlacementLineageSchema,
  outcome: z.enum(["converted", "replay", "refused"]),
  reason: z.enum(["lineage_mismatch", "integrity_check_failed", "idempotency_conflict"]).nullable(),
}).strict());
export const AgentHomePortableArchiveImportSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  moveId: uuid,
  lineage: AgentHomePortablePlacementLineageSchema,
  target: AgentHomeLocationSchema,
  importAdapter: z.literal("portable_home_import_v1"),
  portableArchiveSha256: sha256,
  portableManifestSha256: sha256,
  outputSealing: z.enum(["owner_agent_home", "cloud_home_store_controller_workload"]),
  credentialMaterialIncluded: z.literal(false),
}).strict().superRefine((value, context) => {
  checkSignedLifetime(value.meta, context);
  if (value.lineage.manifestSha256 !== value.portableManifestSha256) {
    context.addIssue({ code: "custom", message: "portable_manifest_lineage_mismatch", path: ["portableManifestSha256"] });
  }
  if (locationEqual(value.lineage.source, value.target)) {
    context.addIssue({ code: "custom", message: "archive_import_target_matches_source", path: ["target"] });
  }
  const expected = value.target.kind === "cloud" ? "cloud_home_store_controller_workload" : "owner_agent_home";
  if (value.outputSealing !== expected) {
    context.addIssue({ code: "custom", message: "import_output_sealing", path: ["outputSealing"] });
  }
}));
export const AgentHomeArchiveImportReceiptSchema = sanitizedMessage(z.object({
  meta: AgentHomeExecutorSignedMetaSchema,
  moveId: uuid,
  target: AgentHomeLocationSchema,
  lineage: AgentHomePortablePlacementLineageSchema,
  portableArchiveSha256: sha256,
  portableManifestSha256: sha256,
  outcome: z.enum(["imported", "replay", "refused"]),
  reason: z.enum(["stale_home", "active_move_changed", "integrity_check_failed", "idempotency_conflict"]).nullable(),
}).strict().superRefine((value, context) => {
  if (value.target.kind === "cloud" && value.meta.signer !== "cloud_workload") {
    context.addIssue({ code: "custom", message: "cloud_import_receipt_signer", path: ["meta", "signer"] });
  }
  if (value.target.kind === "mac"
    && (value.meta.signer !== "mac_executor" || value.meta.deviceServiceId !== value.target.deviceServiceId)) {
    context.addIssue({ code: "custom", message: "mac_import_receipt_signer", path: ["meta"] });
  }
}));

export const SanitizedMacModelSchema = z.object({
  model: modelRef,
  modelLabel: z.string().min(1).check(utf16Max(120)).regex(/^[A-Za-z0-9][A-Za-z0-9 ._+/-]{0,119}$/u),
  efforts: z.array(effort).min(1).max(4),
  defaultEffort: effort,
}).strict().superRefine((value, context) => {
  if (new Set(value.efforts).size !== value.efforts.length) {
    context.addIssue({ code: "custom", message: "duplicate_effort", path: ["efforts"] });
  }
  if (!value.efforts.includes(value.defaultEffort)) {
    context.addIssue({ code: "custom", message: "default_effort_not_offered", path: ["defaultEffort"] });
  }
});
export const SanitizedMacConnectionSchema = z.object({
  connectionRef,
  source: modelSource,
  providerLabel: z.enum(MAC_CONNECTION_PROVIDER_LABELS),
  state: z.enum(["available", "needs_attention"]),
  models: z.array(SanitizedMacModelSchema).min(1).max(256),
}).strict().superRefine((value, context) => {
  const models = value.models.map(model => model.model);
  if (new Set(models).size !== models.length) {
    context.addIssue({ code: "custom", message: "duplicate_model", path: ["models"] });
  }
});
const connections = z.array(SanitizedMacConnectionSchema).max(64).superRefine((value, context) => {
  const refs = value.map(connection => connection.connectionRef);
  if (new Set(refs).size !== refs.length) {
    context.addIssue({ code: "custom", message: "duplicate_connection", path: [] });
  }
});
export const MacConnectionCatalogIngestSchema = sanitizedMessage(z.object({
  meta: MacExecutorSignedMetaSchema,
  publishId: uuid,
  idempotencyKey: uuid,
  deviceServiceId: uuid,
  ownerUserId: userId,
  agentPrincipal: uuid,
  homeId: uuid,
  homeEpoch: positiveInteger,
  activeMoveId: uuid.nullable(),
  clientCatalogRevision: positiveInteger,
  contentSha256: sha256,
  generatedAtPlatformEstimate: nonnegativeInteger,
  freshUntilPlatform: nonnegativeInteger,
  connections,
}).strict().superRefine((value, context) => {
  checkSignedLifetime(value.meta, context);
  if (value.meta.deviceServiceId !== value.deviceServiceId) {
    context.addIssue({ code: "custom", message: "catalog_device_mismatch", path: ["deviceServiceId"] });
  }
  if (value.freshUntilPlatform <= value.generatedAtPlatformEstimate) {
    context.addIssue({ code: "custom", message: "catalog_freshness_window", path: ["freshUntilPlatform"] });
  }
}));
export const MacConnectionCatalogReceiptSchema = sanitizedMessage(z.object({
  meta: PlatformSignedMetaSchema,
  publishId: uuid,
  deviceServiceId: uuid,
  previousCatalogRevision: positiveInteger,
  catalogRevision: positiveInteger,
  contentSha256: sha256,
  contentChanged: z.boolean(),
  receivedAtPlatform: nonnegativeInteger,
  effectiveGeneratedAtPlatform: nonnegativeInteger,
  effectiveFreshUntilPlatform: nonnegativeInteger,
  outcome: z.enum(["accepted", "replay", "refused"]),
  reason: z.enum(["stale_home", "active_move_changed", "stale_catalog_revision", "idempotency_conflict"]).nullable(),
}).strict().superRefine((value, context) => {
  const expectedRevision = value.previousCatalogRevision + (value.contentChanged ? 1 : 0);
  if (value.catalogRevision !== expectedRevision) {
    context.addIssue({ code: "custom", message: "catalog_content_revision_mismatch", path: ["catalogRevision"] });
  }
  if (Math.abs(value.effectiveGeneratedAtPlatform - value.receivedAtPlatform) > MAC_CATALOG_CLOCK_SKEW_MS) {
    context.addIssue({ code: "custom", message: "catalog_generated_time_not_clamped", path: ["effectiveGeneratedAtPlatform"] });
  }
  if (value.effectiveFreshUntilPlatform > value.receivedAtPlatform + MAC_CATALOG_FRESHNESS_MAX_MS) {
    context.addIssue({ code: "custom", message: "catalog_freshness_not_clamped", path: ["effectiveFreshUntilPlatform"] });
  }
}));
export const MacCatalogMoveRepublishCaseSchema = z.object({
  ingest: MacConnectionCatalogIngestSchema,
  receipt: MacConnectionCatalogReceiptSchema,
  chosenConnectionRef: connectionRef,
  chosenModel: modelRef,
  expect: z.object({
    outcome: z.literal("commit_allowed"),
    reason: z.literal("catalog_content_unchanged"),
  }).strict(),
}).strict().superRefine((value, context) => {
  if (value.ingest.activeMoveId === null
    || value.ingest.contentSha256 !== value.receipt.contentSha256
    || value.receipt.contentChanged
    || value.receipt.catalogRevision !== value.receipt.previousCatalogRevision) {
    context.addIssue({ code: "custom", message: "move_republish_changed_catalog_content", path: ["receipt"] });
  }
});
const catalogBase = {
  profile: AgentHomePlacementConnectionProfileSchema,
  ownerUserId: userId,
  agentPrincipal: uuid,
  deviceServiceId: uuid,
  homeId: uuid,
  homeEpoch: positiveInteger,
  catalogRevision: positiveInteger,
  receivedAtPlatform: nonnegativeInteger,
  freshUntilPlatform: nonnegativeInteger,
};
export const MacConnectionCatalogSchema = sanitizedMessage(z.discriminatedUnion("freshness", [
  z.object({ ...catalogBase, freshness: z.literal("fresh"), connections: connections.min(1) }).strict(),
  z.object({ ...catalogBase, freshness: z.literal("stale"), connections }).strict(),
  z.object({
    ...catalogBase,
    freshness: z.literal("unavailable"),
    connections: z.tuple([]),
    reason: z.enum(["home_offline", "catalog_unreachable", "catalog_not_published"]),
  }).strict(),
]).superRefine((value, context) => {
  if (value.freshness === "fresh" && value.freshUntilPlatform <= value.receivedAtPlatform) {
    context.addIssue({ code: "custom", message: "fresh_catalog_expired", path: ["freshUntilPlatform"] });
  }
}));
export type MacConnectionCatalog = z.infer<typeof MacConnectionCatalogSchema>;

const projectionBase = {
  profile: AgentHomePlacementConnectionProfileSchema,
  ownerUserId: userId,
  agentPrincipal: uuid,
  deviceServiceId: uuid,
  homeId: uuid,
  homeEpoch: positiveInteger,
  activeMoveId: uuid.nullable(),
  placementRevision: positiveInteger,
  choiceRevision: nonnegativeInteger,
  catalogRevision: positiveInteger,
  choice: PlacementModelChoiceSchema,
  applicationBoundary: z.literal("next_turn_boundary"),
  preferencePersistence: z.literal("persisted"),
};
export const ModelApplicationProjectionSchema = sanitizedMessage(z.discriminatedUnion("status", [
  z.object({
    ...projectionBase,
    status: z.literal("pending"),
    reason: z.enum(["waiting_for_home", "turn_in_progress", "catalog_refresh_required"]),
    turnDisposition: z.literal("held"),
    billingSourceChange: z.literal("forbidden"),
    appliedAtPlatform: z.null(),
    appliedTurnSequence: z.null(),
  }).strict(),
  z.object({
    ...projectionBase,
    activeMoveId: z.null(),
    status: z.literal("applied"),
    reason: z.null(),
    turnDisposition: z.literal("ready"),
    billingSourceChange: z.literal("none"),
    appliedAtPlatform: nonnegativeInteger,
    appliedTurnSequence: positiveInteger,
  }).strict(),
  z.object({
    ...projectionBase,
    status: z.literal("unavailable"),
    reason: z.enum(["sign_in_expired", "connection_unavailable", "connection_needs_attention",
      "model_unavailable", "effort_unavailable", "catalog_stale"]),
    turnDisposition: z.literal("held"),
    billingSourceChange: z.literal("forbidden"),
    appliedAtPlatform: z.null(),
    appliedTurnSequence: z.null(),
  }).strict(),
]).superRefine((value, context) => {
  if (value.choice.destination !== `mac:${value.deviceServiceId}`) {
    context.addIssue({ code: "custom", message: "choice_destination_device_mismatch", path: ["choice", "destination"] });
  }
}));
export type ModelApplicationProjection = z.infer<typeof ModelApplicationProjectionSchema>;

const MacReportedApplicationStatusSchema = z.union([
  z.object({ status: z.literal("applied"), appliedAtPlatform: nonnegativeInteger, appliedTurnSequence: positiveInteger }).strict(),
  z.object({
    status: z.literal("unavailable"),
    reason: z.enum(["sign_in_expired", "connection_unavailable", "connection_needs_attention",
      "model_unavailable", "effort_unavailable", "catalog_stale"]),
  }).strict(),
]);
export const HomeModelApplicationReportSchema = sanitizedMessage(z.object({
  meta: MacExecutorSignedMetaSchema,
  applicationId: uuid,
  idempotencyKey: uuid,
  fence: AgentHomeExecutorLeaseFenceSchema,
  expectedHomeId: uuid,
  expectedHomeEpoch: positiveInteger,
  expectedActiveMoveId: uuid.nullable(),
  choiceRevision: nonnegativeInteger,
  catalogRevision: positiveInteger,
  storedChoice: PlacementModelChoiceSchema,
  reportedStatus: MacReportedApplicationStatusSchema,
}).strict().superRefine((value, context) => {
  checkSignedLifetime(value.meta, context);
  if (value.fence.homeId !== value.expectedHomeId) {
    context.addIssue({ code: "custom", message: "application_home_mismatch", path: ["expectedHomeId"] });
  }
  if (value.fence.homeEpoch !== value.expectedHomeEpoch) {
    context.addIssue({ code: "custom", message: "application_epoch_mismatch", path: ["expectedHomeEpoch"] });
  }
  if (value.storedChoice.destination !== `mac:${value.meta.deviceServiceId}`) {
    context.addIssue({ code: "custom", message: "application_device_mismatch", path: ["storedChoice", "destination"] });
  }
}));
export type HomeModelApplicationReport = z.infer<typeof HomeModelApplicationReportSchema>;

export const ModelApplicationAdmissionCaseSchema = z.object({
  report: HomeModelApplicationReportSchema,
  current: z.object({
    ownerUserId: userId,
    agentPrincipal: uuid,
    deviceServiceId: uuid,
    homeId: uuid,
    homeEpoch: positiveInteger,
    activeMoveId: uuid.nullable(),
    choiceRevision: nonnegativeInteger,
    catalogRevision: positiveInteger,
    storedChoice: PlacementModelChoiceSchema,
  }).strict(),
  expect: z.union([
    z.object({ outcome: z.literal("accepted"), reason: z.literal("current_choice_and_home") }).strict(),
    z.object({ outcome: z.literal("refused"), reason: z.enum([
      "wrong_device",
      "stale_home",
      "active_move_changed",
      "stale_choice_revision",
      "stale_catalog_revision",
      "choice_mismatch",
    ]) }).strict(),
  ]),
}).strict();
export type ModelApplicationAdmissionCase = z.infer<typeof ModelApplicationAdmissionCaseSchema>;

export const PreflightAcceptanceCaseSchema = z.object({
  phase: z.enum(["request", "commit"]),
  nowPlatform: nonnegativeInteger,
  preflight: AgentHomeOwnerMovePreflightSchema,
  request: AgentHomeOwnerMoveRequestSchema,
  currentFeatureInventoryRevision: positiveInteger,
  currentCatalogRevision: nonnegativeInteger,
  recomputedFeatureLosses: FeatureLossSetSchema,
  expect: z.union([
    z.object({ outcome: z.literal("accepted"), reason: z.literal("preflight_current") }).strict(),
    z.object({ outcome: z.literal("refused"), reason: z.enum([
      "preflight_not_ready",
      "preflight_expired",
      "preflight_stale",
      "catalog_stale",
      "feature_losses_changed",
      "binding_mismatch",
    ]) }).strict(),
  ]),
}).strict();
export type PreflightAcceptanceCase = z.infer<typeof PreflightAcceptanceCaseSchema>;

export const AgentHomePreflightRuleCaseSchema = z.union([
  z.object({
    rule: z.literal("unreachable_checkpoint_loss"),
    sourceState: z.enum(["asleep", "offline"]),
    lossCode: z.literal("changes_since_last_checkpoint_lost"),
    lastCheckpointAtPlatform: nonnegativeInteger,
  }).strict(),
  z.object({
    rule: z.literal("mac_to_cloud_disclosures"),
    target: z.object({ kind: z.literal("cloud") }).strict(),
    codes: z.tuple([
      z.literal("local_browser_sessions_unavailable"),
      z.literal("local_files_unavailable"),
      z.literal("local_tools_unavailable"),
      z.literal("model_source_changes_to_atum"),
    ]),
  }).strict(),
  z.object({
    rule: z.literal("conversation_override_disclosure"),
    count: positiveInteger,
    lossCode: z.literal("conversation_overrides_cleared"),
  }).strict(),
  z.object({
    rule: z.literal("checkpoint_loss_acceptance"),
    acceptCheckpointLoss: z.literal(true),
    lossCode: z.literal("changes_since_last_checkpoint_lost"),
    lastCheckpointAtPlatform: nonnegativeInteger,
  }).strict(),
  z.object({
    rule: z.literal("cloud_catalog_revision"),
    target: z.object({ kind: z.literal("cloud") }).strict(),
    catalogRevision: z.literal(0),
  }).strict(),
]);

export const AgentHomeMoveRecoveryCaseSchema = z.object({
  currentPlacement: AgentHomePlacementRecordSchema,
  source: AgentHomeLocationSchema,
  sourceHomeEpoch: positiveInteger,
  moveStatus: z.enum(["aborted", "committed"]),
  expect: z.union([
    z.object({ outcome: z.literal("resumable"), reason: z.literal("old_home_still_authoritative") }).strict(),
    z.object({ outcome: z.literal("quarantine"), reason: z.literal("committed_epoch_fences_source") }).strict(),
  ]),
}).strict();
export type AgentHomeMoveRecoveryCase = z.infer<typeof AgentHomeMoveRecoveryCaseSchema>;

export const AgentHomeOfflineExecutionCaseSchema = z.object({
  home: z.object({ kind: z.literal("mac"), deviceServiceId: uuid }).strict(),
  reachable: z.literal(false),
  pendingWork: z.literal(true),
  policy: z.literal(AGENT_HOME_OFFLINE_POLICY),
  paidCloudFallback: z.literal(false),
  expect: z.object({ outcome: z.literal("held"), reason: z.literal("waiting_for_home") }).strict(),
}).strict();

const ArchiveCommitSchema = z.object({
  moveId: uuid,
  source: AgentHomeLocationSchema,
  target: AgentHomeLocationSchema,
  selectedGeneration: positiveInteger,
  expectedPlacementRevision: positiveInteger,
  nextPlacementRevision: positiveInteger,
}).strict();
const ArchivePipelineExpectationSchema = z.union([
  z.object({ outcome: z.literal("accepted"), reason: z.literal("lineage_equalities_hold") }).strict(),
  z.object({ outcome: z.literal("refused"), reason: z.enum([
    "move_mismatch",
    "archive_mismatch",
    "lineage_mismatch",
    "generation_mismatch",
    "revision_mismatch",
    "target_mismatch",
    "receipt_mismatch",
  ]) }).strict(),
]);
export const AgentHomeArchivePipelineCaseSchema = z.discriminatedUnion("direction", [
  z.object({
    direction: z.literal("cloud_to_mac"),
    export: AgentHomeCloudArchiveExportSchema,
    exportReceipt: AgentHomeArchiveExportReceiptSchema,
    conversion: AgentHomeControllerArchiveConversionSchema,
    conversionReceipt: AgentHomeArchiveConversionReceiptSchema,
    import: AgentHomePortableArchiveImportSchema,
    importReceipt: AgentHomeArchiveImportReceiptSchema,
    commit: ArchiveCommitSchema,
    ordering: z.tuple([
      z.literal("source_checkpoint"),
      z.literal("cloud_export"),
      z.literal("controller_conversion"),
      z.literal("target_import"),
      z.literal("target_receipt"),
      z.literal("move_commit"),
    ]),
    expect: ArchivePipelineExpectationSchema,
  }).strict(),
  z.object({
    direction: z.literal("mac_to_cloud"),
    import: AgentHomePortableArchiveImportSchema,
    importReceipt: AgentHomeArchiveImportReceiptSchema,
    commit: ArchiveCommitSchema,
    ordering: z.tuple([
      z.literal("source_checkpoint"),
      z.literal("platform_import"),
      z.literal("cloud_receipt"),
      z.literal("move_commit"),
    ]),
    expect: ArchivePipelineExpectationSchema,
  }).strict(),
]).superRefine((value, context) => {
  const { expect: _expect, ...input } = value;
  const outcome = decideAgentHomeArchivePipeline(input);
  if (outcome.outcome === "refused") {
    context.addIssue({ code: "custom", message: outcome.reason, path: [] });
  }
});
export type AgentHomeArchivePipelineCase = z.infer<typeof AgentHomeArchivePipelineCaseSchema>;
type AgentHomeArchivePipelineInput = AgentHomeArchivePipelineCase extends infer Case
  ? Case extends unknown ? Omit<Case, "expect"> : never
  : never;

export function decideAgentHomePreflightAcceptance(
  input: Omit<PreflightAcceptanceCase, "expect">,
): PreflightAcceptanceCase["expect"] {
  if (input.preflight.outcome !== "ready") return { outcome: "refused", reason: "preflight_not_ready" };
  const common = input.preflight.common;
  const accepted = input.request.acceptedPreflight;
  if (input.nowPlatform >= common.expiresAtPlatform || input.nowPlatform >= accepted.expiresAtPlatform) {
    return { outcome: "refused", reason: "preflight_expired" };
  }
  if (common.preflightId !== accepted.preflightId
    || common.preflightRevision !== accepted.preflightRevision
    || common.featureInventoryRevision !== accepted.featureInventoryRevision) {
    return { outcome: "refused", reason: "preflight_stale" };
  }
  if (common.catalogRevision !== accepted.catalogRevision
    || input.currentCatalogRevision !== common.catalogRevision) {
    return { outcome: "refused", reason: "catalog_stale" };
  }
  if (common.agentPrincipal !== input.request.agentPrincipal
    || !locationEqual(common.target, input.request.target)
    || common.expectedHomeEpoch !== input.request.expectedHomeEpoch
    || common.expectedActiveMoveId !== input.request.expectedActiveMoveId
    || !sameJson(common.chosenModel, accepted.chosenModel)) {
    return { outcome: "refused", reason: "binding_mismatch" };
  }
  if (!sameJson(common.featureLosses, accepted.featureLosses)
    || !sameJson(common.featureLosses, input.recomputedFeatureLosses)
    || common.conversationOverrideCount !== accepted.conversationOverrideCount
    || common.lastCheckpointAtPlatform !== accepted.lastCheckpointAtPlatform
    || !sameJson(common.checkpointLoss, accepted.checkpointLoss)) {
    return { outcome: "refused", reason: "feature_losses_changed" };
  }
  if (input.currentFeatureInventoryRevision !== common.featureInventoryRevision) {
    return { outcome: "refused", reason: "preflight_stale" };
  }
  return { outcome: "accepted", reason: "preflight_current" };
}

export function decideModelApplicationAdmission(
  report: HomeModelApplicationReport,
  current: ModelApplicationAdmissionCase["current"],
): ModelApplicationAdmissionCase["expect"] {
  if (report.meta.deviceServiceId !== current.deviceServiceId) return { outcome: "refused", reason: "wrong_device" };
  if (report.fence.ownerUserId !== current.ownerUserId
    || report.fence.agentPrincipal !== current.agentPrincipal
    || report.fence.homeId !== current.homeId
    || report.expectedHomeEpoch !== current.homeEpoch) {
    return { outcome: "refused", reason: "stale_home" };
  }
  if (report.expectedActiveMoveId !== current.activeMoveId) return { outcome: "refused", reason: "active_move_changed" };
  if (report.choiceRevision < current.choiceRevision) return { outcome: "refused", reason: "stale_choice_revision" };
  if (report.catalogRevision < current.catalogRevision) return { outcome: "refused", reason: "stale_catalog_revision" };
  if (report.choiceRevision !== current.choiceRevision || !sameJson(report.storedChoice, current.storedChoice)) {
    return { outcome: "refused", reason: "choice_mismatch" };
  }
  if (report.catalogRevision !== current.catalogRevision) return { outcome: "refused", reason: "stale_catalog_revision" };
  return { outcome: "accepted", reason: "current_choice_and_home" };
}

export function decideAgentHomeMoveRecovery(
  input: Omit<AgentHomeMoveRecoveryCase, "expect">,
): AgentHomeMoveRecoveryCase["expect"] {
  if (input.moveStatus === "aborted"
    && input.currentPlacement.homeEpoch === input.sourceHomeEpoch
    && locationEqual(input.currentPlacement.location, input.source)) {
    return { outcome: "resumable", reason: "old_home_still_authoritative" };
  }
  return { outcome: "quarantine", reason: "committed_epoch_fences_source" };
}

export function decideAgentHomeArchivePipeline(
  input: AgentHomeArchivePipelineInput,
): AgentHomeArchivePipelineCase["expect"] {
  const moveIds = input.direction === "cloud_to_mac"
    ? [input.export.moveId, input.exportReceipt.moveId, input.conversion.moveId,
      input.conversionReceipt.moveId, input.import.moveId, input.importReceipt.moveId, input.commit.moveId]
    : [input.import.moveId, input.importReceipt.moveId, input.commit.moveId];
  if (new Set(moveIds).size !== 1) return { outcome: "refused", reason: "move_mismatch" };
  const lineages = input.direction === "cloud_to_mac"
    ? [input.export.lineage, input.exportReceipt.lineage, input.conversion.lineage,
      input.conversionReceipt.lineage, input.import.lineage, input.importReceipt.lineage]
    : [input.import.lineage, input.importReceipt.lineage];
  if (lineages.some(lineage => !sameJson(lineage, lineages[0]))) {
    return { outcome: "refused", reason: "lineage_mismatch" };
  }
  const lineage = lineages[0]!;
  if (!locationEqual(input.import.target, input.commit.target)
    || !locationEqual(input.importReceipt.target, input.commit.target)
    || !locationEqual(lineage.source, input.commit.source)) {
    return { outcome: "refused", reason: "target_mismatch" };
  }
  if (input.importReceipt.portableArchiveSha256 !== input.import.portableArchiveSha256
    || input.importReceipt.portableManifestSha256 !== input.import.portableManifestSha256) {
    return { outcome: "refused", reason: "receipt_mismatch" };
  }
  if (input.direction === "cloud_to_mac"
    && (input.export.sourceArchiveSha256 !== input.exportReceipt.sourceArchiveSha256
      || input.export.sourceArchiveSha256 !== input.conversion.sourceArchiveSha256
      || input.conversion.sourceArchiveSha256 !== input.conversionReceipt.sourceArchiveSha256
      || input.conversion.portableArchiveSha256 !== input.conversionReceipt.portableArchiveSha256
      || input.conversion.portableArchiveSha256 !== input.import.portableArchiveSha256
      || input.conversion.portableManifestSha256 !== input.import.portableManifestSha256)) {
    return { outcome: "refused", reason: "archive_mismatch" };
  }
  if (lineage.manifestSha256 !== input.import.portableManifestSha256) {
    return { outcome: "refused", reason: "archive_mismatch" };
  }
  if (lineage.generation !== input.commit.selectedGeneration) {
    return { outcome: "refused", reason: "generation_mismatch" };
  }
  if (lineage.placementRevision !== input.commit.expectedPlacementRevision
    || input.commit.nextPlacementRevision !== input.commit.expectedPlacementRevision + 1) {
    return { outcome: "refused", reason: "revision_mismatch" };
  }
  return { outcome: "accepted", reason: "lineage_equalities_hold" };
}

export function isMacCatalogFreshAt(catalog: MacConnectionCatalog, nowPlatform: number): boolean {
  return catalog.freshness === "fresh" && nowPlatform < catalog.freshUntilPlatform;
}

export function nextMacCatalogRevision(previousRevision: number, contentChanged: boolean): number {
  return previousRevision + (contentChanged ? 1 : 0);
}

export function clampMacCatalogTimes(
  generatedAtPlatformEstimate: number,
  freshUntilPlatform: number,
  nowPlatform: number,
): { effectiveGeneratedAtPlatform: number; effectiveFreshUntilPlatform: number } {
  const effectiveGeneratedAtPlatform = Math.min(
    nowPlatform + MAC_CATALOG_CLOCK_SKEW_MS,
    Math.max(nowPlatform - MAC_CATALOG_CLOCK_SKEW_MS, generatedAtPlatformEstimate),
  );
  const effectiveFreshUntilPlatform = Math.min(
    nowPlatform + MAC_CATALOG_FRESHNESS_MAX_MS,
    Math.max(nowPlatform, freshUntilPlatform),
  );
  return { effectiveGeneratedAtPlatform, effectiveFreshUntilPlatform };
}

export function isLowerMoveProgressSequence(previous: number, incoming: number): boolean {
  return incoming < previous;
}

export function ownerMoveReplayIdentity(
  ownerRequest: AgentHomeOwnerMoveRequest,
): { moveId: string; idempotencyKey: string } {
  return { moveId: ownerRequest.moveId, idempotencyKey: ownerRequest.idempotencyKey };
}

export function isMoveCommitRevisionConsistent(
  commit: z.infer<typeof AgentHomeMoveCommitSchema>,
  lineage: z.infer<typeof AgentHomePortablePlacementLineageSchema>,
): boolean {
  return commit.expectedPlacementRevision === lineage.placementRevision
    && commit.nextPlacementRevision === commit.expectedPlacementRevision + 1
    && commit.selectedGeneration === lineage.generation;
}
