import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORKSPACE_18_SCHEMA_VERSION,
  COMPANY_WORKSPACE_18_WIRE_VALUE,
  CompanyAdmittedChannelPage18ResponseSchema,
  CompanyChannelCreateRecovery18RequestSchema,
  CompanyChannelCreateRecovery18ResponseSchema,
  CompanyChannelMemberPage18ResponseSchema,
  CompanyConversationPage18ResponseSchema,
  CompanyInvitationPage18ResponseSchema,
  CompanyInviteLinkPage18ResponseSchema,
  CompanyMemberPage18ResponseSchema,
  CompanyPublicChannelPage18ResponseSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.8/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "members-page.response": CompanyMemberPage18ResponseSchema,
  "invitations-page.response": CompanyInvitationPage18ResponseSchema,
  "invite-links-page.response": CompanyInviteLinkPage18ResponseSchema,
  "public-channels-page.response": CompanyPublicChannelPage18ResponseSchema,
  "admitted-channels-page.response": CompanyAdmittedChannelPage18ResponseSchema,
  "channel-members-page.response": CompanyChannelMemberPage18ResponseSchema,
  "conversations-page.response": CompanyConversationPage18ResponseSchema,
  "channel-create-recovery.request": CompanyChannelCreateRecovery18RequestSchema,
  "channel-create-recovery.response": CompanyChannelCreateRecovery18ResponseSchema,
};

describe("company-workspace/1.8 collections and recovery", () => {
  it("exports explicit 1.8/schema 9 constants", () => {
    expect(COMPANY_WORKSPACE_18_WIRE_VALUE).toBe("1.8");
    expect(COMPANY_WORKSPACE_18_SCHEMA_VERSION).toBe(9);
  });

  it("parses accepted fixtures and refuses every reject fixture", () => {
    for (const [message, schema] of Object.entries(schemas)) {
      const fixtures = contract.fixtures.filter(item => item.message === message);
      expect(fixtures.length, message).toBeGreaterThan(0);
      for (const fixture of fixtures)
        expect(schema.safeParse(read(fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("requires a fresh attempt and a positive provider-absence statement", () => {
    const request = CompanyChannelCreateRecovery18RequestSchema.parse(
      read("fixtures/channel-create-recovery.request.json"),
    );
    const response = CompanyChannelCreateRecovery18ResponseSchema.parse(
      read("fixtures/channel-create-recovery.response.json"),
    );
    expect(request.providerAbsent).toBe(true);
    expect(response.attemptId).not.toBe(response.abandonedAttemptId);
    expect(CompanyChannelCreateRecovery18ResponseSchema.safeParse({
      ...response, attemptId: response.abandonedAttemptId,
    }).success).toBe(false);
  });
});
