import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORKSPACE_14_SCHEMA_VERSION,
  COMPANY_WORKSPACE_14_WIRE_VALUE,
  CompanyChannelAdmittedDirectory14ResponseSchema,
  CompanyChannelAdmittedSnapshot14Schema,
  CompanyChannelBrowse14ResponseSchema,
  CompanyChannelCommand14RequestSchema,
  CompanyChannelCommand14ResponseSchema,
  CompanyChannelError14Schema,
  CompanyChannelInvitation14ResponseSchema,
  CompanyChannelMembers14ResponseSchema,
  CompanyChannelSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.4/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "channel-browse.response": CompanyChannelBrowse14ResponseSchema,
  "channel-admitted-directory.response": CompanyChannelAdmittedDirectory14ResponseSchema,
  "channel-admitted.snapshot": CompanyChannelAdmittedSnapshot14Schema,
  "channel-members.response": CompanyChannelMembers14ResponseSchema,
  "channel-invitation.response": CompanyChannelInvitation14ResponseSchema,
  "channel-command.request": CompanyChannelCommand14RequestSchema,
  "channel-command.response": CompanyChannelCommand14ResponseSchema,
  "channel.error.response": CompanyChannelError14Schema,
};

describe("company-workspace/1.4 closed wire", () => {
  it("exports the explicit selector and schema version", () => {
    expect(COMPANY_WORKSPACE_14_WIRE_VALUE).toBe("1.4");
    expect(COMPANY_WORKSPACE_14_SCHEMA_VERSION).toBe(5);
  });

  it("parses all message fixtures according to expectation", () => {
    for (const [message, schema] of Object.entries(schemas)) {
      const fixtures = contract.fixtures.filter(item => item.message === message);
      expect(fixtures.length, message).toBeGreaterThan(0);
      for (const fixture of fixtures)
        expect(schema.safeParse(read(fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("public browse cannot carry private metadata or a room binding", () => {
    const browse = read("fixtures/channel-browse.response.json") as { channels: Array<Record<string, unknown>> };
    expect(CompanyChannelBrowse14ResponseSchema.safeParse({
      ...browse,
      channels: [{ ...browse.channels[0], visibility: "private" }],
    }).success).toBe(false);
    expect(CompanyChannelBrowse14ResponseSchema.safeParse({
      ...browse,
      channels: [{ ...browse.channels[0], room: { state: "ready", roomId: "!x:example" } }],
    }).success).toBe(false);
  });

  it("the default channel cannot be private", () => {
    const snapshot = read("fixtures/channel-admitted-private.snapshot.json") as Record<string, unknown>;
    const channel = snapshot.channel as Record<string, unknown>;
    expect(CompanyChannelAdmittedSnapshot14Schema.safeParse({
      ...snapshot,
      channel: { ...channel, systemKey: "default" },
    }).success).toBe(false);
  });

  it("does not widen the 1.1 channel visibility enum", () => {
    expect(CompanyChannelSchema.safeParse({
      id: "14000000-0000-4000-8000-000000000002",
      companyId: "14000000-0000-4000-8000-000000000001",
      displayName: "secret",
      visibility: "private",
      state: "active",
      ownerMemberRef: "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE",
      projectId: null,
      authorityGeneration: 1,
      channelGeneration: 1,
    }).success).toBe(false);
  });
});
