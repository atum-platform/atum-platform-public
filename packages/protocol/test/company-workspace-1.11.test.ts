import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORKSPACE_111_PROFILE,
  COMPANY_WORKSPACE_111_WIRE_VALUE,
  CompanyErrorSchema,
  CompanyLeaveError111Schema,
  CompanyLeaveResponseSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.11/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };

describe("company-workspace/1.11 funded-wallet leave refusal", () => {
  it("exports the leave-only wire amendment", () => {
    expect(COMPANY_WORKSPACE_111_PROFILE).toBe("atum.company-workspace/1.11");
    expect(COMPANY_WORKSPACE_111_WIRE_VALUE).toBe("1.11");
  });

  it("parses every frozen leave-error fixture and refuses every reject fixture", () => {
    for (const fixture of contract.fixtures.filter(item => item.message === "leave.error.response"))
      expect(CompanyLeaveError111Schema.safeParse(read(fixture.file)).success, fixture.file)
        .toBe(fixture.expect === "accept");
  });

  it("keeps the 1.1 success body and predecessor error enum unchanged", () => {
    const success = JSON.parse(readFileSync(new URL("../../../spec/company-workspace/v1.1/fixtures/leave.response.json", import.meta.url), "utf8"));
    const named = read("fixtures/error-wallet-not-empty.response.json");
    expect(CompanyLeaveResponseSchema.safeParse(success).success).toBe(true);
    expect(CompanyErrorSchema.safeParse(named).success).toBe(false);
    expect(CompanyLeaveError111Schema.safeParse(named).success).toBe(true);
  });
});
