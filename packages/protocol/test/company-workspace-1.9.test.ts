import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_EMAIL_INVITATIONS_CAPABILITY,
  COMPANY_WORKSPACE_19_SCHEMA_VERSION,
  COMPANY_WORKSPACE_19_WIRE_VALUE,
  CompanyEmailInvitationClaim19RequestSchema,
  CompanyEmailInvitationCreate19RequestSchema,
  CompanyEmailInvitationCreate19ResponseSchema,
  CompanyEmailInvitationError19Schema,
  MasEmailResolution19Schema,
  MasVerifiedEmailFact19Schema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.9/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "email-invitation.create.request": CompanyEmailInvitationCreate19RequestSchema,
  "email-invitation.create.response": CompanyEmailInvitationCreate19ResponseSchema,
  "email-invitation.claim.request": CompanyEmailInvitationClaim19RequestSchema,
  "mas-verified-email.fact": MasVerifiedEmailFact19Schema,
  "mas-email-resolution.match": MasEmailResolution19Schema,
  "mas-email-resolution.absent": MasEmailResolution19Schema,
  "invite-link.email-bound-refusal": CompanyEmailInvitationError19Schema,
};

describe("company-workspace/1.9 verified-email invitations", () => {
  it("exports explicit wire, schema and capability constants", () => {
    expect(COMPANY_WORKSPACE_19_WIRE_VALUE).toBe("1.9");
    expect(COMPANY_WORKSPACE_19_SCHEMA_VERSION).toBe(10);
    expect(COMPANY_EMAIL_INVITATIONS_CAPABILITY).toBe("company.email-invitations");
  });

  it("parses every accepted fixture and refuses every reject fixture", () => {
    for (const [message, schema] of Object.entries(schemas)) {
      const fixtures = contract.fixtures.filter(item => item.message === message);
      expect(fixtures.length, message).toBeGreaterThan(0);
      for (const fixture of fixtures)
        expect(schema.safeParse(read(fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("keeps the outward acknowledgement identical across account existence", () => {
    expect(read("fixtures/email-invitation.create-existing.response.json"))
      .toEqual(read("fixtures/email-invitation.create.response.json"));
  });

  it("does not accept an email or token on claim", () => {
    const request = read("fixtures/email-invitation.claim.request.json");
    expect(CompanyEmailInvitationClaim19RequestSchema.safeParse({ ...request as object, email: "person@example.com" }).success).toBe(false);
    expect(CompanyEmailInvitationClaim19RequestSchema.safeParse({ ...request as object, token: "opaque" }).success).toBe(false);
  });

  it("keeps privacy-hidden matches distinct from authoritative absence", () => {
    const hidden = MasEmailResolution19Schema.parse(read("fixtures/mas-email-hidden.match.json"));
    const absent = MasEmailResolution19Schema.parse(read("fixtures/mas-email-absent.result.json"));
    expect(hidden.state).toBe("verified_match");
    if (hidden.state === "verified_match") expect(hidden.directoryVisibility).toBe("hidden");
    expect(absent).toEqual({ state: "absent" });
  });
});
