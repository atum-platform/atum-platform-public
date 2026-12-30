import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  ManagedModelGrantSchema,
  ManagedModelPolicySchema,
  ModelChoiceProviderErrorSchema,
  ModelChoiceProviderSnapshotSchema,
  ModelChoiceWriteSchema,
  ModelDailyCapWriteSchema,
  ModelDestinationChoiceWriteSchema,
  ModelDestinationSnapshotSchema,
  OpenRouterCatalogEvidenceSchema,
  MODEL_CHOICE_DESTINATION_CONTRACT,
  MODEL_CHOICE_POLICY_CONTRACT,
  MODEL_DAILY_CAP,
  modelDailyCapStep,
  type ModelDailyCapEvent,
  type ModelDailyCapState,
} from "../src/model-choice.js";

interface Fixture { file: string; message?: string; machine?: string; expect: "accept" | "reject" }
const root12 = new URL("../../../spec/model-choice/v1.2/", import.meta.url);
const root13 = new URL("../../../spec/model-choice/v1.3/", import.meta.url);
const load = (root: URL, file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8"));
const contract12 = load(root12, "contract.json") as { contract_id: string; version: string; pack_files: string[]; fixtures: Fixture[] };
const contract13 = load(root13, "contract.json") as {
  contract_id: string; version: string; pack_files: string[]; fixtures: Fixture[];
  parameters: { default_daily_protons: number; unlimited_daily_protons: number; warning_percent: number; day_boundary_timezone: string; counted_spend: string };
};

const existingSchemas = {
  "policy.map": ManagedModelPolicySchema,
  "catalog.evidence": OpenRouterCatalogEvidenceSchema,
  "provider.snapshot": ModelChoiceProviderSnapshotSchema,
  "choice.write.request": ModelChoiceWriteSchema,
  "managed.grant": ManagedModelGrantSchema,
  "provider.error": ModelChoiceProviderErrorSchema,
} as const;
const destinationSchemas = {
  "destination.choice.write": ModelDestinationChoiceWriteSchema,
  "daily-cap.write": ModelDailyCapWriteSchema,
  "destination.snapshot": ModelDestinationSnapshotSchema,
} as const;

function canonical(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value !== null && typeof value === "object") {
    return `{${Object.entries(value as Record<string, unknown>).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0)
      .map(([key, child]) => `${JSON.stringify(key)}:${canonical(child)}`).join(",")}}`;
  }
  return JSON.stringify(value);
}

