import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

export const EXECUTION_POLICY_PROFILE = "atum.execution-policy/1" as const;
export const EXECUTION_STATUS_PROFILE = "atum.execution-status/1" as const;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
const DESTINATION = /^(?:cloud|mac:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/u;

export const ExecutionDestinationIdSchema = z.string().regex(DESTINATION);
const principal = z.string().regex(UUID);
const revision = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const timestamp = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);

const destinationOrder = z.array(ExecutionDestinationIdSchema).min(1).max(65).superRefine((ids, context) => {
  if (new Set(ids).size !== ids.length) {
    context.addIssue({ code: "custom", message: "destination IDs must be unique" });
  }
  if (ids.filter((id) => id === "cloud").length !== 1) {
    context.addIssue({ code: "custom", message: "policy must contain exactly one cloud destination" });
  }
});
const disabledDestinations = z.array(ExecutionDestinationIdSchema).max(65).superRefine((ids, context) => {
  if (new Set(ids).size !== ids.length) {
    context.addIssue({ code: "custom", message: "disabled destination IDs must be unique" });
  }
});

function policyFields<T extends { order: string[]; disabled: string[] }>(value: T, context: z.RefinementCtx): void {
  for (const id of value.disabled) {
    if (!value.order.includes(id)) {
      context.addIssue({ code: "custom", path: ["disabled"], message: "disabled destinations must be in policy order" });
    }
  }
}

export const ExecutionPolicyUpdateSchema = z.object({
  requestId: principal,
  expectedRevision: revision,
  order: destinationOrder,
  disabled: disabledDestinations,
}).strict().superRefine(policyFields);

export const ExecutionPolicyOffSchema = z.object({
  requestId: principal,
  expectedRevision: revision,
}).strict();

export const ExecutionPolicySnapshotSchema = z.object({
  profile: z.literal(EXECUTION_POLICY_PROFILE),
  agentPrincipal: principal,
  revision,
  source: z.enum(["default", "saved"]),
  order: destinationOrder,
  disabled: disabledDestinations,
}).strict().superRefine((snapshot, context) => {
  policyFields(snapshot, context);
  if (snapshot.source === "default" && snapshot.revision !== 0) {
    context.addIssue({ code: "custom", path: ["revision"], message: "default policy revision must be zero" });
  }
  if (snapshot.source === "saved" && snapshot.revision === 0) {
    context.addIssue({ code: "custom", path: ["revision"], message: "saved policy revision must be positive" });
  }
});

const statusBase = {
  observedAt: timestamp,
};

export const ExecutionDestinationStatusSchema = z.discriminatedUnion("state", [
  z.object({ ...statusBase, state: z.literal("ready") }).strict(),
  z.object({ ...statusBase, state: z.literal("working") }).strict(),
  z.object({ ...statusBase, state: z.literal("busy"), reason: z.literal("busy") }).strict(),
  z.object({ ...statusBase, state: z.literal("yielding"), reason: z.literal("higher_priority") }).strict(),
  z.object({ ...statusBase, state: z.literal("offline"), reason: z.enum(["not_present", "locked", "stale"]) }).strict(),
  z.object({ ...statusBase, state: z.literal("disabled"), reason: z.literal("owner_disabled") }).strict(),
  z.object({
    ...statusBase,
    state: z.literal("degraded"),
    reason: z.enum([
      "server_down", "upgrade_required", "model_incompatible", "data_incompatible",
      "entitlement_required", "consent_required", "execution_failed",
    ]),
  }).strict(),
]);

