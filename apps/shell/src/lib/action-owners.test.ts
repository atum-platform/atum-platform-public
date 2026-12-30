import { describe, expect, it } from "vitest";

import { actionOwnerUserIds, isActionOwner } from "./action-owners.ts";

const owner = "11111111-1111-4111-8111-111111111111";
const other = "22222222-2222-4222-8222-222222222222";

describe("audience-one action owner allowlist", () => {
  it("accepts only explicit UUIDs and de-duplicates them", () => {
    expect(actionOwnerUserIds(` ${owner},invalid,${owner.toUpperCase()},${other} `)).toEqual([owner, other]);
    expect(isActionOwner(owner.toUpperCase(), owner)).toBe(true);
  });

  it("fails closed when the allowlist is absent", () => {
    expect(actionOwnerUserIds("")).toEqual([]);
    expect(isActionOwner(owner, "")).toBe(false);
  });
});
