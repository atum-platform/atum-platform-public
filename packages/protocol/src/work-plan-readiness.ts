import { z } from "zod";

export const WORK_PLAN_READINESS_PROFILE = "atum.work-plan-readiness/1" as const;

const epochMs = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);

export const WorkPlanReadinessRequestSchema = z.object({
  operation: z.literal("work_plan_readiness_read"),
}).strict();
export type WorkPlanReadinessRequest = z.infer<typeof WorkPlanReadinessRequestSchema>;

export const WorkPlanReadinessEntrySchema = z.union([
  z.object({ state: z.literal("ready"), validUntil: epochMs }).strict(),
  z.object({ state: z.enum(["grant_missing", "grant_expired", "not_connected"]) }).strict(),
]);
export type WorkPlanReadinessEntry = z.infer<typeof WorkPlanReadinessEntrySchema>;

export const WorkPlanReadinessSchema = z.object({
  profile: z.literal(WORK_PLAN_READINESS_PROFILE),
  checkedAt: epochMs,
  plans: z.object({
    codex: WorkPlanReadinessEntrySchema,
    claude: WorkPlanReadinessEntrySchema,
    antigravity: WorkPlanReadinessEntrySchema,
  }).strict(),
}).strict().refine(({ checkedAt, plans }) =>
  Object.values(plans).every(entry => entry.state !== "ready" || entry.validUntil > checkedAt),
  "ready plans must expire after checkedAt");
export type WorkPlanReadiness = z.infer<typeof WorkPlanReadinessSchema>;
