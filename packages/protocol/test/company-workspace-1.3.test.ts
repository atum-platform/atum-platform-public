import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORKSPACE_13_SCHEMA_VERSION,
  COMPANY_WORKSPACE_13_WIRE_VALUE,
  CompanyAdminError13Schema,
  CompanyAdminSnapshot13ResponseSchema,
  CompanyCapabilities13ResponseSchema,
  CompanyInvitationAdminAction13RequestSchema,
  CompanyInvitationCreate13RequestSchema,
  CompanyInvitationCreate13ResponseSchema,
  CompanyInvitationMutation13ResponseSchema,
  CompanyInvitationResend13RequestSchema,
  CompanyInvitationResend13ResponseSchema,
  CompanyInvitationSelfAction13RequestSchema,
  CompanyLegacyAdminError13Schema,
  CompanyOwnershipTransfer13RequestSchema,
  CompanyOwnershipTransfer13ResponseSchema,
  CompanyPolicyUpdate13RequestSchema,
  CompanyPolicyUpdate13ResponseSchema,
  CompanyRoleChange13RequestSchema,
  CompanyRoleChange13ResponseSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.3/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "capabilities.response": CompanyCapabilities13ResponseSchema,
  "admin.snapshot.response": CompanyAdminSnapshot13ResponseSchema,
  "role-change.request": CompanyRoleChange13RequestSchema,
  "role-change.response": CompanyRoleChange13ResponseSchema,
  "ownership-transfer.request": CompanyOwnershipTransfer13RequestSchema,
  "ownership-transfer.response": CompanyOwnershipTransfer13ResponseSchema,
  "policy-update.request": CompanyPolicyUpdate13RequestSchema,
  "policy-update.response": CompanyPolicyUpdate13ResponseSchema,
  "invitation-create.request": CompanyInvitationCreate13RequestSchema,
  "invitation-create.response": CompanyInvitationCreate13ResponseSchema,
  "invitation-self.request": CompanyInvitationSelfAction13RequestSchema,
  "invitation-admin.request": CompanyInvitationAdminAction13RequestSchema,
  "invitation-mutation.response": CompanyInvitationMutation13ResponseSchema,
  "invitation-resend.request": CompanyInvitationResend13RequestSchema,
  "invitation-resend.response": CompanyInvitationResend13ResponseSchema,
  "admin.error.response": CompanyAdminError13Schema,
  "legacy-admin.error.response": CompanyLegacyAdminError13Schema,
};

describe("company-workspace/1.3 closed wire", () => {
  it("exports the explicit selector and schema version", () => {
    expect(COMPANY_WORKSPACE_13_WIRE_VALUE).toBe("1.3");
    expect(COMPANY_WORKSPACE_13_SCHEMA_VERSION).toBe(4);
  });

  it("parses every message fixture according to its expectation", () => {
    for (const [message, schema] of Object.entries(schemas)) {
      const fixtures = contract.fixtures.filter(item => item.message === message);
      expect(fixtures.length, message).toBeGreaterThan(0);
      for (const fixture of fixtures)
        expect(schema.safeParse(read(fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("requires exactly one matching active owner", () => {
    const snapshot = read("fixtures/admin-snapshot.response.json") as Record<string, unknown>;
    const members = snapshot.members as Array<Record<string, unknown>>;
    expect(CompanyAdminSnapshot13ResponseSchema.safeParse({
      ...snapshot,
      members: members.map(member => ({ ...member, role: "admin" })),
    }).success).toBe(false);
  });

  it("resend is a fresh pending attempt linked from the superseded attempt", () => {
    const response = CompanyInvitationResend13ResponseSchema.parse(read("fixtures/invitation-resend.response.json"));
    expect(response.superseded.supersededByInvitationId).toBe(response.replacement.id);
    expect(response.superseded.id).not.toBe(response.replacement.id);
    expect(response.replacement.state).toBe("pending");
  });

  it("advertises activated successors without changing the 1.3 envelope", () => {
    const capabilities = CompanyCapabilities13ResponseSchema.parse(read("fixtures/capabilities-active.response.json"));
    expect(capabilities.supportedWireVersions).toEqual(["1", "1.1", "1.2", "1.3", "1.4", "1.5"]);
    expect(capabilities.features).toMatchObject({ channelAdmission: true, companyConversations: true });
    expect(capabilities.activation.companyConversations).toBe("inactive");
  });

  it("keeps the 1.1 company schema closed instead of adding owner", async () => {
    const { CompanySchema } = await import("../src/company-workspace.js");
    expect(CompanySchema.safeParse({
      id: "13000000-0000-4000-8000-000000000001",
      displayName: "Atum",
      role: "owner",
      authorityGeneration: 1,
    }).success).toBe(false);
  });
});
