import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";
import { WORK_RELAY_PLANS_16, WorkRelayPlan16Schema } from "./work-relay-1.6.js";

/**
 * REQ-WORK-CONSENT-UX-01: Account-level Work subscription consent operations and
 * structured Matrix `io.atum.presentation` (`work_consent_required`) contract.
 * Composes additively beside the frozen Work relay and agent-turns schemas.
 */
const counter = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const eventIdSchema = z.string().check(utf16Min(2)).check(utf16Max(1_024)).regex(/^[$][!-~]+$/u);

export const WORK_ACCOUNT_CONSENT_ALREADY_CONFIGURED = "work_account_consent_already_configured" as const;

export const WorkAccountConsentReadSchema = z.object({
  includeHistory: z.boolean().optional(),
}).strict();
export type WorkAccountConsentRead = z.infer<typeof WorkAccountConsentReadSchema>;

export const WorkAccountConsentSetSchema = z.object({
  alsoWhenScheduled: z.boolean(),
  resumePlan: WorkRelayPlan16Schema.optional(),
  onlyIfUntouched: z.boolean().optional(),
}).strict().superRefine((value, ctx) => {
  if (value.onlyIfUntouched === true && value.resumePlan !== undefined) {
    ctx.addIssue({
      code: "custom",
      path: ["resumePlan"],
      message: "onlyIfUntouched cannot be combined with resumePlan",
    });
  }
});
export type WorkAccountConsentSet = z.infer<typeof WorkAccountConsentSetSchema>;

export const WorkAccountConsentRevokeSchema = z.object({}).strict();
export type WorkAccountConsentRevoke = z.infer<typeof WorkAccountConsentRevokeSchema>;

const workAccountConsentRecordShape = {
  state: z.enum(["on", "off"]),
  alsoWhenScheduled: z.boolean(),
  revision: counter,
  grantedAt: counter.optional(),
  revokedAt: counter.optional(),
  pausedPlans: z.array(WorkRelayPlan16Schema).max(WORK_RELAY_PLANS_16.length)
    .refine(plans => new Set(plans).size === plans.length, "unique paused plans"),
};

function refineWorkAccountConsentRecord(
  value: {
    state: "on" | "off";
    alsoWhenScheduled: boolean;
    revision: number;
    grantedAt?: number | undefined;
    revokedAt?: number | undefined;
    pausedPlans: readonly string[];
  },
  ctx: z.RefinementCtx,
) {
  if (value.state === "off") {
    if (value.alsoWhenScheduled) {
      ctx.addIssue({ code: "custom", path: ["alsoWhenScheduled"], message: "off account consent cannot allow scheduled runs" });
    }
    if (value.pausedPlans.length > 0) {
      ctx.addIssue({ code: "custom", path: ["pausedPlans"], message: "off account consent has no pausedPlans" });
    }
  } else {
    if (value.grantedAt === undefined || value.revision < 1 || value.revokedAt !== undefined) {
      ctx.addIssue({ code: "custom", message: "on account consent requires grantedAt, positive revision, and no revokedAt" });
    }
  }
}

export const WorkAccountConsentRecordSchema = z.object(workAccountConsentRecordShape)
  .strict()
  .superRefine(refineWorkAccountConsentRecord);
export type WorkAccountConsentRecord = z.infer<typeof WorkAccountConsentRecordSchema>;

export const WorkAccountConsentRecordWithHistorySchema = z.object({
  ...workAccountConsentRecordShape,
  hasHistory: z.boolean(),
}).strict().superRefine((value, ctx) => {
  refineWorkAccountConsentRecord(value, ctx);
  if (!value.hasHistory && (value.state !== "off" || value.revision !== 0 || value.grantedAt !== undefined || value.revokedAt !== undefined)) {
    ctx.addIssue({
      code: "custom",
      path: ["hasHistory"],
      message: "untouched account consent cannot carry state, revision, or timestamps",
    });
  }
});
export type WorkAccountConsentRecordWithHistory = z.infer<typeof WorkAccountConsentRecordWithHistorySchema>;

export const WORK_CONSENT_PRESENTATION_PLANS = ["chatgpt", "claude", "antigravity", "opencode_go"] as const;
export type WorkConsentPresentationPlan = (typeof WORK_CONSENT_PRESENTATION_PLANS)[number];
export const WORK_CONSENT_PRESENTATION_SCOPES = ["all", "scheduled", "plan_paused"] as const;
export type WorkConsentPresentationScope = (typeof WORK_CONSENT_PRESENTATION_SCOPES)[number];
export const WORK_CONSENT_PRESENTATION_TRIGGERS = ["chat", "routine"] as const;
export type WorkConsentPresentationTrigger = (typeof WORK_CONSENT_PRESENTATION_TRIGGERS)[number];

export const WorkConsentRequiredPresentationSchema = z.object({
  version: z.literal(1),
  code: z.literal("work_consent_required"),
  args: z.object({
    plan: z.enum(WORK_CONSENT_PRESENTATION_PLANS),
    scope: z.enum(WORK_CONSENT_PRESENTATION_SCOPES),
    trigger: z.enum(WORK_CONSENT_PRESENTATION_TRIGGERS),
  }).strict(),
}).strict();
export type WorkConsentRequiredPresentation = z.infer<typeof WorkConsentRequiredPresentationSchema>;

export const WorkConsentRequiredNoticeSchema = z.object({
  msgtype: z.literal("m.notice"),
  body: z.literal(""),
  "m.relates_to": z.object({
    "m.in_reply_to": z.object({ event_id: eventIdSchema }).strict(),
  }).strict().optional(),
  "io.atum.presentation": WorkConsentRequiredPresentationSchema,
}).strict();
export type WorkConsentRequiredNotice = z.infer<typeof WorkConsentRequiredNoticeSchema>;
