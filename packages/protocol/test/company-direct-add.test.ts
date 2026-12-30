import { readFileSync } from "node:fs";
import { expect, test } from "vitest";
import * as schemas from "../src/company-workspace.js";

const root = (path: string) => new URL(`../../../spec/${path}`, import.meta.url);
const read = (path: string) => JSON.parse(readFileSync(root(path), "utf8"));
const manifest = read("company-direct-add/v1/contract.json");
const schemaFor = (message: string) => message === "request" ? schemas.CompanyMemberAdd112RequestSchema
  : message === "response" ? schemas.CompanyMemberAdd112ResponseSchema : schemas.CompanyMemberAddReadiness112ResponseSchema;

for (const fixture of manifest.fixtures) test(`direct add fixture ${fixture.file}`, () => {
  const parsed = schemaFor(fixture.message).safeParse(read(`company-direct-add/v1/${fixture.file}`));
  expect(parsed.success).toBe(fixture.expect === "accept");
});

test("every pack file is listed and every fixture is declared", () => {
  const listed = new Set(manifest.pack_files);
  for (const fixture of manifest.fixtures) expect(listed.has(fixture.file)).toBe(true);
  expect(manifest.pack_files.filter((f: string) => f.startsWith("fixtures/")).length).toBe(manifest.fixtures.length);
});

test("the unknown-user outcome carries nothing that could separate its causes", () => {
  const unknown = read("company-direct-add/v1/fixtures/response.unknown-user.json");
  expect(Object.keys(unknown).sort()).toEqual(["outcome", "replayed", "schemaVersion"]);
  for (const detail of ["reason", "retryable", "hidden", "state"])
    expect(schemas.CompanyMemberAdd112ResponseSchema.safeParse({ ...unknown, [detail]: "x" }).success).toBe(false);
});

test("an email target and its invited answer carry no account-existence bit", () => {
  const invited = read("company-direct-add/v1/fixtures/response.invited.json");
  expect(Object.keys(invited).sort()).toEqual(["expiresAt", "invitationId", "outcome", "replayed", "schemaVersion"]);
  expect(schemas.CompanyMemberAdd112ResponseSchema.safeParse({ ...invited, memberRef: "x".repeat(43) }).success).toBe(false);
  // An added result needs the history row; an email request is never an add.
  expect(schemas.CompanyMemberAdd112ResponseSchema.safeParse({ ...invited, outcome: "added" }).success).toBe(false);
});

test("the request never accepts a principal, an owner role or both target kinds at once", () => {
  const request = read("company-direct-add/v1/fixtures/request.matrix-user.json");
  const parse = (value: unknown) => schemas.CompanyMemberAdd112RequestSchema.safeParse(value).success;
  expect(parse(request)).toBe(true);
  expect(parse({ ...request, principal: "13000000-0000-4000-8000-000000000009" })).toBe(false);
  expect(parse({ ...request, role: "owner" })).toBe(false);
  expect(parse({ ...request, role: "admin" })).toBe(true);
  expect(parse({ ...request, target: { ...request.target, email: "a@b.co", locale: "vi" } })).toBe(false);
  expect(parse({ ...request, target: { kind: "matrixUser", memberMatrixUser: "@Upper:atum.example" } })).toBe(false);
});

test("invite readiness profile 3 is profile 2 plus directAdd, and profiles 1 and 2 stay frozen", () => {
  const manifest3 = read("company-invites/v3/contract.json");
  for (const fixture of manifest3.fixtures)
    expect(schemas.CompanyInviteCapabilities3Schema.safeParse(read(`company-invites/v3/${fixture.file}`)).success, fixture.file)
      .toBe(fixture.expect === "accept");
  const v3 = read("company-invites/v3/fixtures/capabilities.response.json");
  expect(schemas.CompanyInviteCapabilities2Schema.safeParse(v3).success).toBe(false);
  const { directAdd: _removed, ...profile2 } = { ...v3, schemaVersion: 2 };
  expect(schemas.CompanyInviteCapabilities2Schema.safeParse(profile2).success).toBe(true);
  expect(schemas.CompanyInviteCapabilitiesSchema.safeParse(read("company-invites/v1/fixtures/capabilities.response.json")).success).toBe(true);
});

test("company policy 1.3 requires directMemberAdd and leaves 1.2 byte-identical", () => {
  const manifest3 = read("company-policy/v1.3/contract.json");
  for (const fixture of manifest3.fixtures) {
    const schema = fixture.message === "snapshot" ? schemas.CompanyAdminSnapshotPolicy3ResponseSchema
      : fixture.message === "response" ? schemas.CompanyPolicyUpdate3ResponseSchema : schemas.CompanyPolicyUpdate3RequestSchema;
    expect(schema.safeParse(read(`company-policy/v1.3/${fixture.file}`)).success, fixture.file).toBe(fixture.expect === "accept");
  }
  const update = read("company-policy/v1.3/fixtures/update.request.json");
  delete update.policy.directMemberAdd;
  expect(schemas.CompanyPolicyUpdate3RequestSchema.safeParse(update).success).toBe(false);
  expect(schemas.CompanyPolicyUpdate12RequestSchema.safeParse(update).success).toBe(true);
  update.policy.directMemberAdd = "admins";
  expect(schemas.CompanyPolicyUpdate12RequestSchema.safeParse(update).success).toBe(false);
  update.policy.directMemberAdd = "everyone";
  expect(schemas.CompanyPolicyUpdate3RequestSchema.safeParse(update).success).toBe(false);
});

test("the schema is the route's rule: an email target cannot carry the admin role", () => {
  const email = read("company-direct-add/v1/fixtures/request.email.json");
  const parse = (value: unknown) => schemas.CompanyMemberAdd112RequestSchema.safeParse(value).success;
  expect(parse(email)).toBe(true);
  expect(parse({ ...email, role: "admin" })).toBe(false);
  expect(parse(read("company-direct-add/v1/fixtures/request.invalid-email-admin.json"))).toBe(false);
  // The Matrix-ID target keeps both roles.
  expect(parse({ ...read("company-direct-add/v1/fixtures/request.matrix-user.json"), role: "admin" })).toBe(true);
});

test("every completed outcome carries replayed, so a retry is distinguishable from a fresh answer", () => {
  for (const name of ["added", "already-member", "invited", "not-allowed", "roster-full", "unknown-user"]) {
    const body = read(`company-direct-add/v1/fixtures/response.${name}.json`);
    expect(typeof body.replayed, name).toBe("boolean");
    const { replayed: _removed, ...without } = body;
    expect(schemas.CompanyMemberAdd112ResponseSchema.safeParse(without).success, name).toBe(false);
    expect(schemas.CompanyMemberAdd112ResponseSchema.safeParse({ ...body, replayed: true }).success, name).toBe(true);
  }
});
