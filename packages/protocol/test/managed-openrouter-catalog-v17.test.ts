import { describe, expect, it } from "vitest";
import { readFileSync } from "node:fs";
import { ManagedModelPolicySchema, ModelChoiceProviderSnapshotSchema } from "../src/model-choice.js";
import { MANAGED_OPENROUTER_CATALOG_17, ManagedOpenRouterCatalog17Schema, ModelChoiceCatalogSnapshot17Schema } from "../src/managed-openrouter-catalog-v17.js";
const load = (name: string) => JSON.parse(readFileSync(new URL(`../../../spec/model-choice/v1.7/fixtures/${name}`, import.meta.url), "utf8"));
describe("managed OpenRouter catalog 1.7", () => {
  it("round trips declared catalog with the policy and exact marked-up rates", () => {
    expect(ManagedOpenRouterCatalog17Schema.parse(load("shelf-catalog.json"))).toEqual(MANAGED_OPENROUTER_CATALOG_17);
    const policy = ManagedModelPolicySchema.parse(load("shelf-policy.json"));
    expect(load("live-policy.json").policyVersion).toBe("2026-10-31.1");
    expect(MANAGED_OPENROUTER_CATALOG_17.policyDigest).not.toBe(MANAGED_OPENROUTER_CATALOG_17.shelfPolicyDigest);
    for (const row of MANAGED_OPENROUTER_CATALOG_17.models) {
      const model = policy.models.find(m => m.alias === row.alias)!;
      expect(Number(row.inputProtonsPerMtok)).toBeCloseTo(Number(model.inputUsdPerMtok) * 40500, 8);
      expect(Number(row.outputProtonsPerMtok)).toBeCloseTo(Number(model.outputUsdPerMtok) * 40500, 8);
      expect(row.source).toBe("atum");
    }
  });
  it("round trips the negotiated envelope; denies stale policy and secret fields", () => {
    const snapshot = load("shelf-snapshot.json");
    expect(ModelChoiceCatalogSnapshot17Schema.parse(snapshot)).toEqual(snapshot);
    expect(snapshot.snapshot.models.map((m: {alias: string}) => m.alias)).toEqual(["nguyet-thuc", "nhat-thuc"]);
    expect(snapshot.catalog.models).toHaveLength(12);
    expect(ModelChoiceProviderSnapshotSchema.parse(snapshot.snapshot)).toEqual(snapshot.snapshot);
    snapshot.snapshot.policyDigest = "a".repeat(64);
    snapshot.snapshot.grant.policyDigest = snapshot.snapshot.policyDigest;
    expect(ModelChoiceCatalogSnapshot17Schema.safeParse(snapshot).success).toBe(false);
    expect(ManagedOpenRouterCatalog17Schema.safeParse({ ...MANAGED_OPENROUTER_CATALOG_17, apiKey: "forbidden" }).success).toBe(false);
  });
});