export const ExecutionStatusSnapshotSchema = z.object({
  profile: z.literal(EXECUTION_STATUS_PROFILE),
  agentPrincipal: principal,
  policyRevision: revision,
  asOf: timestamp,
  state: z.enum(["idle", "working", "yielding", "paused", "unavailable"]),
  current: ExecutionDestinationIdSchema.nullable(),
  desired: ExecutionDestinationIdSchema.nullable(),
  order: destinationOrder,
  disabled: disabledDestinations,
  destinations: z.record(ExecutionDestinationIdSchema, ExecutionDestinationStatusSchema),
}).strict().superRefine((snapshot, context) => {
  policyFields(snapshot, context);
  const ids = Object.keys(snapshot.destinations);
  if (ids.length !== snapshot.order.length || snapshot.order.some((id) => !ids.includes(id))) {
    context.addIssue({ code: "custom", path: ["destinations"], message: "status and policy order must name the same destinations" });
  }
  for (const [id, entry] of Object.entries(snapshot.destinations)) {
    if (entry.observedAt > snapshot.asOf) {
      context.addIssue({ code: "custom", path: ["destinations", id, "observedAt"], message: "observation cannot be in the future" });
    }
    const disabled = snapshot.disabled.includes(id);
    const drainingDisabledHolder = disabled && id === snapshot.current && (
      snapshot.state === "working" && snapshot.current === snapshot.desired && entry.state === "working" ||
      snapshot.state === "yielding" && entry.state === "yielding"
    );
    if (!drainingDisabledHolder && disabled !== (entry.state === "disabled")) {
      context.addIssue({ code: "custom", path: ["destinations", id], message: "disabled policy and status must agree" });
    }
  }
  for (const key of ["current", "desired"] as const) {
    const value = snapshot[key];
    if (value !== null && !ids.includes(value)) {
      context.addIssue({ code: "custom", path: [key], message: `${key} must name a listed destination` });
    }
  }

  const current = snapshot.current === null ? undefined : snapshot.destinations[snapshot.current];
  const desired = snapshot.desired === null ? undefined : snapshot.destinations[snapshot.desired];
  const holderStates = Object.entries(snapshot.destinations).filter(([, entry]) => ["working", "yielding"].includes(entry.state));
  if (holderStates.length > 1 || holderStates.some(([id]) => id !== snapshot.current)) {
    context.addIssue({ code: "custom", path: ["destinations"], message: "only the current holder may be working or yielding" });
  }
  if (snapshot.state === "paused" && (
    snapshot.current !== null || snapshot.desired !== null ||
    Object.values(snapshot.destinations).some((entry) => entry.state !== "disabled")
  )) {
    context.addIssue({ code: "custom", message: "paused status requires every destination disabled" });
  }
  if (snapshot.state === "unavailable" && (
    snapshot.current !== null || snapshot.desired !== null ||
    Object.values(snapshot.destinations).some((entry) => ["ready", "working", "yielding"].includes(entry.state))
  )) {
    context.addIssue({ code: "custom", message: "unavailable status has no current or desired destination" });
  }
  if (snapshot.state === "idle" && (snapshot.current !== null || !desired || desired.state !== "ready")) {
    context.addIssue({ code: "custom", message: "idle status requires one ready desired destination and no holder" });
  }
  if (snapshot.state === "working" && (
    snapshot.current === null || snapshot.current !== snapshot.desired || current?.state !== "working"
  )) {
    context.addIssue({ code: "custom", message: "working status requires the current desired destination to be working" });
  }
  if (snapshot.state === "yielding" && (
    snapshot.current === null || snapshot.desired === null || snapshot.current === snapshot.desired ||
    current?.state !== "yielding" || current.reason !== "higher_priority" || desired?.state !== "ready"
  )) {
    context.addIssue({ code: "custom", message: "yielding status requires a draining holder and a distinct ready destination" });
  }
});

export const ExecutionPolicyErrorSchema = z.union([
  z.object({ error: z.literal("matrix_400"), details: z.object({ reason: z.literal("invalid") }).strict() }).strict(),
  z.object({ error: z.literal("matrix_409"), details: z.object({ reason: z.literal("request_conflict") }).strict() }).strict(),
  z.object({ error: z.literal("matrix_409"), details: z.object({ reason: z.literal("revision_conflict") }).strict(), revision }).strict(),
  z.object({ error: z.literal("matrix_409"), details: z.object({ reason: z.literal("inventory_changed") }).strict(), revision }).strict(),
  z.object({ error: z.literal("matrix_409"), details: z.object({ reason: z.literal("queue_busy") }).strict() }).strict(),
  z.object({ error: z.literal("matrix_503"), details: z.object({ reason: z.literal("unavailable") }).strict() }).strict(),
]);

