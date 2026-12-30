import { describe, expect, it } from "vitest";
import {
  WORK_ACCOUNT_CONSENT_ALREADY_CONFIGURED,
  WorkAccountConsentReadSchema,
  WorkAccountConsentRecordSchema,
  WorkAccountConsentRecordWithHistorySchema,
  WorkAccountConsentRevokeSchema,
  WorkAccountConsentSetSchema,
  WorkConsentRequiredNoticeSchema,
  WorkConsentRequiredPresentationSchema,
} from "../src/index.js";

describe("work account consent schemas", () => {
  it("validates account consent read, set, and revoke requests strictly", () => {
    expect(WorkAccountConsentReadSchema.safeParse({}).success).toBe(true);
    expect(WorkAccountConsentReadSchema.safeParse({ includeHistory: true }).success).toBe(true);
    expect(WorkAccountConsentReadSchema.safeParse({ includeHistory: false }).success).toBe(true);
    expect(WorkAccountConsentReadSchema.safeParse({ includeHistory: "true" }).success).toBe(false);
    expect(WorkAccountConsentReadSchema.safeParse({ owner: "x" }).success).toBe(false);

    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: true }).success).toBe(true);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: true, onlyIfUntouched: true }).success).toBe(true);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: false, onlyIfUntouched: false }).success).toBe(true);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: true, resumePlan: "claude" }).success).toBe(true);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: true, resumePlan: "claude", onlyIfUntouched: false }).success).toBe(true);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: false, resumePlan: "opencode-go" }).success).toBe(true);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: true, resumePlan: "claude", onlyIfUntouched: true }).success).toBe(false);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: true, onlyIfUntouched: "yes" }).success).toBe(false);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: true, resumePlan: "unknown" }).success).toBe(false);
    expect(WorkAccountConsentSetSchema.safeParse({ alsoWhenScheduled: true, revision: 1 }).success).toBe(false);
    expect(WORK_ACCOUNT_CONSENT_ALREADY_CONFIGURED).toBe("work_account_consent_already_configured");

    expect(WorkAccountConsentRevokeSchema.safeParse({}).success).toBe(true);
    expect(WorkAccountConsentRevokeSchema.safeParse({ provider: "codex" }).success).toBe(false);
  });

  it("enforces record invariants for on and off account consent states", () => {
    expect(WorkAccountConsentRecordSchema.safeParse({
      state: "off", alsoWhenScheduled: false, revision: 0, pausedPlans: [],
    }).success).toBe(true);
    expect(WorkAccountConsentRecordSchema.safeParse({
      state: "on", alsoWhenScheduled: true, revision: 3, grantedAt: 1790000000000, pausedPlans: ["claude"],
    }).success).toBe(true);
    expect(WorkAccountConsentRecordSchema.safeParse({
      state: "off", alsoWhenScheduled: true, revision: 1, revokedAt: 1790000000000, pausedPlans: [],
    }).success).toBe(false);
    expect(WorkAccountConsentRecordSchema.safeParse({
      state: "off", alsoWhenScheduled: false, revision: 1, revokedAt: 1790000000000, pausedPlans: ["claude"],
    }).success).toBe(false);
    expect(WorkAccountConsentRecordSchema.safeParse({
      state: "on", alsoWhenScheduled: true, revision: 0, grantedAt: 1790000000000, pausedPlans: [],
    }).success).toBe(false);
    expect(WorkAccountConsentRecordSchema.safeParse({
      state: "on", alsoWhenScheduled: true, revision: 2, grantedAt: 1790000000000, revokedAt: 1790000000001, pausedPlans: [],
    }).success).toBe(false);
    expect(WorkAccountConsentRecordSchema.safeParse({
      state: "on", alsoWhenScheduled: true, revision: 2, grantedAt: 1790000000000, pausedPlans: ["claude", "claude"],
    }).success).toBe(false);
    // Strict base schema rejects hasHistory so older clients never see leaked keys.
    expect(WorkAccountConsentRecordSchema.safeParse({
      state: "off", alsoWhenScheduled: false, revision: 0, pausedPlans: [], hasHistory: false,
    }).success).toBe(false);

    // Opt-in history record schema validates hasHistory and its invariants strictly.
    expect(WorkAccountConsentRecordWithHistorySchema.safeParse({
      state: "off", alsoWhenScheduled: false, revision: 0, pausedPlans: [], hasHistory: false,
    }).success).toBe(true);
    expect(WorkAccountConsentRecordWithHistorySchema.safeParse({
      state: "off", alsoWhenScheduled: false, revision: 0, pausedPlans: [], hasHistory: true,
    }).success).toBe(true);
    expect(WorkAccountConsentRecordWithHistorySchema.safeParse({
      state: "on", alsoWhenScheduled: true, revision: 1, grantedAt: 1790000000000, pausedPlans: [], hasHistory: true,
    }).success).toBe(true);
    expect(WorkAccountConsentRecordWithHistorySchema.safeParse({
      state: "off", alsoWhenScheduled: false, revision: 0, pausedPlans: [],
    }).success).toBe(false);
    expect(WorkAccountConsentRecordWithHistorySchema.safeParse({
      state: "on", alsoWhenScheduled: true, revision: 1, grantedAt: 1790000000000, pausedPlans: [], hasHistory: false,
    }).success).toBe(false);
    expect(WorkAccountConsentRecordWithHistorySchema.safeParse({
      state: "off", alsoWhenScheduled: false, revision: 1, revokedAt: 1790000000000, pausedPlans: [], hasHistory: false,
    }).success).toBe(false);
  });

  it("validates work_consent_required presentation descriptors and Matrix notices", () => {
    const routineNotice = {
      msgtype: "m.notice",
      body: "",
      "io.atum.presentation": {
        version: 1,
        code: "work_consent_required",
        args: { plan: "chatgpt", scope: "all", trigger: "routine" },
      },
    };
    expect(WorkConsentRequiredNoticeSchema.safeParse(routineNotice).success).toBe(true);

    const chatNotice = {
      msgtype: "m.notice",
      body: "",
      "m.relates_to": { "m.in_reply_to": { event_id: "$answer123" } },
      "io.atum.presentation": {
        version: 1,
        code: "work_consent_required",
        args: { plan: "opencode_go", scope: "plan_paused", trigger: "chat" },
      },
    };
    expect(WorkConsentRequiredNoticeSchema.safeParse(chatNotice).success).toBe(true);

    expect(WorkConsentRequiredPresentationSchema.safeParse({
      version: 1, code: "work_consent_required",
      args: { plan: "codex", scope: "all", trigger: "routine" },
    }).success).toBe(false);
    expect(WorkConsentRequiredNoticeSchema.safeParse({
      ...routineNotice, body: "prose not allowed",
    }).success).toBe(false);
  });
});
