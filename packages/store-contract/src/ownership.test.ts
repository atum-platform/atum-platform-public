import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import {
  projectOwnership,
  type StoreOwnershipEntitlement,
} from "./ownership.ts";

const data = (file: string) =>
  JSON.parse(
    readFileSync(
      new URL(`../../../spec/store/v1.1/fixtures/${file}`, import.meta.url),
      "utf8",
    ),
  );

const ownershipFixtures = [
  "ownership-available.json",
  "ownership-gift.json",
  "ownership-owned-over-visit.json",
  "ownership-purchased.json",
  "ownership-skill-assistant.json",
  "ownership-visiting.json",
];

for (const file of ownershipFixtures) {
  test(`projects frozen ${file}`, () => {
    const fixture = data(file);
    assert.deepEqual(
      projectOwnership(fixture.item, fixture.entitlements, fixture.petAccess),
      fixture.expected,
    );
  });
}

const PET = { itemId: "pet/gigi", kind: "pet" };
const SKILL = { itemId: "skill/research", kind: "skill" };
const AGENT = { itemId: "agent/research", kind: "agent" };
const A = "10000000-0000-4000-8000-000000000005";
const B = "20000000-0000-4000-8000-000000000006";

function entitlement(
  item: typeof PET | typeof SKILL | typeof AGENT,
  source?: StoreOwnershipEntitlement["source"],
): StoreOwnershipEntitlement {
  return {
    ...item,
    state: "active",
    assistantId: item.kind === "pet" ? null : A,
    subscription:
      item.kind === "agent" ? { state: "active" } : null,
    ...(source === undefined ? {} : { source }),
  };
}

test("selects source priority independent of entitlement order", () => {
  const grants = [
    entitlement(PET, "promo"),
    entitlement(PET, "compensation"),
    entitlement(PET, "gift"),
    entitlement(PET, "purchase"),
  ];
  const expected = {
    state: "owned",
    source: "purchase",
    assistantIds: [],
    until: null,
  };
  assert.deepEqual(projectOwnership(PET, grants, null), expected);
  assert.deepEqual(projectOwnership(PET, [...grants].reverse(), null), expected);
  assert.deepEqual(
    projectOwnership(PET, [grants[2], grants[0], grants[3], grants[1]], null),
    expected,
  );
});

test("collects sorted, distinct valid skill assistants", () => {
  const grants = [
    entitlement(SKILL, "gift"),
    { ...entitlement(SKILL, "promo"), assistantId: B },
    { ...entitlement(SKILL, "purchase"), assistantId: A },
    { ...entitlement(SKILL, "purchase"), assistantId: "not-a-uuid" },
  ];
  assert.deepEqual(projectOwnership(SKILL, grants, null), {
    state: "owned",
    source: "purchase",
    assistantIds: [A, B],
    until: null,
  });
});

test("ignores revoked grants and lapsed hires while retaining cancelled hires", () => {
  const revoked = { ...entitlement(PET), state: "revoked" };
  assert.deepEqual(projectOwnership(PET, [revoked], null), {
    state: "available",
    source: null,
    assistantIds: [],
    until: null,
  });
  assert.equal(
    projectOwnership(
      AGENT,
      [{ ...entitlement(AGENT), subscription: { state: "lapsed" } }],
      null,
    ).state,
    "available",
  );
  assert.deepEqual(
    projectOwnership(
      AGENT,
      [{ ...entitlement(AGENT, "gift"), subscription: { state: "cancelled" } }],
      null,
    ),
    { state: "owned", source: "gift", assistantIds: [A], until: null },
  );
});

test("uses purchase for legacy rows without source and enforces item scope", () => {
  assert.equal(projectOwnership(PET, [entitlement(PET)], null).source, "purchase");
  assert.equal(
    projectOwnership(
      PET,
      [{ ...entitlement(PET), source: "toString" as never }],
      null,
    ).state,
    "available",
  );
  assert.equal(
    projectOwnership(PET, [{ ...entitlement(PET), assistantId: A }], null).state,
    "available",
  );
  assert.equal(
    projectOwnership(SKILL, [{ ...entitlement(SKILL), assistantId: null }], null)
      .state,
    "available",
  );
  assert.equal(
    projectOwnership(AGENT, [{ ...entitlement(AGENT), subscription: null }], null)
      .state,
    "available",
  );
  assert.equal(
    projectOwnership(PET, [{ ...entitlement(PET), kind: "skill" }], null).state,
    "available",
  );
});

test("owned pet wins over a visit; only valid pet visits project as visiting", () => {
  const visit = { state: "visiting" as const, until: "2026-10-13T00:00:00.000Z" };
  assert.equal(projectOwnership(PET, [entitlement(PET)], visit).state, "owned");
  assert.equal(projectOwnership(PET, [], visit).state, "visiting");
  assert.equal(
    projectOwnership(PET, [], { ...visit, until: "not-a-timestamp" }).state,
    "available",
  );
  assert.equal(
    projectOwnership(PET, [], { ...visit, until: "October 13, 2026" }).state,
    "available",
  );
  assert.equal(projectOwnership(SKILL, [], visit).state, "available");
});

test("does not mutate its inputs", () => {
  const fixture = data("ownership-owned-over-visit.json");
  const before = JSON.parse(JSON.stringify(fixture));
  Object.freeze(fixture.item);
  Object.freeze(fixture.entitlements[0]);
  Object.freeze(fixture.entitlements);
  Object.freeze(fixture.petAccess);
  projectOwnership(fixture.item, fixture.entitlements, fixture.petAccess);
  assert.deepEqual(fixture, before);
});
