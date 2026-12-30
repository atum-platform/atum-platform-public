import { describe, expect, it } from "vitest";

import {
  AppBotConsentRequestSchema,
  AppOnboardingFirstValueEventContentSchema,
  AppOnboardingFirstValueReceiptSchema,
  AppOnboardingFirstValueRequestSchema,
  AppLinkConfirmRequestSchema,
  AppLinkRedirectUriSchema,
  AppLinkReturnUrlSchema,
  AppOnboardingSequenceSchema,
} from "../src/app-onboarding.js";

const OPAQUE = "A".repeat(43);
const INIT_ID = "11111111-1111-4111-8111-111111111111";

describe("app onboarding schemas", () => {
  it("validates redirect and return URLs strictly", () => {
    const httpsRedirect = `https://api.atumplatform.com/atum/app-link/${OPAQUE}`;
    const loopbackRedirect = `http://127.0.0.1:43210/atum/app-link/${OPAQUE}`;
    expect(AppLinkRedirectUriSchema.safeParse(httpsRedirect).success).toBe(true);
    expect(AppLinkRedirectUriSchema.safeParse(loopbackRedirect).success).toBe(true);
    expect(AppLinkRedirectUriSchema.safeParse("https://evil.example/atum/app-link/" + OPAQUE).success).toBe(false);
    expect(AppLinkReturnUrlSchema.safeParse(`${httpsRedirect}?code=${OPAQUE}&initiation_id=${INIT_ID}`).success).toBe(true);
    expect(AppLinkReturnUrlSchema.safeParse("javascript:alert(1)").success).toBe(false);
  });

  it("validates confirm, consent, sequence, and first-value contracts", () => {
    expect(AppBotConsentRequestSchema.safeParse({ disclosure_version: 1, locale: "vi" }).success).toBe(true);
    expect(AppBotConsentRequestSchema.safeParse({ decision: "allow" }).success).toBe(false);
    expect(AppLinkConfirmRequestSchema.safeParse({}).success).toBe(false);
    expect(AppOnboardingSequenceSchema.safeParse({ steps: [] }).success).toBe(false);
    expect(AppOnboardingFirstValueRequestSchema.safeParse({}).success).toBe(false);
    expect(AppOnboardingFirstValueReceiptSchema.safeParse({}).success).toBe(false);
    expect(AppOnboardingFirstValueEventContentSchema.safeParse({}).success).toBe(false);
  });
});
