import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { z } from "zod";
import { CompanyAIViewSchema } from "../src/company-ai.js";
import {
  COMPANY_FUNDING_PROFILE,
  MICRO_PROTONS_PER_PROTON,
  CompanyAIGatewayGrantSchema,
  CompanyFundingPolicyV2Schema,
  CompanyFundingCheckRequestV2Schema,
  CompanyFundingCheckResponseV2Schema,
  CompanyFundingErrorSchema,
  CompanyFundingReservationV2Schema,
  CompanyFundingReserveRequestV2Schema,
  CompanyFundingReserveReplayVectorSchema,
  companyFundingReserveReplayOutcome,
  CompanyFundingSettlementAccountingV2Schema,
  CompanyFundingSettleRequestV2Schema,
  CompanyFundingSettlementV2Schema,
  CompanyProtonOrderCreateRequestV2Schema,
  CompanyProtonOrderV2Schema,
  CompanyProtonPackCatalogV2Schema,
  CompanyWalletV2Schema,
} from "../src/company-funding.js";

const root = new URL("../../../spec/company-funding/v2/", import.meta.url);
const cloud112Root = new URL("../../../spec/cloud-execution/v1.12/", import.meta.url);
const companyAIRoot = new URL("../../../spec/company-ai/v1/", import.meta.url);
const rawFixture = (name: string): Buffer => readFileSync(new URL(`fixtures/${name}`, root));
const fixture = (name: string): unknown => JSON.parse(rawFixture(name).toString("utf8"));
const contract = JSON.parse(readFileSync(new URL("contract.json", root), "utf8")) as {
  fixtures: Array<{ file: string; message: string; expect: "accept" | "reject" }>;
};
const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
  "wallet.response": CompanyWalletV2Schema,
  "funding-error.response": CompanyFundingErrorSchema,
  "policy.document": CompanyFundingPolicyV2Schema,
  "packs.response": CompanyProtonPackCatalogV2Schema,
  "order-create.request": CompanyProtonOrderCreateRequestV2Schema,
  "order.response": CompanyProtonOrderV2Schema,
  "reserve.request": CompanyFundingReserveRequestV2Schema,
  "reserve-replay.vectors": z.object({ vectors: z.array(CompanyFundingReserveReplayVectorSchema) }).strict(),
  "check.request": CompanyFundingCheckRequestV2Schema,
  "reservation.response": CompanyFundingReservationV2Schema,
  "settle.request": CompanyFundingSettleRequestV2Schema,
  "settle.response": CompanyFundingSettlementV2Schema,
  "settlement.accounting": CompanyFundingSettlementAccountingV2Schema,
  "gateway-grant.response": CompanyAIGatewayGrantSchema,
};

interface DataSchema { ref?: string; anyOf?: DataSchema[]; const?: unknown; enum?: unknown[]; type?: string;
  required?: Record<string, DataSchema>; optional?: Record<string, DataSchema>; additional?: boolean;
  items?: DataSchema; prefixItems?: DataSchema[]; min?: number; max?: number; pattern?: string; }
const same = (left: unknown, right: unknown) => JSON.stringify(left) === JSON.stringify(right);
function acceptsContractSchema(schema: DataSchema, value: unknown, types: Record<string, DataSchema>): boolean {
  if (schema.ref) return acceptsContractSchema(types[schema.ref]!, value, types);
  if (schema.anyOf) return schema.anyOf.some(option => acceptsContractSchema(option, value, types));
  if (Object.hasOwn(schema, "const")) return same(value, schema.const);
  if (schema.enum) return schema.enum.some(option => same(value, option));
  if (schema.type === "string") return typeof value === "string"
    && value.length >= (schema.min ?? 0) && (schema.max === undefined || value.length <= schema.max)
    && (schema.pattern === undefined || new RegExp(`^(?:${schema.pattern})$`, "u").test(value));
  if (schema.type === "integer") return typeof value === "number" && Number.isSafeInteger(value)
    && value >= (schema.min ?? Number.MIN_SAFE_INTEGER) && value <= (schema.max ?? Number.MAX_SAFE_INTEGER);
  if (schema.type === "boolean") return typeof value === "boolean";
  if (schema.type === "null") return value === null;
  if (schema.type === "array") {
    if (!Array.isArray(value) || value.length < (schema.min ?? 0) || (schema.max !== undefined && value.length > schema.max)) return false;
    if (schema.prefixItems) return value.every((item, index) => schema.prefixItems![index] !== undefined
      && acceptsContractSchema(schema.prefixItems![index]!, item, types));
    return schema.items !== undefined && value.every(item => acceptsContractSchema(schema.items!, item, types));
  }
  if (schema.type === "object") {
    if (value === null || typeof value !== "object" || Array.isArray(value)) return false;
    const object = value as Record<string, unknown>;
    const required = schema.required ?? {}, optional = schema.optional ?? {};
    if (Object.entries(required).some(([key, child]) => !(key in object) || !acceptsContractSchema(child, object[key], types))) return false;
    if (Object.entries(optional).some(([key, child]) => key in object && !acceptsContractSchema(child, object[key], types))) return false;
    return schema.additional === true || Object.keys(object).every(key => key in required || key in optional);
  }
  return false;
}

