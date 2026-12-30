import { describe, expect, it } from "vitest";
import {
  OFFICIAL_ACCOUNTS_MAX, OFFICIAL_ACCOUNTS_PROFILE, OfficialAccountsSchema, VerificationTierSchema,
} from "../src/official-accounts.js";

const FOUNDER = "@user-0123456789abcdef0123456789abcdef:atumplatform.com";
const PARTNER = "@user-fedcba9876543210fedcba9876543210:atumplatform.com";
const founderRow = { user_id: FOUNDER, tier: "official", role: "founder", handle: "founder" };
const partnerRow = { user_id: PARTNER, tier: "verified", role: null, handle: null };
const answer = { profile: OFFICIAL_ACCOUNTS_PROFILE, founder: { user_id: FOUNDER }, accounts: [founderRow, partnerRow] };
const refused = (value: unknown) => OfficialAccountsSchema.safeParse(value).success === false;

describe("official accounts contract", () => {
  it("accepts a founder answer, a founderless answer and an empty one", () => {
    expect(OfficialAccountsSchema.parse(answer)).toEqual(answer);
    expect(OfficialAccountsSchema.parse({ ...answer, founder: null, accounts: [partnerRow] }).founder).toBeNull();
    expect(OfficialAccountsSchema.parse({ profile: OFFICIAL_ACCOUNTS_PROFILE, founder: null, accounts: [] }).accounts).toEqual([]);
  });

  it("names the founder only as the one official account holding the founder role", () => {
    // Named, but not listed; listed under another ID; listed as merely verified; listed twice.
    expect(refused({ ...answer, accounts: [partnerRow] })).toBe(true);
    expect(refused({ ...answer, founder: { user_id: PARTNER } })).toBe(true);
    expect(refused({ ...answer, accounts: [{ ...founderRow, tier: "verified" }, partnerRow] })).toBe(true);
    expect(refused({ ...answer, accounts: [founderRow, { ...partnerRow, tier: "official", role: "founder" }] })).toBe(true);
    // Not named, yet an account carries the role.
    expect(refused({ ...answer, founder: null })).toBe(true);
    // Every answer that parses satisfies the invariant.
    for (const candidate of [answer, { ...answer, founder: null, accounts: [partnerRow] }]) {
      const parsed = OfficialAccountsSchema.parse(candidate);
      const founders = parsed.accounts.filter(account => account.role === "founder");
      expect(founders.length).toBe(parsed.founder === null ? 0 : 1);
      if (parsed.founder) expect(founders[0]).toMatchObject({ user_id: parsed.founder.user_id, tier: "official" });
    }
  });

  it("refuses any other profile before reading anything else", () => {
    for (const profile of ["atum.official-accounts/2", "atum.app-catalog/1", "", undefined])
      expect(refused({ ...answer, profile })).toBe(true);
  });

  it("strips unknown optional fields at every level, as a later revision will add some", () => {
    const parsed = OfficialAccountsSchema.parse({
      ...answer, next: true,
      founder: { user_id: FOUNDER, updates_room_id: "!updates:atumplatform.com" },
      accounts: [{ ...founderRow, badge: "gold" }, partnerRow],
    });
    expect(parsed).toEqual(answer);
  });

  it("carries optional roster presentation beside the unchanged identity/trust fields", () => {
    const roster = { roster_default: true, roster_order: 0, roster_state: "available" };
    const parsed = OfficialAccountsSchema.parse({ ...answer, accounts: [{ ...founderRow, ...roster }, partnerRow] });
    expect(parsed.accounts[0]).toMatchObject({ ...founderRow, ...roster });
    expect(parsed.founder).toEqual({ user_id: FOUNDER });
    // Absent stays absent: the legacy answer is not rewritten.
    expect(OfficialAccountsSchema.parse(answer).accounts[0]).not.toHaveProperty("roster_default");
    for (const roster_state of ["available", "coming_soon"] as const)
      expect(OfficialAccountsSchema.safeParse({ ...answer, accounts: [{ ...founderRow, roster_state }, partnerRow] }).success).toBe(true);
    for (const roster_state of ["hidden", "Coming_Soon", "", true, 1])
      expect(refused({ ...answer, accounts: [{ ...founderRow, roster_state }, partnerRow] })).toBe(true);
    for (const roster_order of [-1, 1.5, 2147483648, "1"])
      expect(refused({ ...answer, accounts: [{ ...founderRow, roster_order }, partnerRow] })).toBe(true);
    // The Founder wrapper itself keeps only its user ID; a presentation field there strips.
    expect(OfficialAccountsSchema.parse({ ...answer, founder: { user_id: FOUNDER, roster_default: true } }).founder)
      .toEqual({ user_id: FOUNDER });
  });

  it("refuses unknown values in known fields rather than guessing at trust", () => {
    for (const row of [{ ...partnerRow, tier: "unverified" }, { ...partnerRow, tier: "partner" }, { ...partnerRow, role: "support" },
      { ...partnerRow, role: "" }, { user_id: PARTNER, tier: "verified", handle: null }, { user_id: PARTNER, tier: "verified", role: null }])
      expect(refused({ ...answer, accounts: [founderRow, row] })).toBe(true);
    expect(VerificationTierSchema.options).toEqual(["official", "verified"]);
  });

  it("lists an account once and at most the bound", () => {
    expect(refused({ ...answer, accounts: [founderRow, partnerRow, partnerRow] })).toBe(true);
    const rows = (count: number) => Array.from({ length: count }, (_, index) =>
      ({ user_id: `@user-${index.toString(16).padStart(32, "0")}:atumplatform.com`, tier: "verified", role: null, handle: null }));
    expect(OfficialAccountsSchema.parse({ ...answer, founder: null, accounts: rows(OFFICIAL_ACCOUNTS_MAX) }).accounts)
      .toHaveLength(OFFICIAL_ACCOUNTS_MAX);
    expect(refused({ ...answer, founder: null, accounts: rows(OFFICIAL_ACCOUNTS_MAX + 1) })).toBe(true);
  });

  it("accepts Matrix IDs only in the grammar MAS and the platform record", () => {
    for (const id of [FOUNDER, "@minh:atumplatform.com", "@a.b_c=d/e-f:example.com:8448"])
      expect(OfficialAccountsSchema.safeParse({ ...answer, founder: null, accounts: [{ ...partnerRow, user_id: id }] }).success).toBe(true);
    for (const id of ["user-0:atumplatform.com", "@user", "@User:atumplatform.com", "@user:atum platform.com", "@:atumplatform.com",
      `@${"a".repeat(256)}:atumplatform.com`, "@user:atumplatform.com:123456", "@user:atumplatform.com\n"])
      expect(refused({ ...answer, founder: null, accounts: [{ ...partnerRow, user_id: id }] })).toBe(true);
    expect(refused({ ...answer, founder: { user_id: "founder" } })).toBe(true);
  });

  it("carries a handle only in the alias directory's grammar", () => {
    for (const handle of ["founder", "abc", "a".repeat(32), "the_support_9"])
      expect(OfficialAccountsSchema.safeParse({ ...answer, accounts: [{ ...founderRow, handle }, partnerRow] }).success).toBe(true);
    for (const handle of ["ab", "a".repeat(33), "Founder", "1founder", "found-er", "@founder", "founder.x", ""])
      expect(refused({ ...answer, accounts: [{ ...founderRow, handle }, partnerRow] })).toBe(true);
  });
});
