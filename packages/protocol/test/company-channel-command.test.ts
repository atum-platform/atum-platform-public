import { readFileSync } from "node:fs";
import { expect, test } from "vitest";
import { CompanyChannelCommand15RequestSchema, CompanyChannelCommand15ResponseSchema, CompanyChannelCommand14RequestSchema } from "../src/company-workspace.js";
const pack = new URL("../../../spec/company-channel-command/v1.1/", import.meta.url);
const read = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const contract = read("contract.json");
for (const fixture of contract.fixtures) test(fixture.file, () => {
  const schema = fixture.message === "response" ? CompanyChannelCommand15ResponseSchema : CompanyChannelCommand15RequestSchema;
  expect(schema.safeParse(read(fixture.file)).success).toBe(fixture.expect === "accept");
});
test("frozen 1.4 create rejects initial members", () => {
  expect(CompanyChannelCommand14RequestSchema.safeParse(read("fixtures/create-public.request.json")).success).toBe(false);
});
