// This capability composes with the frozen Work relay contracts without widening their schemas.
import { z } from "zod";
import { ACCOUNT_PLAN_MODELS_MAX, AccountPlanModelsSchema } from "./account-connections/index.js";
import {
  WorkRelaySelection16Schema, WorkRelaySelectionBody16Schema, WorkRelaySelectionSet16Schema,
  WorkRelaySyncPage16Schema,
} from "./work-relay-1.6.js";
import {
  WorkRelaySelectionSchema, WorkRelaySelectionSetSchema, WorkRelaySubscriptionStateSchema, workRelaySyncPageConsistent,
} from "./work-relay.js";
import { AccountPlanFactReportSchema } from "./work-route.js";

export const WORK_MODEL_EFFORTS = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "ultrathink"] as const;
export const WORK_SELECTION_EFFORT_V2 = "2" as const;

const effort = z.enum(WORK_MODEL_EFFORTS);
const selection = WorkRelaySelectionSchema.extend({ effort: effort.optional() });
const selectionWrite = WorkRelaySelectionSetSchema.shape.selection.extend({ effort: effort.optional() });

export const WorkRelaySelectionSetEffortV2Schema = WorkRelaySelectionSetSchema.extend({ selection: selectionWrite });
export const WorkRelaySelectionSet16EffortV2Schema = WorkRelaySelectionSet16Schema.extend({
  selection: z.union([selectionWrite, WorkRelaySelectionSet16Schema.shape.selection]),
});

// Platform storage may contain an extended effort or a 1.6 Go selection regardless of the reader's headers.
// The transport projects that selection back to the reader's negotiated contract.
export const WorkRelayStoredSelectionSchema = z.union([selection, WorkRelaySelection16Schema]);
export const WorkRelayStoredSelectionBodySchema = z.union([
  selection.omit({ revision: true }),
  WorkRelaySelectionBody16Schema,
]);
export const WorkRelayStoredSyncPage16Schema = z.strictObject({
  ...WorkRelaySyncPage16Schema.shape,
  selections: z.array(WorkRelaySyncPage16Schema.shape.selections.element.extend({
    selection: WorkRelayStoredSelectionSchema,
  })).max(256),
}).refine(workRelaySyncPageConsistent, "sync preserves head and entitlement invariants");

const nativeModel = AccountPlanModelsSchema.element.extend({
  efforts: z.array(effort).min(1).max(WORK_MODEL_EFFORTS.length)
    .refine(levels => new Set(levels).size === levels.length).optional(),
  defaultEffort: effort.optional(),
}).refine(model => model.defaultEffort === undefined || Boolean(model.efforts?.includes(model.defaultEffort)),
  "default is advertised by the model");
const nativeModels = z.array(nativeModel).max(ACCOUNT_PLAN_MODELS_MAX)
  .refine(models => new Set(models.map(model => model.id)).size === models.length, "unique model IDs");

export const WorkRelaySubscriptionReportEffortV2Schema = AccountPlanFactReportSchema.safeExtend({
  models: nativeModels.optional(),
});
export const WorkRelaySubscriptionStateEffortV2Schema = WorkRelaySubscriptionStateSchema.extend({
  facts: z.array(WorkRelaySubscriptionStateSchema.shape.facts.element.extend({
    models: nativeModels.optional(),
  })).max(64),
});
