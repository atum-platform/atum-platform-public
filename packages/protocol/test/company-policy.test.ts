import { readFileSync } from "node:fs";
import { expect, test } from "vitest";
import { CompanyAdminSnapshotPolicy11ResponseSchema, CompanyPolicyUpdate11RequestSchema, CompanyPolicyUpdate11ResponseSchema, CompanyPolicyUpdate13RequestSchema } from "../src/company-workspace.js";
const pack = new URL("../../../spec/company-policy/v1.1/", import.meta.url);
const read = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
for (const fixture of read("contract.json").fixtures) test(fixture.file, () => {
  const schema = fixture.message === "snapshot" ? CompanyAdminSnapshotPolicy11ResponseSchema : fixture.message === "response" ? CompanyPolicyUpdate11ResponseSchema : CompanyPolicyUpdate11RequestSchema;
  expect(schema.safeParse(read(fixture.file)).success).toBe(fixture.expect === "accept");
});
test("predecessor policy remains frozen", () => {
  expect(CompanyPolicyUpdate13RequestSchema.safeParse(read("fixtures/update.request.json")).success).toBe(false);
});
test("membership fields are required and strict", () => {
  const input = read("fixtures/update.request.json");
  delete input.policy.privateChannelMembership;
  expect(CompanyPolicyUpdate11RequestSchema.safeParse(input).success).toBe(false);
  input.policy.privateChannelMembership = "members";
  input.policy.untrusted = true;
  expect(CompanyPolicyUpdate11RequestSchema.safeParse(input).success).toBe(false);
});

test("successor invitation policy validates members/admins without widening frozen profile", async () => {
  const { CompanyPolicyUpdate12RequestSchema } = await import("../src/company-workspace.js");
  const input = read("fixtures/update.request.json");
  input.policy.companyInvitations = "members";
  expect(CompanyPolicyUpdate12RequestSchema.safeParse(input).success).toBe(true);
  expect(CompanyPolicyUpdate11RequestSchema.safeParse(input).success).toBe(false);
  input.policy.companyInvitations = "admins";
  expect(CompanyPolicyUpdate12RequestSchema.safeParse(input).success).toBe(true);
  input.policy.companyInvitations = "everyone";
  expect(CompanyPolicyUpdate12RequestSchema.safeParse(input).success).toBe(false);
});

test("successor frozen fixtures validate", async () => {
  const schemas = await import("../src/company-workspace.js");
  const root = new URL("../../../spec/company-policy/v1.2/", import.meta.url);
  const manifest = JSON.parse(readFileSync(new URL("contract.json", root), "utf8"));
  for (const fixture of manifest.fixtures) {
    const schema = fixture.message === "snapshot" ? schemas.CompanyAdminSnapshotPolicy12ResponseSchema
      : fixture.message === "response" ? schemas.CompanyPolicyUpdate12ResponseSchema : schemas.CompanyPolicyUpdate12RequestSchema;
    expect(schema.safeParse(JSON.parse(readFileSync(new URL(fixture.file, root), "utf8"))).success).toBe(fixture.expect === "accept");
  }
});

test("operation readiness contract distinguishes acceptance and delivery", async () => {
  const { CompanyInviteCapabilitiesSchema } = await import("../src/company-workspace.js");
  const input = JSON.parse(readFileSync(new URL("../../../spec/company-invites/v1/fixtures/capabilities.response.json", import.meta.url), "utf8"));
  expect(CompanyInviteCapabilitiesSchema.safeParse(input).success).toBe(true);
  input.emailInvite = "ready";
  expect(CompanyInviteCapabilitiesSchema.safeParse(input).success).toBe(false);
});

test("invite readiness profile 2 and mail status fixtures validate; profile 1 stays frozen", async () => {
  const schemas = await import("../src/company-workspace.js");
  const root = new URL("../../../spec/company-invites/v2/", import.meta.url);
  const manifest = JSON.parse(readFileSync(new URL("contract.json", root), "utf8"));
  for (const fixture of manifest.fixtures) {
    const schema = fixture.message === "capabilities" ? schemas.CompanyInviteCapabilities2Schema : schemas.CompanyEmailInvitationStatus19ResponseSchema;
    expect(schema.safeParse(JSON.parse(readFileSync(new URL(fixture.file, root), "utf8"))).success, fixture.file).toBe(fixture.expect === "accept");
  }
  const v1 = JSON.parse(readFileSync(new URL("../../../spec/company-invites/v1/fixtures/capabilities.response.json", import.meta.url), "utf8"));
  expect(schemas.CompanyInviteCapabilitiesSchema.safeParse(v1).success).toBe(true);
  expect(schemas.CompanyInviteCapabilities2Schema.safeParse(v1).success).toBe(false);
});

test("mail status carries no address, token or fingerprint and rejects extra fields", async () => {
  const { CompanyEmailInvitationStatus19ResponseSchema } = await import("../src/company-workspace.js");
  const sent = JSON.parse(readFileSync(new URL("../../../spec/company-invites/v2/fixtures/mail-status.sent.response.json", import.meta.url), "utf8"));
  expect(CompanyEmailInvitationStatus19ResponseSchema.safeParse({ ...sent, email: "a@b.co" }).success).toBe(false);
  expect(CompanyEmailInvitationStatus19ResponseSchema.safeParse({ ...sent, sentAt: null }).success).toBe(false);
});
