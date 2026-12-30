import { test } from "node:test";
import assert from "node:assert/strict";
import { companyCosProfileNative } from "./company-cos-profile.ts";
const company = "11111111-1111-4111-8111-111111111111";
const actor = { issuer: "https://issuer.test", subject: "owner", principal: "22222222-2222-4222-8222-222222222222" };
const input = { schemaVersion: 1, requestId: company, expectedRevision: 1, displayName: "Na" };
const fields = { displayName: "Na", role: "chief_of_staff", handle: null, profileRevision: 2, avatarMxc: null, notes: "" };
const view = { ...fields, schemaVersion: 1, companyId: company, agent: { principal: company,
 userId: "@agent:matrix.test", displayName: "Na" }, enabled: true, revision: 1, state: "preparing", canManage: true, canEditProfile: true };
const req = (body: unknown = input) => new Request("https://shell.test/api/profile", {
 method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
test("profile write derives actor and validates server response", async () => {
 const calls: unknown[] = [];
 const route = companyCosProfileNative(async (name, args) => { calls.push({ name, args }); return view; }, () => true);
 assert.equal((await route(actor, req(), company)).status, 200);
 assert.deepEqual(calls, [{ name: "company_ai_profile_write", args: { p_actor: actor.principal, p_company: company, p_input: input } }]);
 assert.equal((await route(actor, req({ ...input, actor: company }), company)).status, 400);
});
test("private responses cannot leak another member and failures remain explicit", async () => {
 const foreign = { ...fields, schemaVersion: 1, pair: { companyPrincipal: company,
 memberPrincipal: company, membershipIncarnation: company }, nameInherited: true, memberNotes: "secret" };
 const route = companyCosProfileNative(async () => foreign, () => true);
 assert.equal((await route(actor, new Request("https://shell.test/profile"), company, true)).status, 503);
 for (const [error, status] of [[{ code: "PT409" }, 409], [{ message: "matrix_denied" }, 403], [{ message: "matrix_invalid" }, 400]] as const) {
  assert.equal((await companyCosProfileNative(async () => { throw error; }, () => true)(actor, req(), company)).status, status);
 }
 assert.equal((await companyCosProfileNative(async () => view, () => false)(actor, req(), company)).status, 503);
});

test("profile edit and AI toggle capabilities stay independent", async () => {
 const adminView = { ...view, canManage: false, canEditProfile: true };
 const response = await companyCosProfileNative(async () => adminView, () => true)(actor,
  new Request("https://shell.test/profile"), company);
 assert.equal(response.status, 200);
 assert.deepEqual(await response.json(), adminView);
});
