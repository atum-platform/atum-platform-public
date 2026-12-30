import { z } from "zod";
import { utf16Max } from "./utf16-string-bounds.ts";
import { ModelChoiceProviderSnapshotSchema } from "./model-choice.js";

export const MODEL_CHOICE_CATALOG_CONTRACT_18 = "atum.model-choice/1.8" as const;
const rate = z.string().regex(/^(?:0|[1-9][0-9]*)(?:\.[0-9]{1,8})?$/u);
const CATALOG_DATA = {
  "profile": "atum.model-choice/1.8",
  "policyVersion": "2026-11-10.1",
  "policyDigest": "ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087",
  "source": "atum",
  "protonsPerUsd": 40500,
  "inferenceMarkupBps": 15000,
  "reservationSafetyBps": 12000,
  "capturedAt": "2026-11-09T06:49:15.231139+00:00",
  "catalogSha256": "8efd86b3155e439603f21840c91ff041ad6b6973992aca7f30ef12d0ff41d4d5",
  "zdrEndpointsSha256": "a13d8e6f4f901df054c9566fdeed3b1a1e9e46b849a26d59fa0ddf2e86006f64",
  "models": [
    {
      "alias": "nguyet-thuc",
      "displayName": "Nguyệt Thực 1.3",
      "providerModel": "openai/gpt-6-luna",
      "providerFamily": "openai",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 140000,
      "providerContextBudget": 1050000,
      "outputBudget": 65536,
      "efforts": [
        "low",
        "medium",
        "high"
      ],
      "defaultEffort": "medium",
      "inputProtonsPerMtok": "8100.00",
      "outputProtonsPerMtok": "30375.00",
      "priceLabel": "8100.00 / 30375.00 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 3749611500,
      "retention": "provider_policy",
      "noTraining": true,
      "reservationInputUsdPerMtok": "0.2"
    },
    {
      "alias": "nhat-thuc",
      "displayName": "Nhật Thực 1.2",
      "providerModel": "openai/gpt-6.1-terra",
      "providerFamily": "openai",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 120000,
      "providerContextBudget": 1050000,
      "outputBudget": 65536,
      "efforts": [
        "low",
        "medium",
        "high"
      ],
      "defaultEffort": "medium",
      "inputProtonsPerMtok": "40500.00",
      "outputProtonsPerMtok": "202500.00",
      "priceLabel": "40500.00 / 202500.00 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 21757248000,
      "retention": "provider_policy",
      "noTraining": true,
      "reservationInputUsdPerMtok": "1"
    },
    {
      "alias": "gemini",
      "displayName": "Google: Gemini 3.8 Flash",
      "providerModel": "google/gemini-3.8-flash",
      "providerFamily": "google",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 450000,
      "providerContextBudget": 1048576,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "medium",
        "high"
      ],
      "defaultEffort": "medium",
      "inputProtonsPerMtok": "33412.500",
      "outputProtonsPerMtok": "167062.500",
      "priceLabel": "33412.500 / 167062.500 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 21327340500,
      "retention": "safety_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "0.825"
    },
    {
      "alias": "glm",
      "displayName": "Z.ai: GLM 5.3 Flash",
      "providerModel": "z-ai/glm-5.3-flash",
      "providerFamily": "z-ai",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 1000000,
      "providerContextBudget": 1048576,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "high"
      ],
      "defaultEffort": "high",
      "inputProtonsPerMtok": "1356.7500",
      "outputProtonsPerMtok": "3361.500",
      "priceLabel": "1356.7500 / 3361.500 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 1694196000,
      "retention": "zero_data_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "0.0335"
    },
    {
      "alias": "sonnet",
      "displayName": "Anthropic: Claude Sonnet 5.5",
      "providerModel": "anthropic/claude-sonnet-5.5",
      "providerFamily": "anthropic",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 128000,
      "providerContextBudget": 1000000,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "medium",
        "high"
      ],
      "defaultEffort": "high",
      "inputProtonsPerMtok": "81000",
      "outputProtonsPerMtok": "405000",
      "priceLabel": "81000 / 405000 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 32845824000,
      "retention": "zero_data_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "4"
    },
    {
      "alias": "opus",
      "displayName": "Anthropic: Claude Opus 5.5",
      "providerModel": "anthropic/claude-opus-5.5",
      "providerFamily": "anthropic",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 128000,
      "providerContextBudget": 1000000,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "medium",
        "high"
      ],
      "defaultEffort": "high",
      "inputProtonsPerMtok": "162000",
      "outputProtonsPerMtok": "810000",
      "priceLabel": "162000 / 810000 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 65691648000,
      "retention": "zero_data_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "8"
    },
    {
      "alias": "gemini-pro",
      "displayName": "Google: Gemini 3.1 Pro Preview",
      "providerModel": "google/gemini-3.1-pro-preview",
      "providerFamily": "google",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 128000,
      "providerContextBudget": 1048576,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "medium",
        "high"
      ],
      "defaultEffort": "medium",
      "inputProtonsPerMtok": "81000",
      "outputProtonsPerMtok": "486000",
      "priceLabel": "81000 / 486000 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 21996765000,
      "retention": "safety_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "2"
    },
    {
      "alias": "grok",
      "displayName": "SpaceXAI: Grok 4.7",
      "providerModel": "x-ai/grok-4.7",
      "providerFamily": "x-ai",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 128000,
      "providerContextBudget": 500000,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "medium",
        "high"
      ],
      "defaultEffort": "high",
      "inputProtonsPerMtok": "81000",
      "outputProtonsPerMtok": "243000",
      "priceLabel": "81000 / 243000 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 17219182500,
      "retention": "zero_data_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "2"
    },
    {
      "alias": "deepseek",
      "displayName": "DeepSeek: DeepSeek V4.1 Flash 1017",
      "providerModel": "deepseek/deepseek-v4.1-flash-1017",
      "providerFamily": "deepseek",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 128000,
      "providerContextBudget": 1048576,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "high"
      ],
      "defaultEffort": "high",
      "inputProtonsPerMtok": "243.000",
      "outputProtonsPerMtok": "20250.0",
      "priceLabel": "243.000 / 20250.0 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 435456000,
      "retention": "zero_data_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "0.006"
    },
    {
      "alias": "kimi",
      "displayName": "MoonshotAI: Kimi K3.1 Pro",
      "providerModel": "moonshotai/kimi-k3.1-pro",
      "providerFamily": "moonshotai",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 128000,
      "providerContextBudget": 1048576,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "high"
      ],
      "defaultEffort": "high",
      "inputProtonsPerMtok": "81000",
      "outputProtonsPerMtok": "405000",
      "priceLabel": "81000 / 405000 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 20404224000,
      "retention": "zero_data_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "2"
    },
    {
      "alias": "qwen",
      "displayName": "Qwen: Qwen3.8 2.4T A95B",
      "providerModel": "qwen/qwen3.8-2.4t-a95b",
      "providerFamily": "qwen",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 128000,
      "providerContextBudget": 1048576,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "medium"
      ],
      "defaultEffort": "medium",
      "inputProtonsPerMtok": "81000",
      "outputProtonsPerMtok": "243000",
      "priceLabel": "81000 / 243000 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 17219182500,
      "retention": "zero_data_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "2"
    },
    {
      "alias": "glm-plus",
      "displayName": "Z.ai: GLM 5.3 FlashX",
      "providerModel": "z-ai/glm-5.3-flashx",
      "providerFamily": "z-ai",
      "source": "atum",
      "rail": "openrouter",
      "destinations": [
        "cloud",
        "mac"
      ],
      "contextBudget": 128000,
      "providerContextBudget": 1048576,
      "outputBudget": 16384,
      "efforts": [
        "low",
        "high"
      ],
      "defaultEffort": "high",
      "inputProtonsPerMtok": "14985.00",
      "outputProtonsPerMtok": "50625.00",
      "priceLabel": "14985.00 / 50625.00 Protons per 1M input / output tokens",
      "priceBasis": "pinned_estimate",
      "maxTurnMicroProtons": 3297024000,
      "retention": "zero_data_retention",
      "noTraining": true,
      "reservationInputUsdPerMtok": "0.37"
    }
  ],
  "shelfPolicyVersion": "2026-11-10.1",
  "shelfPolicyDigest": "1e0d0d50f3d1bd02ef946b2cc3b2ed07cbb26e91e8de6b4f4a6cfcbd4c6553f6"
} as const;
export const ManagedOpenRouterCatalog18Schema = z.object({
  profile: z.literal(MODEL_CHOICE_CATALOG_CONTRACT_18),
  policyVersion: z.literal("2026-11-10.1"),
  policyDigest: z.literal("ac97cd7649cf0c30c8ed053043048c6c9c067c1ff1af5adb8be5afa7aba12087"),
  shelfPolicyVersion: z.literal("2026-11-10.1"), shelfPolicyDigest: z.literal("1e0d0d50f3d1bd02ef946b2cc3b2ed07cbb26e91e8de6b4f4a6cfcbd4c6553f6"),
  source: z.literal("atum"),
  protonsPerUsd: z.literal(40500), inferenceMarkupBps: z.literal(15000), reservationSafetyBps: z.literal(12000),
  capturedAt: z.string().datetime({ offset: true }),
  catalogSha256: z.literal("8efd86b3155e439603f21840c91ff041ad6b6973992aca7f30ef12d0ff41d4d5"),
  zdrEndpointsSha256: z.literal("a13d8e6f4f901df054c9566fdeed3b1a1e9e46b849a26d59fa0ddf2e86006f64"),
  models: z.array(z.object({
    alias: z.enum(["nguyet-thuc", "nhat-thuc", "gemini", "glm", "sonnet", "opus", "gemini-pro", "grok", "deepseek", "kimi", "qwen", "glm-plus"]), displayName: z.string().min(1).check(utf16Max(120)),
    providerModel: z.string().min(1).check(utf16Max(200)), providerFamily: z.enum(["anthropic", "deepseek", "google", "moonshotai", "openai", "qwen", "x-ai", "z-ai"]),
    retention: z.enum(["zero_data_retention", "safety_retention", "provider_policy"]), noTraining: z.literal(true),
    source: z.literal("atum"), rail: z.literal("openrouter"),
    destinations: z.tuple([z.literal("cloud"), z.literal("mac")]),
    contextBudget: z.number().int().positive(), providerContextBudget: z.number().int().min(128000), outputBudget: z.number().int().positive(),
    efforts: z.array(z.enum(["low", "medium", "high"])).min(1).max(3), defaultEffort: z.enum(["low", "medium", "high"]),
    reservationInputUsdPerMtok: rate, inputProtonsPerMtok: rate, outputProtonsPerMtok: rate, priceLabel: z.string().min(1).check(utf16Max(200)),
    priceBasis: z.literal("pinned_estimate"), maxTurnMicroProtons: z.number().int().positive().safe(),
  }).strict()).length(12),
}).strict().superRefine((value, ctx) => {
  // This digest names a finite, declared catalog. Metadata cannot be substituted
  // independently of its pinned policy, including price labels and model IDs.
  value.models.forEach((row, index) => {
    const expected = CATALOG_DATA.models[index];
    if (!expected) {
      ctx.addIssue({ code: "custom", message: "catalog_entry_mismatch", path: ["models", index] });
      return;
    }
    for (const key of Object.keys(expected) as (keyof typeof expected)[]) {
      if (JSON.stringify(row[key]) !== JSON.stringify(expected[key])) {
        ctx.addIssue({ code: "custom", message: "catalog_entry_mismatch", path: ["models", index, key] });
      }
    }
  });
});
export const MANAGED_OPENROUTER_CATALOG_18 = ManagedOpenRouterCatalog18Schema.parse(CATALOG_DATA);

