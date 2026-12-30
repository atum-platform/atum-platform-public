import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORKSPACE_16_SCHEMA_VERSION,
  COMPANY_WORKSPACE_16_WIRE_VALUE,
  CompanyChannelBrowse14ResponseSchema,
  CompanyChannelBrowse16ResponseSchema,
  CompanyInvitationSelfDirectory16ResponseSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.6/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "channel-browse.response": CompanyChannelBrowse16ResponseSchema,
  "invitation-self-directory.response": CompanyInvitationSelfDirectory16ResponseSchema,
};

describe("company-workspace/1.6 closed reads", () => {
  it("exports explicit 1.6/schema 7 constants", () => {
    expect(COMPANY_WORKSPACE_16_WIRE_VALUE).toBe("1.6");
    expect(COMPANY_WORKSPACE_16_SCHEMA_VERSION).toBe(7);
  });

  it("parses every accepted fixture and refuses every reject fixture", () => {
    for (const [message, schema] of Object.entries(schemas)) {
      const fixtures = contract.fixtures.filter(item => item.message === message);
      expect(fixtures.length, message).toBeGreaterThan(0);
      for (const fixture of fixtures)
        expect(schema.safeParse(read(fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("adds the exact join fence without widening the 1.4 browse shape", () => {
    const browse = read("fixtures/channel-browse.response.json");
    const parsed = CompanyChannelBrowse16ResponseSchema.parse(browse);
    expect(parsed.channels[0]?.channelGeneration).toBe(4);
    expect(CompanyChannelBrowse14ResponseSchema.safeParse(browse).success).toBe(false);
    const oldBrowse = JSON.parse(readFileSync(new URL("../../../spec/company-workspace/v1.4/fixtures/channel-browse.response.json", import.meta.url), "utf8"));
    expect(CompanyChannelBrowse16ResponseSchema.safeParse(oldBrowse).success).toBe(false);
  });

  it("accepts an empty public channel without widening frozen predecessors", () => {
    const browse = read("fixtures/channel-browse-empty-channel.response.json");
    expect(CompanyChannelBrowse16ResponseSchema.parse(browse).channels[0]?.memberCount).toBe(0);
    expect(CompanyChannelBrowse14ResponseSchema.safeParse(browse).success).toBe(false);
  });

  it("keeps the invitee response self-only and bounded", () => {
    const response = CompanyInvitationSelfDirectory16ResponseSchema.parse(
      read("fixtures/invitation-self-directory.response.json"));
    expect(Object.keys(response.invitations[0]!).sort()).toEqual(
      ["companyDisplayName", "companyId", "expiresAt", "id", "role"]);
    expect(CompanyInvitationSelfDirectory16ResponseSchema.safeParse({
      ...response,
      invitations: [{ ...response.invitations[0], targetHandle: "other_person" }],
    }).success).toBe(false);
  });
});
