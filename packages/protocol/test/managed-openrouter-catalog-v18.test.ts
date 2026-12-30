import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { ManagedModelPolicySchema, ModelChoiceProviderSnapshotSchema } from "../src/model-choice.js";
import { MANAGED_OPENROUTER_CATALOG_18, ManagedOpenRouterCatalog18Schema, ModelChoiceCatalogSnapshot18Schema } from "../src/managed-openrouter-catalog-v18.js";
const load = (name: string) => JSON.parse(readFileSync(new URL(`../../../spec/model-choice/v1.8/fixtures/${name}`, import.meta.url), "utf8"));
describe("managed OpenRouter catalog 1.8", () => {
  it("round trips declared catalog with the policy and exact marked-up rates", () => {
    expect(ManagedOpenRouterCatalog18Schema.parse(load("shelf-catalog.json"))).toEqual(MANAGED_OPENROUTER_CATALOG_18);
    const policy = ManagedModelPolicySchema.parse(load("shelf-policy.json"));
    expect(load("live-policy.json").policyVersion).toBe("2026-11-10.1");
    expect(MANAGED_OPENROUTER_CATALOG_18.policyDigest).not.toBe(MANAGED_OPENROUTER_CATALOG_18.shelfPolicyDigest);
    for (const row of MANAGED_OPENROUTER_CATALOG_18.models) {
      const model = policy.models.find(m => m.alias === row.alias)!;
      expect(Number(row.inputProtonsPerMtok)).toBeCloseTo(Number(model.inputUsdPerMtok) * 40500, 8);
      expect(Number(row.outputProtonsPerMtok)).toBeCloseTo(Number(model.outputUsdPerMtok) * 40500, 8);
      expect(row.source).toBe("atum");
    }
  });
  it("round trips the negotiated envelope; denies stale policy and secret fields", () => {
    const snapshot = load("shelf-snapshot.json");
    expect(ModelChoiceCatalogSnapshot18Schema.parse(snapshot)).toEqual(snapshot);
    expect(snapshot.snapshot.models.map((m: {alias: string}) => m.alias)).toEqual(["nguyet-thuc", "nhat-thuc"]);
    expect(snapshot.catalog.models).toHaveLength(12);
    expect(ModelChoiceProviderSnapshotSchema.parse(snapshot.snapshot)).toEqual(snapshot.snapshot);
    snapshot.snapshot.policyDigest = "a".repeat(64);
    snapshot.snapshot.grant.policyDigest = snapshot.snapshot.policyDigest;
    expect(ModelChoiceCatalogSnapshot18Schema.safeParse(snapshot).success).toBe(false);
    expect(ManagedOpenRouterCatalog18Schema.safeParse({ ...MANAGED_OPENROUTER_CATALOG_18, apiKey: "forbidden" }).success).toBe(false);
  });
});
