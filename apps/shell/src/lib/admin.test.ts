import assert from "node:assert/strict";
import test from "node:test";
import { adminPrincipalIds, adminUserIds, isAdminPrincipal, isAdminUser } from "./admin.ts";

const founder = "11111111-1111-4111-8111-111111111111";
const reviewer = "22222222-2222-4222-8222-222222222222";

test("admin allowlist accepts only explicit UUIDs", () => {
  const source = ` ${founder}, invalid,${reviewer.toUpperCase()} `;
  assert.deepEqual([...adminUserIds(source)], [founder, reviewer]);
  assert.equal(isAdminUser(founder, source), true);
  assert.equal(isAdminUser("33333333-3333-4333-8333-333333333333", source), false);
});

test("an absent admin allowlist fails closed", () => {
  assert.equal(isAdminUser(founder, ""), false);
});

test("the MAS principal allowlist fails closed as a whole when empty or malformed", () => {
  assert.equal(adminPrincipalIds(undefined), null);
  assert.equal(adminPrincipalIds(""), null);
  assert.equal(adminPrincipalIds(`${founder},not-a-uuid`), null);
  assert.equal(adminPrincipalIds(` ${founder}`), null);
  assert.equal(adminPrincipalIds(`${founder},${founder}`), null);
  assert.equal(isAdminPrincipal(founder, `${founder},not-a-uuid`), false);
});

test("the MAS principal allowlist admits only explicit canonical UUIDs", () => {
  const source = `${founder}, ${reviewer.toUpperCase()}`;
  assert.deepEqual([...(adminPrincipalIds(source) ?? [])], [founder, reviewer]);
  assert.equal(isAdminPrincipal(founder, source), true);
  assert.equal(isAdminPrincipal("33333333-3333-4333-8333-333333333333", source), false);
});