const offExpected = z.object({
  outcome: z.enum(["reset", "queue_busy"]),
  policyPresent: z.boolean(),
  answeringMode: z.enum(["cloud", "local"]),
  cloudAuthority: z.enum(["preserved", "removed", "absent"]),
  macAuthority: z.enum(["preserved", "absent"]),
  source: z.enum(["saved", "default"]),
  revision,
  defaultCloudFirstIsRoutingAuthority: z.boolean(),
}).strict();

export const ExecutionPolicyOffCaseSchema = z.object({
  caseId: z.string().min(1).check(utf16Max(80)).regex(/^[a-z][a-z0-9_-]*$/u),
  savedPolicy: z.boolean(),
  cloudEnabled: z.boolean(),
  liveCloudTerm: z.boolean(),
  cloudBusy: z.boolean(),
  takenUnderLiveTerm: z.boolean(),
  staleTaken: z.boolean(),
  macTerm: z.boolean(),
  currentAnsweringMode: z.enum(["cloud", "local"]),
  expected: offExpected,
}).strict().superRefine((value, context) => {
  if ((value.cloudBusy || value.takenUnderLiveTerm) && !value.liveCloudTerm) {
    context.addIssue({ code: "custom", message: "busy or taken-under-term requires a live cloud term" });
  }
  if (!value.savedPolicy && (value.cloudEnabled || value.liveCloudTerm)) {
    context.addIssue({ code: "custom", message: "the off-case cloud policy facts require a saved policy" });
  }
  const blocked = value.savedPolicy && value.liveCloudTerm && (value.cloudBusy || value.takenUnderLiveTerm);
  if (value.expected.outcome !== (blocked ? "queue_busy" : "reset")) {
    context.addIssue({ code: "custom", path: ["expected", "outcome"], message: "only live cloud work blocks reset" });
  }
  if (blocked) {
    if (!value.expected.policyPresent || value.expected.source !== "saved" || value.expected.revision < 1
      || value.expected.answeringMode !== value.currentAnsweringMode
      || value.expected.cloudAuthority !== "preserved") {
      context.addIssue({ code: "custom", path: ["expected"], message: "queue_busy preserves the saved policy and cloud authority" });
    }
  } else if (value.expected.policyPresent || value.expected.source !== "default" || value.expected.revision !== 0
    || value.expected.answeringMode !== "local" || value.expected.defaultCloudFirstIsRoutingAuthority
    || value.expected.cloudAuthority !== (value.savedPolicy ? "removed" : "absent")) {
    context.addIssue({ code: "custom", path: ["expected"], message: "reset returns metadata-only default local state" });
  }
  if (value.expected.macAuthority !== (value.macTerm ? "preserved" : "absent")) {
    context.addIssue({ code: "custom", path: ["expected", "macAuthority"], message: "off preserves Mac authority" });
  }
});

export const ExecutionPolicyModeCaseSchema = z.object({
  caseId: z.string().min(1).check(utf16Max(80)).regex(/^[a-z][a-z0-9_-]*$/u),
  cloudEnabled: z.boolean(),
  liveCloudTurn: z.boolean(),
  currentMode: z.enum(["cloud", "local"]),
  expectedMode: z.enum(["cloud", "local"]),
  deferred: z.boolean(),
}).strict().superRefine((value, context) => {
  const deferred = !value.cloudEnabled && value.liveCloudTurn;
  const expectedMode = value.cloudEnabled ? "cloud" : deferred ? value.currentMode : "local";
  if (value.deferred !== deferred || value.expectedMode !== expectedMode) {
    context.addIssue({ code: "custom", message: "answering_mode must follow cloud enablement after live work drains" });
  }
});

export const ExecutionInventoryEntrySchema = z.object({
  authority: z.enum(["valid", "lost"]),
  eligible: z.boolean(),
  stable: z.boolean(),
  activity: z.enum(["idle", "working", "busy"]),
}).strict();

const selectionExpected = z.object({
  action: z.enum(["acquire", "retain", "yield", "pause", "wait", "stop"]),
  desired: ExecutionDestinationIdSchema.nullable(),
  reason: z.enum(["policy_first", "current_preferred", "active_turn", "all_disabled", "no_eligible", "higher_priority", "authority_lost"]),
}).strict();

