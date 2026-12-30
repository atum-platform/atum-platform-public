import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
  AgentModelDefaultSchema, AgentModelsOfferSchema, AnsweredWithSchema,
  ByoGrantDescriptorSchema, EffortVocabularySchema, ModelChoiceEntrySchema,
  ManagedModelGrantSchema, ManagedModelPolicySchema, ManagedMediaPolicySchema, ModelChoiceProviderErrorSchema,
  ModelChoiceProviderSnapshotSchema, ModelChoiceSchema, ModelChoiceWriteSchema, OpenRouterCatalogEvidenceSchema,
  PRODUCT_EFFORTS, parseModelChoice,
} from "../src/model-choice.js";

const pack = new URL("../../../spec/model-choice/v1/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, pack), "utf8"));
const pack11 = new URL("../../../spec/model-choice/v1.1/", import.meta.url);
const load11 = (file: string) => JSON.parse(readFileSync(new URL(file, pack11), "utf8"));
interface Fixture { file: string; message: string; expect: "accept" | "reject" }
const contract = load("contract.json") as { fixtures: Fixture[] };
const contract11 = load11("contract.json") as { fixtures: Fixture[] };
const schemas = {
  "model.choice": ModelChoiceSchema,
  "agent.default": AgentModelDefaultSchema,
  "agent.models": AgentModelsOfferSchema,
  "answer.source": AnsweredWithSchema,
  "byo.grant": ByoGrantDescriptorSchema,
  "choice.put": ModelChoiceEntrySchema,
  "effort.vocabulary": EffortVocabularySchema,
  "policy.map": ManagedModelPolicySchema,
  "catalog.evidence": OpenRouterCatalogEvidenceSchema,
  "provider.snapshot": ModelChoiceProviderSnapshotSchema,
  "choice.write.request": ModelChoiceWriteSchema,
  "managed.grant": ManagedModelGrantSchema,
  "provider.error": ModelChoiceProviderErrorSchema,
};

function canonical(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value !== null && typeof value === "object") {
    return `{${Object.entries(value as Record<string, unknown>).sort(([a], [b]) => a < b ? -1 : a > b ? 1 : 0)
      .map(([key, child]) => `${JSON.stringify(key)}:${canonical(child)}`).join(",")}}`;
  }
  return JSON.stringify(value);
}

