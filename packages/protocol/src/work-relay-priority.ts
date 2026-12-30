import { z } from "zod";

/**
 * `atum.work-route/1.9`: the owner's saved Mac order for the subscription relay. A preference, never a grant:
 * it only orders Macs that are already eligible. The owner, revision writes and timestamps belong to the platform,
 * so no request field can name them.
 */
export const WORK_RELAY_PRIORITY_MAX = 16;

const uuid = z.string().regex(/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/u);
const revision = z.int().nonnegative();
const deviceOrder = z.array(uuid).max(WORK_RELAY_PRIORITY_MAX).refine(ids => new Set(ids).size === ids.length);

export const WorkRelayPriorityReadRequestSchema = z.strictObject({
  operation: z.literal("work_relay_priority_read"),
});
export const WorkRelayPrioritySetRequestSchema = z.strictObject({
  operation: z.literal("work_relay_priority_set"), expectedRevision: revision, deviceOrder,
});
/** Revision 0 means the owner never saved an order. A cleared order keeps its positive revision. */
export const WorkRelayPrioritySchema = z.strictObject({ revision, deviceOrder })
  .refine(value => value.revision > 0 || value.deviceOrder.length === 0);

export type WorkRelayPriorityReadRequest = z.infer<typeof WorkRelayPriorityReadRequestSchema>;
export type WorkRelayPrioritySetRequest = z.infer<typeof WorkRelayPrioritySetRequestSchema>;
export type WorkRelayPriority = z.infer<typeof WorkRelayPrioritySchema>;
