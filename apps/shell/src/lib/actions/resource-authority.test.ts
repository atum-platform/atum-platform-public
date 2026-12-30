// @vitest-environment node
import { describe, expect, it, vi } from "vitest";

vi.mock("server-only", () => ({}));

import { parseActionResourceAuthority } from "./resource-authority";

describe("action resource authority", () => {
  it("accepts only an exact pairwise subject and installation UUID", () => {
    expect(parseActionResourceAuthority({
      subject_id: `ps_${"a".repeat(43)}`,
      installation_id: "55555555-5555-4555-8555-555555555555",
    })).toEqual({
      subjectId: `ps_${"a".repeat(43)}`,
      installationId: "55555555-5555-4555-8555-555555555555",
    });
  });

  it.each([
    null,
    {},
    { subject_id: `ps_${"a".repeat(42)}`, installation_id: "55555555-5555-4555-8555-555555555555" },
    { subject_id: `ps_${"a".repeat(43)}`, installation_id: "not-a-uuid" },
  ])("rejects malformed authority %#", (value) => {
    expect(parseActionResourceAuthority(value)).toBeNull();
  });
});