describe("model-choice consumer conformance", () => {
  for (const fixture of contract.fixtures) {
    it(`${fixture.expect}: ${fixture.file}`, () => {
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema, `no mirror for ${fixture.message}`).toBeDefined();
      expect(schema.safeParse(load(fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }

  it("normalizes genuine legacy data and preserves explicit v2 source and effort", () => {
    expect(parseModelChoice({ model: "binh-minh" })).toEqual({ v: 2, source: "atum", model: "binh-minh" });
    const input = load("fixtures/choice-agents.json");
    expect(parseModelChoice(input)).toEqual(input);
    expect(() => parseModelChoice(load("fixtures/choice-v2-downgrade.json"))).toThrow();
  });

  it("leaves v2 model readable by installed model-only readers", () => {
    const input = load("fixtures/choice-connection.json");
    const newReader = parseModelChoice(input);
    const oldReader = (content: { model: string }) => content.model;
    expect(oldReader(input)).toBe(newReader.model);
  });

  it("rejects nested secret names before parsing or stripping unknown fields", () => {
    for (const key of ["customToken", "SUPERsecretVALUE", "my_api_key", "AuthorizationHeader", "passwordHint", "prefix\naccessToken"]) {
      const input = load("fixtures/offer-mac.json");
      input.connections[0].models[0].unknown = [{ safe: { [key]: "synthetic-only" } }];
      const result = AgentModelsOfferSchema.safeParse(input);
      expect(result.success).toBe(false);
      if (!result.success) expect(result.error.issues.some((issue) => issue.message === "forbidden_field")).toBe(true);
    }
  });

  it("vocabulary covers every gateway alias without enabling unmeasured Max", () => {
    const vocabulary = EffortVocabularySchema.parse(JSON.parse(readFileSync(new URL("../../../spec/model-choice/v1.7/fixtures/shelf-effort-vocabulary.json", import.meta.url), "utf8")));
    // The portable validator lane already installs pinned PyYAML. Parse real
    // configuration (including anchors), without coupling the service image to
    // repository-only packs or copying a second vocabulary into it.
    const filename = fileURLToPath(new URL("../../../services/gateway/atum-models.yaml", import.meta.url));
    const models = JSON.parse(execFileSync("python3", ["-c", "import json, sys, yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))))", filename], { encoding: "utf8" })) as Record<string, { efforts?: string[]; effort_caps?: Record<string, number>; max_output_tokens: number }>;
    const aliases = Object.keys(models).sort();
    const advertised = vocabulary.families.flatMap((family) => family.aliases).sort();
    expect(advertised).toEqual(aliases);
    expect(new Set(advertised).size).toBe(advertised.length);
    expect(new Set(vocabulary.productLevels)).toEqual(new Set(PRODUCT_EFFORTS));
    for (const family of vocabulary.families) {
      expect(family.mapping.max).toBeNull();
      expect(family.availableEfforts).not.toContain("max");
      expect(family.maxRequiresLiveVerification).toBe(true);
      expect(family.availableEfforts.every((effort) => vocabulary.productLevels.includes(effort))).toBe(true);
      for (const effort of family.availableEfforts) expect(family.mapping[effort]).not.toBeNull();
      for (const alias of family.aliases) {
        const model = models[alias];
        if (!model) throw new Error(`Gateway alias missing: ${alias}`);
        expect(new Set(model.efforts ?? []), alias).toEqual(new Set(family.availableEfforts));
        expect(new Set(Object.keys(model.effort_caps ?? {})), alias).toEqual(new Set(model.efforts ?? []));
        for (const effort of model.efforts ?? []) {
          expect(family.mapping[effort as keyof typeof family.mapping]).toBe(effort);
          const cap = model.effort_caps![effort];
          expect(Number.isSafeInteger(cap)).toBe(true);
          expect(cap).toBeGreaterThan(0);
          expect(cap).toBeLessThanOrEqual(model.max_output_tokens);
        }
      }
    }
  });
});

describe("model-choice provider 1.1 conformance", () => {
  it("carries every v1 fixture byte for byte", () => {
    for (const file of (load("contract.json") as { pack_files: string[] }).pack_files.filter((name) => name.startsWith("fixtures/"))) {
      expect(readFileSync(new URL(file, pack11)).equals(readFileSync(new URL(file, pack))), file).toBe(true);
    }
  });

  for (const fixture of contract11.fixtures) {
    it(`${fixture.expect}: ${fixture.file}`, () => {
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema, `no mirror for ${fixture.message}`).toBeDefined();
      expect(schema.safeParse(load11(fixture.file)).success).toBe(fixture.expect === "accept");
    });
  }

  it("pins the complete map instead of the selected alias", () => {
    const policy = ManagedModelPolicySchema.parse(load11("fixtures/policy-map.json"));
    const digest = createHash("sha256").update(canonical(policy), "utf8").digest("hex");
    expect(digest).toBe("53c77b31c774170dddd8f94561651d786dced5b0d7b743d9fb92d3f68b6d4e03");
    for (const name of ["provider-default.response.json", "provider-saved.response.json", "provider-unavailable.response.json"]) {
      const snapshot = ModelChoiceProviderSnapshotSchema.parse(load11(`fixtures/${name}`));
      expect(snapshot.policyDigest).toBe(digest);
      expect(snapshot.grant.policyDigest).toBe(digest);
    }
  });

  it("keeps every product budget within the captured OpenRouter bound", () => {
    const policy = ManagedModelPolicySchema.parse(load11("fixtures/policy-map.json"));
    const evidence = OpenRouterCatalogEvidenceSchema.parse(load11("fixtures/openrouter-catalog-evidence.json"));
    for (const model of policy.models) {
      const captured = evidence.models.find((row) => row.id === model.providerModel);
      expect(captured, model.alias).toBeDefined();
      expect(model.providerCanonical).toBe(captured!.canonical);
      expect(model.providerContextBudget).toBe(captured!.providerContextBudget);
      expect(model.providerOutputLimit).toBe(captured!.providerOutputLimit);
      expect(model.inputModalities).toEqual(captured!.inputModalities);
      expect(model.contextBudget + model.outputBudget).toBeLessThanOrEqual(model.providerContextBudget);
      expect(model.outputBudget).toBeLessThanOrEqual(model.providerOutputLimit);
      expect(model.efforts.every((effort) => (captured!.efforts as string[]).includes(effort))).toBe(true);
      expect(captured!.supportsTools).toBe(true);
    }
  });

  it("rejects a grant that does not match the selected model budget", () => {
    const value = load11("fixtures/provider-saved.response.json");
    value.grant.contextBudget += 1;
    expect(ModelChoiceProviderSnapshotSchema.safeParse(value).success).toBe(false);
    const alias = load11("fixtures/provider-saved.response.json");
    alias.grant.alias = "default";
    expect(ModelChoiceProviderSnapshotSchema.safeParse(alias).success).toBe(false);
  });
});


describe("protected media rollout policy", () => {
  const fixture = (version: string) => JSON.parse(readFileSync(new URL(
    `../../../services/cloud-host-bridge/tests/fixtures/media-model-selection-protected-${version}.json`, import.meta.url), "utf8"));
  it.each(["0507", "0509"])("accepts the immutable %s policy", (version) => {
    const policy = fixture(version).cases[0].response.data.mediaPolicy;
    expect(ManagedMediaPolicySchema.parse(policy)).toEqual(policy);
  });
  it("rejects mixed, broadened and reordered protected endpoints", () => {
    const policy = fixture("0509").cases[0].response.data.mediaPolicy;
    for (const image of [["google-vertex"], ["google-vertex/us"], ["google-vertex/global/flex"],
      ["google-vertex/us", "google-vertex/global"], ["google-vertex/global", "google-vertex/us", "google-ai-studio"],
      ["google-vertex/global"]]) {
      expect(ManagedMediaPolicySchema.safeParse({ ...policy,
        protectedRouting: { ...policy.protectedRouting, image } }).success).toBe(false);
    }
  });
});