/** Negotiated envelope: legacy readers continue receiving their original snapshot. */
export const ModelChoiceCatalogSnapshot18Schema = z.object({
  profile: z.literal(MODEL_CHOICE_CATALOG_CONTRACT_18),
  snapshot: ModelChoiceProviderSnapshotSchema,
  catalog: ManagedOpenRouterCatalog18Schema,
}).strict().superRefine((value, ctx) => {
  if (value.snapshot.policyDigest !== value.catalog.policyDigest || value.snapshot.policyVersion !== value.catalog.policyVersion) {
    ctx.addIssue({ code: "custom", message: "catalog_policy_mismatch" });
  }
  for (const model of value.catalog.models) {
    const offer = value.snapshot.models.find(row => row.alias === model.alias);
    // Inactive candidates remain in metadata, outside the installed-client snapshot.
    if (!offer && model.alias !== "nguyet-thuc" && model.alias !== "nhat-thuc") continue;
    const pinned = {"nguyet-thuc": ["0.20", "0.75"], "nhat-thuc": ["1.00", "5.00"], "gemini": ["0.825", "4.125"], "glm": ["0.0335", "0.083"], "sonnet": ["2", "10"], "opus": ["4", "20"], "gemini-pro": ["2", "12"], "grok": ["2", "6"], "deepseek": ["0.006", "0.5"], "kimi": ["2", "10"], "qwen": ["2", "6"], "glm-plus": ["0.37", "1.25"]}[model.alias];
    if (!offer || offer.cost.inputPerMtok !== pinned[0] || offer.cost.outputPerMtok !== pinned[1] || offer.providerModel !== model.providerModel || offer.contextBudget !== model.contextBudget
      || offer.outputBudget !== model.outputBudget || offer.cost.maxTurnMicroProtons !== model.maxTurnMicroProtons) {
      ctx.addIssue({ code: "custom", message: "catalog_offer_mismatch" });
    }
  }
});
export type ManagedOpenRouterCatalog18 = z.infer<typeof ManagedOpenRouterCatalog18Schema>;
