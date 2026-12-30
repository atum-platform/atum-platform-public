import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORKSPACE_WIRE_HEADER, COMPANY_WORKSPACE_WIRE_VALUE,
  CompanyChannelDirectorySchema, CompanyChannelSnapshotSchema, CompanyErrorSchema,
  CompanyInviteRequestSchema, CompanyLeaveRequestSchema, CompanyLeaveResponseSchema,
  CompanyListResponseSchema, CompanyProjectMemberRequestSchema, CompanyRemovalResponseSchema,
  CompanyRemoveMemberRequestSchema, CompanySnapshotResponseSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.1/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemaFor: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "invite.request": CompanyInviteRequestSchema,
  "remove-member.request": CompanyRemoveMemberRequestSchema,
  "leave.request": CompanyLeaveRequestSchema,
  "project-member.request": CompanyProjectMemberRequestSchema,
  "list.response": CompanyListResponseSchema,
  "snapshot.response": CompanySnapshotResponseSchema,
  "removal.response": CompanyRemovalResponseSchema,
  "leave.response": CompanyLeaveResponseSchema,
  "channel.snapshot": CompanyChannelSnapshotSchema,
  "channel-directory.response": CompanyChannelDirectorySchema,
  "error.response": CompanyErrorSchema,
};
const fixtures = (message: string, expect: string) =>
  contract.fixtures.filter(item => item.message === message && item.expect === expect)
    .map(item => ({ file: item.file, body: read(item.file) }));

const hasPrincipal = (value: unknown, key = ""): boolean => {
  if (Array.isArray(value)) return value.some(item => hasPrincipal(item));
  if (value !== null && typeof value === "object")
    return Object.entries(value).some(([name, item]) => /principal/iu.test(name) || hasPrincipal(item, name));
  return false;
};

describe("company-workspace/1.1 wire", () => {
  it("the selector names one header and one value", () => {
    expect(COMPANY_WORKSPACE_WIRE_HEADER).toBe("Atum-Company-Wire");
    expect(COMPANY_WORKSPACE_WIRE_VALUE).toBe("1.1");
    expect(CompanyInviteRequestSchema.parse({ requestId: "1b190000-0000-4000-8000-000000000003",
      memberHandle: "@Lan_Nguyen", role: "member" }).memberHandle).toBe("@Lan_Nguyen");
    expect(CompanyInviteRequestSchema.safeParse({ requestId: "1b190000-0000-4000-8000-000000000003",
      memberPrincipal: "1b190000-0000-4000-8000-0000000000a2", role: "member" }).success).toBe(false);
  });

  it("every accepted fixture parses and every rejected fixture is refused", () => {
    for (const [message, schema] of Object.entries(schemaFor)) {
      const accepted = fixtures(message, "accept");
      const rejected = fixtures(message, "reject");
      expect(accepted.length + rejected.length, message).toBeGreaterThan(0);
      for (const { file, body } of accepted) expect(schema.safeParse(body).success, file).toBe(true);
      for (const { file, body } of rejected) expect(schema.safeParse(body).success, file).toBe(false);
    }
  });

  it("no accepted 1.1 answer carries a principal under any key", () => {
    for (const message of ["list.response", "snapshot.response", "removal.response", "leave.response",
      "channel.snapshot", "channel-directory.response"])
      for (const { file, body } of fixtures(message, "accept"))
        expect(hasPrincipal(body), file).toBe(false);
  });

  it("the v1 shapes are not 1.1 shapes", () => {
    expect(CompanyListResponseSchema.safeParse(fixtures("v1.list.response", "accept")[0]!.body).success).toBe(false);
    expect(CompanySnapshotResponseSchema.safeParse(fixtures("v1.snapshot.response", "accept")[0]!.body).success).toBe(false);
    expect(CompanyRemovalResponseSchema.safeParse(fixtures("v1.removal.response", "accept")[0]!.body).success).toBe(false);
    expect(CompanyInviteRequestSchema.safeParse(fixtures("v1.invite.request", "accept")[0]!.body).success).toBe(false);
    expect(CompanyLeaveResponseSchema.safeParse({ schemaVersion: 2, companyId: "1b190000-0000-4000-8000-000000000001",
      state: "active", retired: false, authorityGeneration: 1 }).success).toBe(false);
  });
});
