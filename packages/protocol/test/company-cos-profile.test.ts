import { describe, it, expect } from "vitest";
import { CompanyAIProfileViewSchema, CompanyPrivateCosProfileViewSchema,
 CompanyAIProfileWriteRequestSchema, CompanyPrivateCosProfileWriteRequestSchema } from "../src/company-cos-profile.js";
import { CompanyAIViewSchema } from "../src/company-ai.js";
import { readFileSync } from "node:fs";
const uuid = "11111111-1111-4111-8111-111111111111";
const base = { schemaVersion: 1, requestId: uuid, expectedRevision: 1 };
describe("card-first CoS profile contract", () => {
 it("reads frozen literal fixtures unchanged", () => {
  const legacy = JSON.parse(readFileSync(new URL("../../../spec/company-cos-profile/v1.1/fixtures/legacy-company-view.json", import.meta.url), "utf8"));
  expect(CompanyAIViewSchema.safeParse(legacy).success).toBe(true);
 });
 it("accepts named profiles and private inheritance without exposing another pair", () => {
  const fields = { displayName: "SKINEXA CoS", role: "chief_of_staff", handle: null,
    profileRevision: 1, avatarMxc: null, notes: "Company notes" };
  expect(CompanyAIProfileViewSchema.parse({ ...fields, schemaVersion: 1, companyId: uuid,
    agent: { principal: uuid, userId: "@agent:example.org", displayName: fields.displayName },
    enabled: true, revision: 1, state: "preparing", canManage: true, canEditProfile: true }).displayName).toBe(fields.displayName);
  const longName = "界".repeat(120) + " CoS";
  expect(CompanyAIProfileViewSchema.parse({ ...fields, displayName: longName, schemaVersion: 1, companyId: uuid,
    agent: { principal: uuid, userId: "@agent:example.org", displayName: longName },
    enabled: true, revision: 1, state: "preparing", canManage: false, canEditProfile: true }).displayName).toBe(longName);
  expect(CompanyPrivateCosProfileViewSchema.parse({ ...fields, schemaVersion: 1,
    pair: { companyPrincipal: uuid, memberPrincipal: uuid, membershipIncarnation: uuid },
    nameInherited: true, memberNotes: "" }).nameInherited).toBe(true);
 });
 it("fences writes and rejects authority fields, empty edits, and unbounded content", () => {
  expect(CompanyAIProfileWriteRequestSchema.safeParse({ ...base, displayName: "Na" }).success).toBe(true);
  for (const patch of [{}, { displayName: "" }, { displayName: "a".repeat(81) },
    { displayName: "Na", actor: uuid }, { notes: "a".repeat(16001) }, { avatarMxc: "https://evil.test/x" }]) {
    expect(CompanyAIProfileWriteRequestSchema.safeParse({ ...base, ...patch }).success).toBe(false);
  }
  expect(CompanyPrivateCosProfileWriteRequestSchema.safeParse({ ...base, membershipIncarnation: uuid, nameOverride: null }).success).toBe(true);
  expect(CompanyPrivateCosProfileWriteRequestSchema.safeParse({ ...base, nameOverride: "Na" }).success).toBe(false);
  // S5 sends changed fields only: a generated 124-character name is valid for reading,
  // while an instructions-only edit must omit that unchanged name.
  expect(CompanyAIProfileWriteRequestSchema.safeParse({ ...base, notes: "Updated notes" }).success).toBe(true);
  expect(CompanyAIProfileWriteRequestSchema.safeParse({ ...base, displayName: "界".repeat(120) + " CoS", notes: "Updated" }).success).toBe(false);
 });
});