describe("model-choice/1.2 LU-R1 policy", () => {
  it("names the immutable policy pack and its approved two-row map", () => {
    expect(`${contract12.contract_id}/${contract12.version}`).toBe(MODEL_CHOICE_POLICY_CONTRACT);
    const policy = ManagedModelPolicySchema.parse(load(root12, "fixtures/policy-map.json"));
    expect(policy.defaultModel).toBe("nguyet-thuc");
    expect(policy.models.map(model => model.alias)).toEqual(["nguyet-thuc", "nhat-thuc"]);
    expect(policy.models.find(model => model.alias === "nhat-thuc")).toMatchObject({
      providerModel: "openai/gpt-6.1-sol", contextBudget: 120_000, outputBudget: 16_384,
      defaultEffort: "medium", maxTurnMicroProtons: 19_626_624_000,
    });
  });

  for (const fixture of contract12.fixtures.filter(fixture => fixture.message && fixture.message in existingSchemas)) {
    it(fixture.file, () => {
      const schema = existingSchemas[fixture.message as keyof typeof existingSchemas];
      expect(schema.safeParse(load(root12, fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }

  it("uses one policy digest throughout every provider fixture", () => {
    const policy = load(root12, "fixtures/policy-map.json");
    const digest = createHash("sha256").update(canonical(policy), "utf8").digest("hex");
    expect(digest).toBe("489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0");
    for (const name of ["provider-default.response.json", "provider-saved.response.json", "provider-unavailable.response.json"]) {
      const snapshot = ModelChoiceProviderSnapshotSchema.parse(load(root12, `fixtures/${name}`));
      expect(snapshot.policyDigest).toBe(digest);
      expect(snapshot.grant.policyDigest).toBe(digest);
    }
  });
});

describe("model-choice/1.3 destination and cap", () => {
  it("carries every 1.2 fixture byte for byte", () => {
    expect(`${contract13.contract_id}/${contract13.version}`).toBe(MODEL_CHOICE_DESTINATION_CONTRACT);
    for (const file of contract12.pack_files.filter(name => name.startsWith("fixtures/"))) {
      expect(readFileSync(new URL(file, root13)).equals(readFileSync(new URL(file, root12))), file).toBe(true);
    }
  });

  for (const fixture of contract13.fixtures.filter(fixture => fixture.message && fixture.message in destinationSchemas)) {
    it(fixture.file, () => {
      const schema = destinationSchemas[fixture.message as keyof typeof destinationSchemas];
      expect(schema.safeParse(load(root13, fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }

  for (const fixture of contract13.fixtures.filter(fixture => fixture.machine === "daily_cap")) {
    it(fixture.file, () => {
      const value = load(root13, fixture.file) as { steps: Array<{ from: ModelDailyCapState; to: ModelDailyCapState; event: ModelDailyCapEvent }> };
      let valid = true;
      for (const step of value.steps) {
        if (modelDailyCapStep(step.from, step.event) !== step.to) { valid = false; break; }
      }
      expect(valid).toBe(fixture.expect === "accept");
    });
  }

  it("uses unlimited for a never-set cap while preserving the cap contract", () => {
    expect(MODEL_DAILY_CAP).toEqual({
      defaultProtons: MODEL_DAILY_CAP.unlimitedProtons,
      unlimitedProtons: contract13.parameters.unlimited_daily_protons,
      warningPercent: contract13.parameters.warning_percent,
      timeZone: contract13.parameters.day_boundary_timezone,
      counts: contract13.parameters.counted_spend,
    });
  });

  it("derives spend state from the configured cap", () => {
    const value = load(root13, "fixtures/destination.snapshot.json");
    value.dailyCap.dailyProtons = MODEL_DAILY_CAP.defaultProtons;
    value.spend = { day: "2026-10-18", usedProtons: 250_000, state: "normal", notice: "none" };
    expect(ModelDestinationSnapshotSchema.safeParse(value).success).toBe(true);

    value.spend = { day: "2026-10-18", usedProtons: 250_000, state: "exhausted", notice: "exhausted" };
    expect(ModelDestinationSnapshotSchema.safeParse(value).success).toBe(false);

    value.dailyCap.dailyProtons = 200_000;
    value.spend = { day: "2026-10-18", usedProtons: 159_999, state: "normal", notice: "none" };
    expect(ModelDestinationSnapshotSchema.safeParse(value).success).toBe(true);

    value.spend = { day: "2026-10-18", usedProtons: 160_000, state: "warning", notice: "eighty_percent" };
    expect(ModelDestinationSnapshotSchema.safeParse(value).success).toBe(true);

    value.spend = { day: "2026-10-18", usedProtons: 200_000, state: "warning", notice: "eighty_percent" };
    expect(ModelDestinationSnapshotSchema.safeParse(value).success).toBe(false);
  });

  it("rejects two different choices for the same destination", () => {
    const value = load(root13, "fixtures/destination.snapshot.json");
    value.choices[1] = {
      destination: "cloud", source: "atum", model: "nhat-thuc", effort: "medium",
    };
    const result = ModelDestinationSnapshotSchema.safeParse(value);
    expect(result.success).toBe(false);
    if (!result.success) {
      expect(result.error.issues.some(issue => issue.message === "duplicate_destination")).toBe(true);
    }
  });
});