describe("atum.company-funding/2", () => {
  it("freezes the unit and v2 profile", () => {
    expect(COMPANY_FUNDING_PROFILE).toBe("atum.company-funding/2");
    expect(MICRO_PROTONS_PER_PROTON).toBe(1_000_000);
  });

  it("matches every frozen fixture with strict TypeScript schemas", () => {
    for (const entry of contract.fixtures) {
      const schema = schemas[entry.message];
      expect(schema, entry.message).toBeDefined();
      expect(schema!.safeParse(fixture(entry.file.replace("fixtures/", ""))).success, entry.file)
        .toBe(entry.expect === "accept");
    }
  });

  it("keeps Proton pack whole-unit and bucket identities exact", () => {
    const catalog = CompanyProtonPackCatalogV2Schema.parse(fixture("packs.response.json"));
    for (const pack of catalog.packs) {
      expect(pack.totalMicroProtons).toBe(pack.protons * MICRO_PROTONS_PER_PROTON);
      expect(pack.totalMicroProtons).toBe(pack.paidMicroProtons + pack.promoMicroProtons);
    }
  });

  it("does not accept client-selected payer, company, cash amount, or checkout URL", () => {
    expect(CompanyProtonOrderCreateRequestV2Schema.safeParse(fixture("order-create-authority.request.json")).success).toBe(false);
    expect(CompanyFundingReserveRequestV2Schema.safeParse(fixture("reserve-authority.request.json")).success).toBe(false);
  });

  it("accepts one model-plus-compute hold in every Company AI reservation state", () => {
    const reservation = CompanyFundingReservationV2Schema.parse(fixture("reservation-company-channel.response.json"));
    const model = 20_000_000_000;
    const total = 21_158_978_082;
    for (const state of ["reserved", "revoked", "closed"] as const) {
      const value = { ...reservation, state, modelCeilingMicroProtons: model,
        ceilingMicroProtons: total, chargedMicroProtons: state === "closed" ? model + 1 : null };
      expect(CompanyFundingReservationV2Schema.safeParse(value).success).toBe(true);
      expect(CompanyFundingCheckResponseV2Schema.safeParse(value).success).toBe(true);
      expect(CompanyFundingReservationV2Schema.safeParse({ ...value,
        modelCeilingMicroProtons: total + 1 }).success).toBe(false);
      if (state === "closed") expect(CompanyFundingReservationV2Schema.safeParse({ ...value,
        chargedMicroProtons: total + 1 }).success).toBe(false);
    }
  });

  it("requires exact disjoint legacy-project and company-channel reservation branches", () => {
    const channel = fixture("reservation-company-channel.response.json") as any;
    const legacy = fixture("reservation-legacy-project.response.json") as any;
    expect(CompanyFundingReservationV2Schema.safeParse(channel).success).toBe(true);
    expect(CompanyFundingReservationV2Schema.safeParse(legacy).success).toBe(true);
    expect(CompanyFundingReservationV2Schema.safeParse({ ...channel, projectId: legacy.projectId }).success).toBe(false);
    expect(CompanyFundingReservationV2Schema.safeParse({ ...legacy, channelId: channel.channelId }).success).toBe(false);
  });

  it("keeps the Company AI grant byte-exact across TypeScript and Python", () => {
    const raw = rawFixture("gateway-grant.response.json");
    expect(createHash("sha256").update(raw).digest("hex"))
      .toBe("2800188722f5fb07c7d364e8fd831a5fe90cf305152123d934849c3ec7a80593");
    expect(`${JSON.stringify(JSON.parse(raw.toString("utf8")))}\n`).toBe(raw.toString("utf8"));
    expect(CompanyAIGatewayGrantSchema.safeParse(JSON.parse(raw.toString("utf8"))).success).toBe(true);
  });

  it("keeps Company AI and the old personal gateway grant mutually exclusive", () => {
    const company = fixture("gateway-grant.response.json");
    const personal = fixture("gateway-personal-grant.response.json");
    const legacyPersonalGrant = z.object({
      state: z.literal("active"), owner: z.string().uuid(), agentPrincipal: z.string().uuid(),
      reservationId: z.string().uuid(), funding: z.enum(["trial", "wallet"]),
      aliases: z.tuple([z.literal("default")]), ceilingMicroProtons: z.number().int().positive(),
      expiresAt: z.number().int().nonnegative(), alias: z.literal("default"), model: z.literal("nguyet-thuc"),
      effort: z.enum(["low", "medium", "high"]), policyDigest: z.string().length(64),
      contextBudget: z.number().int().positive(), outputBudget: z.number().int().positive(),
      maxTurnMicroProtons: z.number().int().positive(),
    }).strict();
    expect(CompanyAIGatewayGrantSchema.safeParse(company).success).toBe(true);
    expect(legacyPersonalGrant.safeParse(company).success).toBe(false);
    expect(legacyPersonalGrant.safeParse(personal).success).toBe(true);
    expect(CompanyAIGatewayGrantSchema.safeParse(personal).success).toBe(false);
  });

  it("rejects the real cloud-execution/1.12 managed-lineup grant in both directions", () => {
    const cloudContract = JSON.parse(readFileSync(new URL("contract.json", cloud112Root), "utf8")) as {
      types: Record<string, DataSchema>;
    };
    const personalDispatch = JSON.parse(readFileSync(new URL(
      "fixtures/managed-lineup-default.response.json", cloud112Root), "utf8")) as any;
    const personalGrant = personalDispatch.grants.model;
    const companyGrant = fixture("gateway-grant.response.json");
    expect(acceptsContractSchema(cloudContract.types.managed_lineup_grant!, personalGrant, cloudContract.types)).toBe(true);
    expect(CompanyAIGatewayGrantSchema.safeParse(personalGrant).success).toBe(false);
    expect(acceptsContractSchema(cloudContract.types.managed_lineup_grant!, companyGrant, cloudContract.types)).toBe(false);
    expect(CompanyAIGatewayGrantSchema.safeParse(companyGrant).success).toBe(true);
  });

  it("enforces wallet, reservation and settlement equations with negative fixtures", () => {
    for (const name of [
      "wallet-bad-available.response.json", "reservation-closed-null.response.json",
      "reservation-open-charged.response.json", "reservation-over-ceiling.response.json",
      "settlement-accounting-bad-sum.json", "settlement-accounting-overcharged.json",
    ]) {
      const schema = name.startsWith("wallet") ? CompanyWalletV2Schema
        : name.startsWith("settlement") ? CompanyFundingSettlementAccountingV2Schema
          : CompanyFundingReservationV2Schema;
      expect(schema.safeParse(fixture(name)).success, name).toBe(false);
    }
    expect(CompanyFundingSettlementAccountingV2Schema.safeParse(fixture("settlement-accounting.json")).success).toBe(true);
  });

  it("uses taskId as reserve idempotency and conflicts on changed intent", () => {
    const vectors = (fixture("reserve-replay.vectors.json") as {
      vectors: Array<z.infer<typeof CompanyFundingReserveReplayVectorSchema>>;
    }).vectors;
    for (const vector of vectors) {
      expect(companyFundingReserveReplayOutcome(vector.first, vector.replay), vector.expected).toBe(vector.expected);
    }
  });

  it("keeps member wallet data denied and routes member pause state through CompanyAIView", () => {
    for (const name of ["member-wallet-denied.response.json", "member-packs-denied.response.json", "member-order-denied.response.json"]) {
      const denied = fixture(name);
      expect(CompanyFundingErrorSchema.parse(denied)).toEqual({ schemaVersion: 2, error: { code: "denied" } });
      expect(CompanyWalletV2Schema.safeParse(denied).success).toBe(false);
      expect(CompanyProtonPackCatalogV2Schema.safeParse(denied).success).toBe(false);
      expect(CompanyProtonOrderV2Schema.safeParse(denied).success).toBe(false);
    }
    const aiView = JSON.parse(readFileSync(new URL("fixtures/ai-view.response.json", companyAIRoot), "utf8"));
    expect(CompanyAIViewSchema.parse(aiView)).toMatchObject({ enabled: true, state: "ready" });
  });

  it("freezes check as authority-revalidated reservation/error output", () => {
    expect(CompanyFundingCheckRequestV2Schema.safeParse(fixture("check.request.json")).success).toBe(true);
    for (const name of ["check-revoked.response.json", "check-closed.response.json", "check-exhausted.response.json"]) {
      expect(CompanyFundingCheckResponseV2Schema.safeParse(fixture(name)).success, name).toBe(true);
    }
  });
});
