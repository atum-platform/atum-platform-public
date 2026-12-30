import { describe, it, expect } from "vitest";
import { readFileSync } from "node:fs";
import {
  CompanyBotProfileViewSchema,
  CompanyBotProfileWriteRequestSchema,
  CompanyBotHandleWriteRequestSchema,
  CompanyBotHandleWriteResponseSchema,
  CompanyBotHandleCheckResponseSchema,
  CompanyBotDefinitionReadRequestSchema,
  CompanyBotDefinitionReadResponseSchema,
  CompanyBotReconcileRequestSchema,
  CompanyBotReconcileResponseSchema,
  CompanyBotErrorResponseSchema,
  CompanyWorkspaceCreate112RequestSchema,
  CompanyWorkspaceCreateBotResultSchema,
} from "../src/company-bot-profile.js";

const readFixture = (packPath: string, file: string) =>
  JSON.parse(readFileSync(new URL(`../../../spec/${packPath}/${file}`, import.meta.url), "utf8"));

const BOT_SCHEMAS = {
  "profile.view.response": CompanyBotProfileViewSchema,
  "profile.write.request": CompanyBotProfileWriteRequestSchema,
  "handle.write.request": CompanyBotHandleWriteRequestSchema,
  "handle.write.response": CompanyBotHandleWriteResponseSchema,
  "handle.check.response": CompanyBotHandleCheckResponseSchema,
  "definition.read.request": CompanyBotDefinitionReadRequestSchema,
  "definition.read.response": CompanyBotDefinitionReadResponseSchema,
  "reconcile.request": CompanyBotReconcileRequestSchema,
  "reconcile.response": CompanyBotReconcileResponseSchema,
  "error.response": CompanyBotErrorResponseSchema,
} as const;

describe("atum.company-bot-profile/1 contract conformance", () => {
  it("matches every accept and reject fixture in spec/company-bot-profile/v1", () => {
    const contract = readFixture("company-bot-profile/v1", "contract.json") as {
      fixtures: Array<{ file: string; message: keyof typeof BOT_SCHEMAS; expect: "accept" | "reject" }>;
    };
    expect(contract.fixtures.length).toBeGreaterThanOrEqual(15);
    for (const fixture of contract.fixtures) {
      const schema = BOT_SCHEMAS[fixture.message];
      const payload = readFixture("company-bot-profile/v1", fixture.file);
      expect(schema.safeParse(payload).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("rejects empty writes, oversized soul, and HTTPS avatars", () => {
    const base = {
      schemaVersion: 1 as const,
      requestId: "11111111-1111-4111-8111-111111111111",
      expectedProfileRevision: 1,
    };
    expect(CompanyBotProfileWriteRequestSchema.safeParse(base).success).toBe(false);
    expect(CompanyBotProfileWriteRequestSchema.safeParse({
      ...base,
      avatarMxc: null,
    }).success).toBe(true);
    expect(CompanyBotProfileWriteRequestSchema.safeParse({
      ...base,
      avatarMxc: "https://cdn.example/bot.png",
    }).success).toBe(false);
    expect(CompanyBotProfileWriteRequestSchema.safeParse({
      ...base,
      displayName: "A".repeat(41),
    }).success).toBe(false);
    expect(CompanyBotProfileWriteRequestSchema.safeParse({
      ...base,
      definition: {
        schema_version: 1,
        soul: "x".repeat(65537),
        model_alias: "openai/gpt-6-luna",
        reasoning: null,
        skills: [],
      },
    }).success).toBe(false);
  });

  it("matches every create.request and bot result fixture in spec/company-workspace/v1.12", () => {
    const contract = readFixture("company-workspace/v1.12", "contract.json") as {
      fixtures: Array<{ file: string; message: "create.request" | "create.response"; expect: "accept" | "reject" }>;
    };
    for (const fixture of contract.fixtures) {
      const payload = readFixture("company-workspace/v1.12", fixture.file) as Record<string, unknown>;
      if (fixture.message === "create.request") {
        expect(CompanyWorkspaceCreate112RequestSchema.safeParse(payload).success, fixture.file).toBe(
          fixture.expect === "accept",
        );
      } else {
        expect(CompanyWorkspaceCreateBotResultSchema.safeParse(payload.bot).success, fixture.file).toBe(
          fixture.expect === "accept",
        );
      }
    }
  });
});
