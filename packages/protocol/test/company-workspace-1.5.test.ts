import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORKSPACE_15_SCHEMA_VERSION,
  COMPANY_WORKSPACE_15_WIRE_VALUE,
  CompanyConversationDirectory15ResponseSchema,
  CompanyConversationError15Schema,
  CompanyConversationExpand15RequestSchema,
  CompanyConversationHidden15RequestSchema,
  CompanyConversationHidden15ResponseSchema,
  CompanyConversationOpen15RequestSchema,
  CompanyConversationOpen15ResponseSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.5/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "conversation-directory.response": CompanyConversationDirectory15ResponseSchema,
  "conversation-open.request": CompanyConversationOpen15RequestSchema,
  "conversation-expand.request": CompanyConversationExpand15RequestSchema,
  "conversation-open.response": CompanyConversationOpen15ResponseSchema,
  "conversation-hidden.request": CompanyConversationHidden15RequestSchema,
  "conversation-hidden.response": CompanyConversationHidden15ResponseSchema,
  "conversation.error.response": CompanyConversationError15Schema,
  "legacy-conversation.error.response": CompanyConversationError15Schema,
};

describe("company-workspace/1.5 closed wire", () => {
  it("exports explicit 1.5/schema 6 constants", () => {
    expect(COMPANY_WORKSPACE_15_WIRE_VALUE).toBe("1.5");
    expect(COMPANY_WORKSPACE_15_SCHEMA_VERSION).toBe(6);
  });

  it("parses message fixtures according to expectation", () => {
    for (const [message, schema] of Object.entries(schemas)) {
      const fixtures = contract.fixtures.filter(item => item.message === message);
      expect(fixtures.length, message).toBeGreaterThan(0);
      for (const fixture of fixtures)
        expect(schema.safeParse(read(fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("accepts any request order but rejects duplicate participants", () => {
    const request = CompanyConversationOpen15RequestSchema.parse(read("fixtures/conversation-open.request.json"));
    expect(CompanyConversationOpen15RequestSchema.safeParse({
      ...request,
      participantMemberRefs: [...request.participantMemberRefs].reverse(),
    }).success).toBe(true);
    expect(CompanyConversationOpen15RequestSchema.safeParse({
      ...request,
      participantMemberRefs: [request.participantMemberRefs[0], request.participantMemberRefs[0]],
    }).success).toBe(false);
  });

  it("requires exactly two participants for a DM and three to nine for a group DM", () => {
    const group = CompanyConversationOpen15ResponseSchema.parse(read("fixtures/conversation-group.response.json"));
    expect(group.conversation.kind).toBe("group_dm");
    expect(group.conversation.participants).toHaveLength(3);
    expect(CompanyConversationOpen15ResponseSchema.safeParse({
      ...group,
      conversation: { ...group.conversation, kind: "dm" },
    }).success).toBe(false);
  });

  it("models hide as per-user state without an authority mutation", () => {
    const response = CompanyConversationHidden15ResponseSchema.parse(read("fixtures/conversation-hidden.response.json"));
    expect(response.hidden).toBe(true);
    expect(response).not.toHaveProperty("state");
    expect(response).not.toHaveProperty("participants");
  });

  it("matches the language-neutral participant digest vectors", () => {
    for (const file of ["fixtures/participant-digest-dm.vector.json", "fixtures/participant-digest-group.vector.json"]) {
      const vector = read(file) as { companyId: string; kind: string; participants: Array<{ memberRef: string; admissionEpoch: number }>; participantSetDigest: string };
      const preimage = `atum.company-conversation-participant-set/1\ncompanyId=${vector.companyId}\nkind=${vector.kind}\n${vector.participants.map(participant => `member=${participant.memberRef}:${participant.admissionEpoch}\n`).join("")}`;
      expect(createHash("sha256").update(preimage, "utf8").digest("hex"), file).toBe(vector.participantSetDigest);
    }
  });
});
