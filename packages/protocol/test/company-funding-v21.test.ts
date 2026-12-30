import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_FUNDING_PROFILE_V21,
  COMPANY_MEMBER_FUND_MAX_PROTONS,
  CompanyFundingErrorSchema,
  CompanyFundingErrorV21Schema,
  CompanyMemberFundRequestV21Schema,
  CompanyMemberFundV21Schema,
  CompanyWalletV2Schema,
} from "../src/company-funding.js";

const root = new URL("../../../spec/company-funding/v2.1/", import.meta.url);
const v2Root = new URL("../../../spec/company-funding/v2/", import.meta.url);
const read = (name: string, at = root): unknown =>
  JSON.parse(readFileSync(new URL(`fixtures/${name}`, at), "utf8"));
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  base: { sha256: string };
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject" }>;
};
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "fund.request": CompanyMemberFundRequestV21Schema,
  "fund.response": CompanyMemberFundV21Schema,
  "funding-error.response": CompanyFundingErrorV21Schema,
};

describe("atum.company-funding/2.1", () => {
  it("names /2's pin as its base and leaves /2 parsing unchanged", () => {
    expect(COMPANY_FUNDING_PROFILE_V21).toBe("atum.company-funding/2.1");
    expect(readFileSync(new URL("PINNED-SHA256", v2Root), "utf8").trim()).toBe(contract.base.sha256);
    expect(CompanyFundingErrorSchema.safeParse(read("fund-insufficient.response.json")).success).toBe(false);
    expect(CompanyFundingErrorV21Schema.safeParse(read("member-wallet-denied.response.json", v2Root)).success).toBe(true);
  });

  it("matches every accepted and rejected 2.1 fixture with the runtime schemas", () => {
    for (const entry of contract.fixtures) {
      const schema = schemas[entry.message];
      expect(schema, entry.message).toBeDefined();
      expect(schema!.safeParse(read(entry.file.replace("fixtures/", ""))).success, entry.file)
        .toBe(entry.expect === "accept");
    }
  });

  it("takes whole Protons only, within the per-transfer bound, and no bucket or payer", () => {
    const request = CompanyMemberFundRequestV21Schema.parse(read("fund.request.json"));
    for (const protons of [0, -1, 1.5, COMPANY_MEMBER_FUND_MAX_PROTONS + 1])
      expect(CompanyMemberFundRequestV21Schema.safeParse({ ...request, protons }).success, String(protons)).toBe(false);
    expect(CompanyMemberFundRequestV21Schema.safeParse({ ...request, protons: COMPANY_MEMBER_FUND_MAX_PROTONS }).success)
      .toBe(true);
    for (const extra of [{ companyId: request.requestId }, { fromPromo: true }, { payer: "company" }])
      expect(CompanyMemberFundRequestV21Schema.safeParse({ ...request, ...extra }).success).toBe(false);
  });

  it("ties the split to the amount and the wallet to the funded company", () => {
    const fund = CompanyMemberFundV21Schema.parse(read("fund.response.json"));
    expect(fund.fromPromoMicroProtons + fund.fromPaidMicroProtons).toBe(fund.amountMicroProtons);
    expect(CompanyWalletV2Schema.parse(fund.wallet).companyId).toBe(fund.companyId);
    expect(CompanyMemberFundV21Schema.safeParse({ ...fund, amountMicroProtons: fund.amountMicroProtons + 1 }).success)
      .toBe(false);
    expect(CompanyMemberFundV21Schema.safeParse({
      ...fund, wallet: { ...fund.wallet, companyId: fund.requestId },
    }).success).toBe(false);
  });
});
