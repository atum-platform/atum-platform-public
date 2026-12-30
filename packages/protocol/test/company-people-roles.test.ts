import { describe, expect, it } from "vitest";
import {
  COMPANY_DESCRIPTION_TITLE_MAX_CODE_POINTS,
  CompanyMemberDescriptionConflictResponseSchema,
  CompanyMemberDescriptionPatchRequestSchema,
  CompanyMemberDescriptionPatchResponseSchema,
  CompanyPeopleRolesErrorResponseSchema,
  CompanyPeopleRolesResponseSchema,
  isCanonicalCompanyTitle,
  sanitizeCompanyTitle,
} from "../src/company-people-roles.js";

const companyId = "11111111-1111-4111-8111-111111111111";
const channelId = "22222222-2222-4222-8222-222222222222";
const memberRefA = "A".repeat(43);
const memberRefB = "B".repeat(43);
const snapshotDigest = "ab".repeat(32);

describe("company-people-roles protocol schemas (Wave P3 Part 1)", () => {
  it("validates GET people-roles responses strictly and rejects leaked or malformed fields", () => {
    const valid = {
      schemaVersion: 1,
      companyId,
      viewer: { memberRef: memberRefA, role: "member" },
      snapshotDigest,
      people: [
        {
          memberRef: memberRefA,
          role: "member",
          channelLeadOf: [],
          title: null,
          reportsTo: memberRefB,
          descriptionRevision: 0,
        },
        {
          memberRef: memberRefB,
          role: "admin",
          channelLeadOf: [{ channelId, revision: 2 }],
          title: "Engineering manager",
          reportsTo: null,
          descriptionRevision: 4,
        },
      ],
    };
    expect(CompanyPeopleRolesResponseSchema.safeParse(valid).success).toBe(true);

    // Reject unknown/leaked principal or handle fields, wrong schemaVersion, or short memberRef.
    expect(
      CompanyPeopleRolesResponseSchema.safeParse({
        ...valid,
        people: [{ ...valid.people[0], principalId: companyId }],
      }).success,
    ).toBe(false);
    expect(
      CompanyPeopleRolesResponseSchema.safeParse({ ...valid, schemaVersion: 2 }).success,
    ).toBe(false);
    expect(
      CompanyPeopleRolesResponseSchema.safeParse({
        ...valid,
        snapshotDigest: "not-a-sha256",
      }).success,
    ).toBe(false);
    expect(
      CompanyPeopleRolesResponseSchema.safeParse({
        ...valid,
        viewer: { memberRef: "short", role: "owner" },
      }).success,
    ).toBe(false);
  });

  it("validates PATCH description requests, responses, typed 409 conflicts, and error envelopes", () => {
    expect(
      CompanyMemberDescriptionPatchRequestSchema.safeParse({
        schemaVersion: 1,
        expectedRevision: 0,
        title: "Staff Engineer",
        reportsTo: memberRefB,
      }).success,
    ).toBe(true);

    expect(
      CompanyMemberDescriptionPatchRequestSchema.safeParse({
        schemaVersion: 1,
        expectedRevision: 3,
        title: null,
        reportsTo: null,
      }).success,
    ).toBe(true);

    // Must provide at least one editable field and no unknown keys.
    expect(
      CompanyMemberDescriptionPatchRequestSchema.safeParse({
        schemaVersion: 1,
        expectedRevision: 0,
      }).success,
    ).toBe(false);
    expect(
      CompanyMemberDescriptionPatchRequestSchema.safeParse({
        schemaVersion: 1,
        expectedRevision: 0,
        title: "Lead",
        role: "owner",
      }).success,
    ).toBe(false);
    expect(
      CompanyMemberDescriptionPatchRequestSchema.safeParse({
        schemaVersion: 1,
        expectedRevision: -1,
        title: "Lead",
      }).success,
    ).toBe(false);

    const description = {
      memberRef: memberRefA,
      title: "Staff Engineer",
      reportsTo: memberRefB,
      descriptionRevision: 2,
    };
    expect(
      CompanyMemberDescriptionPatchResponseSchema.safeParse({
        schemaVersion: 1,
        companyId,
        description,
      }).success,
    ).toBe(true);

    expect(
      CompanyMemberDescriptionConflictResponseSchema.safeParse({
        schemaVersion: 1,
        error: "conflict",
        scope: "description",
        current: description,
      }).success,
    ).toBe(true);

    expect(
      CompanyMemberDescriptionConflictResponseSchema.safeParse({
        schemaVersion: 1,
        error: "conflict",
        scope: "book",
        current: description,
      }).success,
    ).toBe(false);

    for (const error of [
      "invalid",
      "unauthenticated",
      "denied",
      "not_found",
      "too_large",
      "rate_limited",
      "unavailable",
    ] as const) {
      expect(
        CompanyPeopleRolesErrorResponseSchema.safeParse({ schemaVersion: 1, error }).success,
      ).toBe(true);
    }
  });

  it("aligns title NFC, trimming, whitespace, control, bidi, and 160-code-point bounds with 0636 SQL", () => {
    expect(isCanonicalCompanyTitle("Tr\u01b0\u1edfng nh\u00f3m K\u1ef9 thu\u1eadt")).toBe(true);
    expect(isCanonicalCompanyTitle("\u{1F600}".repeat(160))).toBe(true);
    expect(isCanonicalCompanyTitle("\u{1F600}".repeat(COMPANY_DESCRIPTION_TITLE_MAX_CODE_POINTS + 1))).toBe(false);

    expect(isCanonicalCompanyTitle("")).toBe(false);
    expect(isCanonicalCompanyTitle("   ")).toBe(false);
    expect(isCanonicalCompanyTitle(" Lead ")).toBe(false);
    expect(isCanonicalCompanyTitle("Lead  Manager")).toBe(false);
    expect(isCanonicalCompanyTitle("Bi\u0300nh Lead")).toBe(false);
    expect(isCanonicalCompanyTitle("Lead\nManager")).toBe(false);
    expect(isCanonicalCompanyTitle("Lead\tManager")).toBe(false);
    expect(isCanonicalCompanyTitle("Lead\u202eManager")).toBe(false);
    expect(isCanonicalCompanyTitle("Lead\u0085Manager")).toBe(false);

    expect(sanitizeCompanyTitle("  Bi\u0300nh   Lead\u00a0Team  ")).toBe("B\u00ecnh Lead Team");
    expect(sanitizeCompanyTitle("   ")).toBeNull();
    expect(sanitizeCompanyTitle("Lead\nBreak")).toBeNull();
    expect(sanitizeCompanyTitle("Lead\u202eBidi")).toBeNull();

    // Sol R1 P2: unpaired UTF-16 surrogates fail Zod validation (400) before reaching SQL JSON.
    for (const malformed of ["Lead\ud800", "Lead\udc00", "\udc00\ud800", "A\ud83dB"]) {
      expect(isCanonicalCompanyTitle(malformed)).toBe(false);
      expect(sanitizeCompanyTitle(malformed)).toBeNull();
      expect(
        CompanyMemberDescriptionPatchRequestSchema.safeParse({
          schemaVersion: 1,
          expectedRevision: 0,
          title: malformed,
        }).success,
      ).toBe(false);
    }
    expect(
      CompanyMemberDescriptionPatchRequestSchema.safeParse({
        schemaVersion: 1,
        expectedRevision: 0,
        title: "Lead \u{1F600}",
      }).success,
    ).toBe(true);
  });
});
