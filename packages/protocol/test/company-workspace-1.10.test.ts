import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_DIRECTORY_INVITATIONS_CAPABILITY,
  COMPANY_WORKSPACE_110_SCHEMA_VERSION,
  COMPANY_WORKSPACE_110_WIRE_VALUE,
  CompanyAdminSnapshot110ResponseSchema,
  CompanyAdminSnapshot13ResponseSchema,
  CompanyCapabilities110ResponseSchema,
  CompanyCapabilities13ResponseSchema,
  CompanyInvitation13Schema,
  CompanyInvitation110Schema,
  CompanyInvitationCreate110RequestSchema,
  CompanyInvitationCreate110ResponseSchema,
  CompanyInvitationCreate13RequestSchema,
  CompanyInvitationMutation110ResponseSchema,
  CompanyInvitationResend110ResponseSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.10/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const v13 = (file: string): unknown =>
  JSON.parse(readFileSync(new URL(`../../../spec/company-workspace/v1.3/${file}`, import.meta.url), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "invitation-create.request": CompanyInvitationCreate110RequestSchema,
  "invitation-create.response": CompanyInvitationCreate110ResponseSchema,
  "invitation-mutation.response": CompanyInvitationMutation110ResponseSchema,
  "invitation-resend.response": CompanyInvitationResend110ResponseSchema,
  "admin.snapshot.response": CompanyAdminSnapshot110ResponseSchema,
  "capabilities.response": CompanyCapabilities110ResponseSchema,
};

describe("company-workspace/1.10 directory invitations", () => {
  it("exports explicit wire, schema and capability constants", () => {
    expect(COMPANY_WORKSPACE_110_WIRE_VALUE).toBe("1.10");
    expect(COMPANY_WORKSPACE_110_SCHEMA_VERSION).toBe(11);
    expect(COMPANY_DIRECTORY_INVITATIONS_CAPABILITY).toBe("company.directory-invitations");
  });

  it("parses every accepted fixture and refuses every reject fixture", () => {
    for (const [message, schema] of Object.entries(schemas)) {
      const fixtures = contract.fixtures.filter(item => item.message === message);
      expect(fixtures.length, message).toBeGreaterThan(0);
      for (const fixture of fixtures)
        expect(schema.safeParse(read(fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("takes a Matrix user ID, never a principal, and leaves the handle input on 1.3", () => {
    const request = read("fixtures/invitation-create.request.json") as Record<string, unknown>;
    expect(CompanyInvitationCreate110RequestSchema.safeParse({ ...request, memberPrincipal: request.requestId }).success).toBe(false);
    const { memberMatrixUser: _user, ...rest } = request;
    expect(CompanyInvitationCreate110RequestSchema.safeParse({ ...rest, memberHandle: "lan_nguyen" }).success).toBe(false);
    expect(CompanyInvitationCreate13RequestSchema.safeParse(v13("fixtures/invitation-create.request.json")).success).toBe(true);
  });

  it("differs from the 1.3 invitation only by a nullable handle", () => {
    const handled = (read("fixtures/invitation-create-handled.response.json") as { invitation: unknown }).invitation;
    const bare = (read("fixtures/invitation-create.response.json") as { invitation: unknown }).invitation;
    expect(CompanyInvitation13Schema.safeParse(handled).success).toBe(true);
    expect(CompanyInvitation110Schema.safeParse(handled).success).toBe(true);
    expect(CompanyInvitation13Schema.safeParse(bare).success).toBe(false);
    expect(CompanyInvitation110Schema.safeParse(bare).success).toBe(true);
  });

  it("keeps frozen 1.3 messages closed to schemaVersion 11", () => {
    const snapshot = read("fixtures/admin.snapshot.response.json");
    expect(CompanyAdminSnapshot13ResponseSchema.safeParse(snapshot).success).toBe(false);
    expect(CompanyAdminSnapshot13ResponseSchema.safeParse(v13("fixtures/admin-snapshot.response.json")).success).toBe(true);
    expect(CompanyAdminSnapshot110ResponseSchema.safeParse(v13("fixtures/admin-snapshot.response.json")).success).toBe(false);
  });

  it("refuses a pre-1.10 platform's capability answer as the 1.10 probe result", () => {
    const old = v13("fixtures/capabilities-active.response.json");
    expect(CompanyCapabilities13ResponseSchema.safeParse(old).success).toBe(true);
    expect(CompanyCapabilities110ResponseSchema.safeParse(old).success).toBe(false);
  });

  it("links a resend's superseded attempt to its replacement", () => {
    const resend = read("fixtures/invitation-resend.response.json") as { replacement: { id: string } };
    expect(CompanyInvitationResend110ResponseSchema.safeParse({ ...resend,
      replacement: { ...resend.replacement, id: "11000000-0000-4000-8000-0000000000ff" } }).success).toBe(false);
  });
});
