import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORKSPACE_17_SCHEMA_VERSION,
  COMPANY_WORKSPACE_17_WIRE_VALUE,
  CompanyAvatarSet17RequestSchema,
  CompanyAvatarSet17ResponseSchema,
} from "../src/company-workspace.js";

const pack = new URL("../../../spec/company-workspace/v1.7/", import.meta.url);
const read = (file: string): unknown => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json") as { fixtures: Array<{ file: string; message?: string; expect: string }> };
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "set-avatar.request": CompanyAvatarSet17RequestSchema,
  "set-avatar.response": CompanyAvatarSet17ResponseSchema,
};

describe("company-workspace/1.7 set_avatar", () => {
  it("exports explicit 1.7/schema 8 constants", () => {
    expect(COMPANY_WORKSPACE_17_WIRE_VALUE).toBe("1.7");
    expect(COMPANY_WORKSPACE_17_SCHEMA_VERSION).toBe(8);
  });

  it("parses accepted fixtures and refuses every reject fixture", () => {
    for (const [message, schema] of Object.entries(schemas)) {
      const fixtures = contract.fixtures.filter(item => item.message === message);
      expect(fixtures.length, message).toBeGreaterThan(0);
      for (const fixture of fixtures)
        expect(schema.safeParse(read(fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("keeps authority and uploaded bytes off the native mutation", () => {
    const request = CompanyAvatarSet17RequestSchema.parse(read("fixtures/set-avatar.request.json"));
    expect(Object.keys(request).sort()).toEqual(["avatarUri", "operation", "requestId"]);
    expect(request.avatarUri.startsWith("mxc://")).toBe(true);
    expect(CompanyAvatarSet17RequestSchema.safeParse({ ...request, actor: crypto.randomUUID() }).success).toBe(false);
    expect(CompanyAvatarSet17RequestSchema.safeParse({ ...request, bytes: "iVBORw0KGgo=" }).success).toBe(false);
  });
});