export const ExecutionSelectionInputSchema = z.object({
  policy: ExecutionPolicySnapshotSchema,
  inventory: z.record(ExecutionDestinationIdSchema, ExecutionInventoryEntrySchema),
  current: ExecutionDestinationIdSchema.nullable(),
  activeTurn: z.boolean(),
}).strict().superRefine((input, context) => {
  const inventoryIds = Object.keys(input.inventory);
  const policyIds = input.policy.order;
  if (policyIds.length !== inventoryIds.length || policyIds.some((id) => !inventoryIds.includes(id))) {
    context.addIssue({ code: "custom", message: "policy and inventory must name the same destinations" });
  }
  if (input.current !== null && !inventoryIds.includes(input.current)) {
    context.addIssue({ code: "custom", path: ["current"], message: "current destination must be in inventory" });
  }
  if (input.activeTurn && input.current === null) {
    context.addIssue({ code: "custom", path: ["activeTurn"], message: "an active turn requires a current holder" });
  }
});

export const ExecutionSelectionCaseSchema = ExecutionSelectionInputSchema.safeExtend({
  caseId: z.string().min(1).check(utf16Max(80)).regex(/^[a-z][a-z0-9_-]*$/u),
  expected: selectionExpected,
}).strict();

export const ExecutionValidationCaseSchema = z.object({
  caseId: z.string().min(1).check(utf16Max(80)).regex(/^[a-z][a-z0-9_-]*$/u),
  subject: z.enum(["policy.snapshot", "status.snapshot", "selection.input"]),
  value: z.unknown(),
  accepted: z.boolean(),
  violation: z.enum([
    "cloud_required", "disabled_subset", "revision_source", "future_observation",
    "status_coherence", "inventory_mismatch",
  ]).optional(),
}).strict().superRefine((value, context) => {
  if (value.accepted === (value.violation !== undefined)) {
    context.addIssue({ code: "custom", path: ["violation"], message: "rejected cases require one violation code" });
  }
});

export type ExecutionDestinationId = z.infer<typeof ExecutionDestinationIdSchema>;
export type ExecutionPolicySnapshot = z.infer<typeof ExecutionPolicySnapshotSchema>;
export type ExecutionPolicyUpdate = z.infer<typeof ExecutionPolicyUpdateSchema>;
export type ExecutionPolicyOff = z.infer<typeof ExecutionPolicyOffSchema>;
export type ExecutionStatusSnapshot = z.infer<typeof ExecutionStatusSnapshotSchema>;
export type ExecutionSelectionInput = z.infer<typeof ExecutionSelectionInputSchema>;
export type ExecutionSelectionResult = z.infer<typeof selectionExpected>;

/**
 * Pure reference for the H-F selection fixtures. Eligibility and stability are
 * authoritative provider facts; this function only applies the saved order and
 * the active-turn boundary.
 */
export function resolveExecutionSelection(input: ExecutionSelectionInput): ExecutionSelectionResult {
  const parsed = ExecutionSelectionInputSchema.parse(input);

  if (parsed.activeTurn && parsed.current !== null) {
    if (parsed.inventory[parsed.current]?.authority === "lost") {
      return { action: "stop", desired: null, reason: "authority_lost" };
    }
    return { action: "retain", desired: parsed.current, reason: "active_turn" };
  }

  const disabled = new Set(parsed.policy.disabled);
  const enabled = parsed.policy.order.filter((id) => !disabled.has(id));
  if (enabled.length === 0) {
    return { action: "pause", desired: null, reason: "all_disabled" };
  }

  const desired = enabled.find((id) => {
    const candidate = parsed.inventory[id];
    return candidate?.authority === "valid" && candidate.eligible === true && candidate.stable === true && candidate.activity === "idle";
  }) ?? null;

  if (desired === null) {
    return { action: "wait", desired: null, reason: "no_eligible" };
  }
  if (parsed.current === null) {
    return { action: "acquire", desired, reason: "policy_first" };
  }
  if (parsed.current === desired) {
    return { action: "retain", desired, reason: "current_preferred" };
  }
  return { action: "yield", desired, reason: "higher_priority" };
}
