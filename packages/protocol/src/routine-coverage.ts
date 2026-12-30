import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";

export const RoutineSeedKeySchema = z.enum(["hoi_tham", "weekly_roundup"]);
/** Server-owned occurrence window; never accepted in a claim request. R3 refines sources. */
export const RoutineCoverageSchema = z.object({
  profile: z.literal("atum.routine-coverage/1"),
  sinceMs: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  throughMs: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  firstRoundup: z.boolean(),
  includesMorningBrief: z.boolean(),
  timezone: z.string().min(1).check(utf16Max(128)),
  header: z.string().min(1).check(utf16Max(2048)),
}).strict().superRefine((v, c) => {
  if (v.sinceMs >= v.throughMs || v.throughMs-v.sinceMs > 28*86400000) {
    c.addIssue({code: "custom", message: "coverage must be a positive window of at most 28 days"});
  }
});
export const RoutineSupersededOutcomeSchema = z.object({
  state: z.literal("skipped"), skipReason: z.literal("superseded"),
}).strict();
export type RoutineCoverage = z.infer<typeof RoutineCoverageSchema>;
