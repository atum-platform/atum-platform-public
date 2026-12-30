import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_AI_PROFILE,
  COMPANY_AI_PROFILE_V11,
  COMPANY_AI_PROACTIVE_LIMITS,
  CompanyAIProactiveClaimRequestSchema,
  CompanyAIProactiveClaimResponseSchema,
  CompanyAIProactiveRequestSchema,
  CompanyAIProactiveSettleResponseSchema,
  CompanyAIProactiveSettingRequestSchema,
  CompanyAIProactiveSettingSchema,
  CompanyAIProactiveVerifiedEventSchema,
} from "../src/company-ai.js";

const root = new URL("../../../spec/company-ai/v1.1/", import.meta.url);
const v1Root = new URL("../../../spec/company-ai/v1/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, root), "utf8"));

const schemas = {
  "proactive-claim.request": CompanyAIProactiveClaimRequestSchema,
  "proactive-claim.response": CompanyAIProactiveClaimResponseSchema,
  "proactive-settle.request": CompanyAIProactiveRequestSchema,
  "proactive-settle.response": CompanyAIProactiveSettleResponseSchema,
  "proactive-setting.request": CompanyAIProactiveSettingRequestSchema,
  "proactive-setting.response": CompanyAIProactiveSettingSchema,
  "proactive-verified-event": CompanyAIProactiveVerifiedEventSchema,
};

describe("atum.company-ai/1.1", () => {
  it("matches every proactive fixture and leaves v1 pinned", () => {
    const contract = read("contract.json") as { fixtures: Array<{ file: string; message: keyof typeof schemas; expect: string }> };
    for (const fixture of contract.fixtures) {
      expect(schemas[fixture.message].safeParse(read(fixture.file)).success, fixture.file)
        .toBe(fixture.expect === "accept");
    }
    expect(COMPANY_AI_PROFILE).toBe("atum.company-ai/1");
    expect(COMPANY_AI_PROFILE_V11).toBe("atum.company-ai/1.1");
    expect(readFileSync(new URL("PINNED-SHA256", v1Root), "utf8").trim())
      .toBe("901b91bc8caafa8bf5187a09ac25d5732ae912621a69e0c098d98f61d5bff480");
  });

  it("pins the small daily/read bounds", () => {
    expect(COMPANY_AI_PROACTIVE_LIMITS).toMatchObject({
      channelEvents: 20, channelCharacters: 8_000, sourceChecksPerLocalDay: 12,
      offersPerLocalDay: 2, quietStartHour: 21, quietEndHour: 8,
    });
  });

  it("requires an offer body exactly for an offer disposition", () => {
    const none = read("fixtures/proactive-settle-none.request.json") as Record<string, unknown>;
    const offer = read("fixtures/proactive-settle-offer.request.json") as Record<string, unknown>;
    expect(CompanyAIProactiveRequestSchema.safeParse(none).success).toBe(true);
    expect(CompanyAIProactiveRequestSchema.safeParse({ ...none, disposition: "offer" }).success).toBe(false);
    expect(CompanyAIProactiveRequestSchema.safeParse({ ...offer, disposition: "none" }).success).toBe(false);
    expect(CompanyAIProactiveRequestSchema.safeParse({ ...offer,
      checkpoint: { eventId: null, atMs: 1 } }).success).toBe(false);
  });
});
