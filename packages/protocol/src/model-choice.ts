import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

export const MODEL_CHOICE_CONTRACT = "atum.model-choice/1" as const;
export const AGENT_MODELS_OFFER_KIND = "atum.agent-models/1" as const;
export const MODEL_CHOICE_PROVIDER_CONTRACT = "atum.model-choice/1.1" as const;
export const MODEL_CHOICE_POLICY_CONTRACT = "atum.model-choice/1.2" as const;
export const MODEL_CHOICE_DESTINATION_CONTRACT = "atum.model-choice/1.3" as const;
export const MODEL_CHOICE_DESTINATION_CONTRACT_14 = "atum.model-choice/1.4" as const;
export const MODEL_CHOICE_DESTINATION_CONTRACT_15 = "atum.model-choice/1.5" as const;
export const MANAGED_MODEL_POLICY_PROFILE = "atum.managed-model-policy/1" as const;
export const MANAGED_MODEL_GRANT_PROFILE = "atum.model-grant/1" as const;
export const PRODUCT_EFFORTS = ["low", "medium", "high", "max"] as const;

const forbiddenKey = /secret|token|api_key|authorization|password/iu;
const forbiddenExact = new Set(["baseUrl", "endpoint", "url"]);

/** Check input before parsing so a schema cannot strip a nested credential. */
function privateMessage<T extends z.ZodType>(schema: T) {
  return z.unknown().superRefine((input, ctx) => {
    const walk = (value: unknown, path: (string | number)[]): void => {
      if (Array.isArray(value)) {
        value.forEach((child, index) => walk(child, [...path, index]));
      } else if (value !== null && typeof value === "object") {
        for (const [key, child] of Object.entries(value)) {
          if (forbiddenKey.test(key) || forbiddenExact.has(key)) {
            ctx.addIssue({ code: "custom", message: "forbidden_field", path: [...path, key] });
          }
          walk(child, [...path, key]);
        }
      }
    };
    walk(input, []);
  }).pipe(schema);
}

const text = (maximum = 128) => z.string().refine(
  (value) => [...value].length >= 1 && [...value].length <= maximum,
  "bounded Unicode text",
);
const principal = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
export const EffortSchema = z.enum(PRODUCT_EFFORTS);
export const ModelRefSchema = text(200).pipe(z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._/-]*$/u));
const connectionId = text().pipe(z.string().regex(/^[A-Za-z0-9][A-Za-z0-9_-]*$/u));
const provider = text(64).pipe(z.string().regex(/^[a-z0-9][a-z0-9_-]*$/u));
const byoProvider = z.enum(["openai", "google", "anthropic", "openrouter", "opencode_go"]);
const efforts = z.array(EffortSchema).max(4).refine(
  (values) => new Set(values).size === values.length, "unique efforts",
);
const macRuntime = z.object({
  runtime: z.string().check(utf16Min(5)).check(utf16Max(132)).regex(/^mac:[A-Za-z0-9_-]+$/u),
  appVersion: z.string().check(utf16Min(5)).check(utf16Max(80)).regex(/^[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?$/u).optional(),
}).strict();
const runtime = z.union([macRuntime, z.object({ runtime: z.literal("cloud") }).strict()]);
export const ModelDescriptorSchema = z.object({
  id: ModelRefSchema,
  displayName: text(120),
  efforts,
}).strict();
const connectionBase = {
  id: connectionId,
  provider,
  displayName: text(120),
  status: z.enum(["connected", "not_connected", "needs_attention"]),
  models: z.array(ModelDescriptorSchema).max(256),
};
export const ConnectionDescriptorSchema = privateMessage(z.union([
  z.object({
    ...connectionBase, kind: z.enum(["plan", "local", "custom"]),
    scope: z.literal("thisMac"), runtimes: z.array(macRuntime).min(1).max(64),
  }).strict(),
  z.object({
    ...connectionBase, kind: z.literal("apiKey"),
    scope: z.literal("thisMac"), runtimes: z.array(macRuntime).min(1).max(64),
  }).strict(),
  z.object({
    ...connectionBase, kind: z.literal("apiKey"), provider: byoProvider,
    scope: z.literal("account"), runtimes: z.array(runtime).min(1).max(64),
  }).strict(),
]));

const atumEntry = z.object({
  v: z.literal(2), source: z.literal("atum"), model: ModelRefSchema,
  effort: EffortSchema.optional(),
}).strict();
const connectionEntry = z.object({
  v: z.literal(2), source: z.literal("connection"), connectionId,
  model: ModelRefSchema, effort: EffortSchema.optional(),
}).strict();
const entry = z.union([atumEntry, connectionEntry]);
export const ModelChoiceEntrySchema = privateMessage(entry);
const agents = z.record(principal, entry);
export const ModelChoiceV2Schema = privateMessage(z.union([
  atumEntry.extend({ agents: agents.optional() }).strict(),
  connectionEntry.extend({ agents: agents.optional() }).strict(),
]));
export const ModelChoiceSchema = privateMessage(z.union([
  z.object({ model: ModelRefSchema }).strict(),
  atumEntry.extend({ agents: agents.optional() }).strict(),
  connectionEntry.extend({ agents: agents.optional() }).strict(),
]));
export const AgentModelDefaultSchema = privateMessage(agents);
export const AgentModelsOfferSchema = privateMessage(z.object({
  v: z.literal(1), kind: z.literal(AGENT_MODELS_OFFER_KIND), agentPrincipal: principal,
  atum: z.array(ModelDescriptorSchema).min(1).max(64),
  connections: z.array(ConnectionDescriptorSchema).max(64),
  runtimes: z.array(runtime).min(1).max(64),
}).strict());
export const AnsweredWithSchema = privateMessage(z.object({
  source: z.enum(["atum", "own"]), effort: EffortSchema.optional(),
}).strict());
export const ByoGrantDescriptorSchema = privateMessage(z.object({
  kind: z.literal("byo"), connectionId, provider: byoProvider,
  model: ModelRefSchema, effort: EffortSchema.optional(),
}).strict());

const mappedLevel = z.union([text(), z.null()]);
export const EffortVocabularySchema = privateMessage(z.object({
  v: z.literal(1),
  productLevels: efforts.length(4),
  families: z.array(z.object({
    family: text(),
    aliases: z.array(ModelRefSchema).min(1).max(64).refine(
      (values) => new Set(values).size === values.length, "unique aliases",
    ),
    providerField: text(),
    mapping: z.object({ low: mappedLevel, medium: mappedLevel, high: mappedLevel, max: mappedLevel }).strict(),
    availableEfforts: efforts,
    maxRequiresLiveVerification: z.literal(true),
  }).strict()).min(1).max(64),
}).strict());

const digest = z.string().regex(/^[a-f0-9]{64}$/u);
const policyVersion = z.string().regex(/^[0-9]{4}-[0-9]{2}-[0-9]{2}\.[1-9][0-9]*$/u);
const usdPerMtok = z.string().regex(/^(?:0|[1-9][0-9]*)(?:\.[0-9]{1,8})?$/u);
const positiveTokens = z.number().int().min(1).max(2_000_000);
const policyAlias = text(40).pipe(z.string().regex(/^[a-z0-9][a-z0-9-]*$/u));
const managedEffort = z.enum(["low", "medium", "high"]);
const offeredEfforts = z.array(managedEffort).min(1).max(3).refine(
  (values) => new Set(values).size === values.length, "unique verified efforts");
const inputModalities = z.array(z.enum(["text", "image", "video", "file", "audio"]))
  .min(1).max(5).refine(
    (values) => values.includes("text") && new Set(values).size === values.length,
    "unique input modalities including text",
  );
const managedAtumChoice = z.object({
  v: z.literal(2), source: z.literal("atum"), model: policyAlias,
  effort: managedEffort.optional(),
}).strict();

export const ManagedModelPolicyEntrySchema = z.object({
  alias: policyAlias,
  displayName: text(120),
  providerModel: ModelRefSchema,
  providerCanonical: ModelRefSchema,
  providerContextBudget: positiveTokens,
  providerOutputLimit: positiveTokens,
  contextBudget: positiveTokens,
  outputBudget: positiveTokens,
  efforts: offeredEfforts,
  defaultEffort: managedEffort,
  inputModalities,
  outputModalities: z.array(z.enum(["text", "image", "video", "file", "audio"])).min(1).max(5)
    .refine((values) => new Set(values).size === values.length, "unique output modalities").optional(),
  inputUsdPerMtok: usdPerMtok,
  outputUsdPerMtok: usdPerMtok,
  maxTurnMicroProtons: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
  supportsTools: z.literal(true),
}).strict().superRefine((value, ctx) => {
  if (!value.efforts.includes(value.defaultEffort)) {
    ctx.addIssue({ code: "custom", message: "default_effort_not_offered", path: ["defaultEffort"] });
  }
  if (value.contextBudget + value.outputBudget > value.providerContextBudget) {
    ctx.addIssue({ code: "custom", message: "context_budget_exceeded", path: ["contextBudget"] });
  }
  if (value.outputBudget > value.providerOutputLimit) {
    ctx.addIssue({ code: "custom", message: "output_budget_exceeded", path: ["outputBudget"] });
  }
});

export const ManagedModelPolicySchema = privateMessage(z.object({
  profile: z.literal(MANAGED_MODEL_POLICY_PROFILE),
  policyVersion,
  defaultModel: policyAlias,
  mediaModels: z.object({ image: policyAlias, video: policyAlias, video_generate: policyAlias.optional() }).strict().optional(),
  models: z.array(ManagedModelPolicyEntrySchema).min(1).max(16),
}).strict().superRefine((value, ctx) => {
  const aliases = value.models.map((model) => model.alias);
  if (new Set(aliases).size !== aliases.length) {
    ctx.addIssue({ code: "custom", message: "duplicate_alias", path: ["models"] });
  }
  for (const [kind, alias] of Object.entries(value.mediaModels ?? {})) {
    const model = value.models.find((entry) => entry.alias === alias);
    if (!model || (kind === "image" && !model.outputModalities?.includes("image"))
        || (kind === "video" && !model.inputModalities.includes("video"))
        || (kind === "video_generate" && !model.outputModalities?.includes("video"))) {
      ctx.addIssue({ code: "custom", message: "media_model_capability_missing", path: ["mediaModels", kind] });
    }
  }
  if (!aliases.includes(value.defaultModel)) {
    ctx.addIssue({ code: "custom", message: "default_model_missing", path: ["defaultModel"] });
  }
}));

/** Host-only capabilities. These aliases do not become owner chat offers. */
export const ManagedMediaPolicySchema = z.object({
  protectedRouting: z.union([
    z.object({
      image: z.tuple([z.literal("google-vertex/global")]),
      gemini: z.tuple([z.literal("google-vertex/global")]),
    }).strict(),
    z.object({
      image: z.tuple([z.literal("google-vertex/global"), z.literal("google-vertex/us")]),
      gemini: z.tuple([z.literal("google-vertex/global"), z.literal("google-vertex/us")]),
    }).strict(),
  ]).optional(),
  profile: z.literal("atum.managed-media-policy/1"),
  policyVersion,
  mediaModels: z.object({ image: z.literal("image"), video: z.literal("gemini"), video_generate: z.literal("video-gen") }).strict(),
  models: z.tuple([
    z.object({
      alias: z.literal("image"), providerModel: z.literal("google/gemini-3.1-flash-image"),
      inputModalities: z.tuple([z.literal("text"), z.literal("image")]),
      outputModalities: z.tuple([z.literal("text"), z.literal("image")]),
    }).strict(),
    z.object({
      alias: z.literal("gemini"), providerModel: z.literal("google/gemini-3.8-flash"),
      inputModalities,
      outputModalities: z.tuple([z.literal("text")]),
    }).strict().refine((model) => model.inputModalities.includes("video"), "video input required"),
    z.object({
      alias: z.literal("video-gen"), providerModel: z.literal("minimax/hailuo-3-max"),
      inputModalities: z.tuple([z.literal("text"), z.literal("image")]),
      outputModalities: z.tuple([z.literal("video")]),
    }).strict(),
  ]),
}).strict();
export type ManagedMediaPolicy = z.infer<typeof ManagedMediaPolicySchema>;

export const OpenRouterCatalogEvidenceSchema = privateMessage(z.object({
  profile: z.literal("atum.openrouter-catalog-evidence/1"),
  capturedAt: z.string().regex(/^[0-9]{4}-[0-9]{2}-[0-9]{2}$/u),
  source: z.literal("openrouter-models-api"),
  fullCatalogSha256: digest,
  models: z.array(z.object({
    id: ModelRefSchema,
    canonical: ModelRefSchema,
    providerContextBudget: positiveTokens,
    providerOutputLimit: positiveTokens,
    inputUsdPerMtok: usdPerMtok,
    outputUsdPerMtok: usdPerMtok,
    efforts: z.array(text(20)).min(1).max(8).refine(
      (values) => new Set(values).size === values.length, "unique provider efforts"),
    inputModalities,
    supportsTools: z.literal(true),
  }).strict()).min(1).max(16),
}).strict());

const eligibilityReason = z.enum([
  "policy_disabled", "model_not_allowed", "cloud_unavailable", "entitlement_required",
  "consent_required", "cost_limit", "data_restricted", "provider_unavailable",
]);
export const ManagedModelEligibilitySchema = z.union([
  z.object({ state: z.literal("ready") }).strict(),
  z.object({ state: z.literal("unavailable"), reason: eligibilityReason }).strict(),
]);
const managedCost = z.object({
  currency: z.literal("USD"),
  inputPerMtok: usdPerMtok,
  outputPerMtok: usdPerMtok,
  maxTurnMicroProtons: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
}).strict();
export const ManagedModelOfferEntrySchema = z.object({
  alias: policyAlias,
  displayName: text(120),
  providerModel: ModelRefSchema,
  contextBudget: positiveTokens,
  outputBudget: positiveTokens,
  efforts: offeredEfforts,
  defaultEffort: managedEffort,
  inputModalities,
  supportsTools: z.literal(true),
  cost: managedCost,
  eligibility: ManagedModelEligibilitySchema,
}).strict().superRefine((value, ctx) => {
  if (!value.efforts.includes(value.defaultEffort)) {
    ctx.addIssue({ code: "custom", message: "default_effort_not_offered", path: ["defaultEffort"] });
  }
});

const activeGrant = z.object({
  profile: z.literal(MANAGED_MODEL_GRANT_PROFILE),
  state: z.literal("active"),
  alias: policyAlias,
  model: policyAlias,
  effort: managedEffort,
  policyDigest: digest,
  contextBudget: positiveTokens,
  outputBudget: positiveTokens,
  maxTurnMicroProtons: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
}).strict();
const unavailableGrant = z.object({
  profile: z.literal(MANAGED_MODEL_GRANT_PROFILE),
  state: z.literal("unavailable"),
  reason: eligibilityReason,
  policyDigest: digest,
}).strict();
export const ManagedModelGrantSchema = privateMessage(z.union([activeGrant, unavailableGrant]));

export const ModelChoiceProviderSnapshotSchema = privateMessage(z.object({
  profile: z.literal(MODEL_CHOICE_PROVIDER_CONTRACT),
  agentPrincipal: principal,
  revision: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  source: z.enum(["default", "saved"]),
  policyVersion,
  policyDigest: digest,
  choice: managedAtumChoice,
  models: z.array(ManagedModelOfferEntrySchema).min(1).max(16),
  runtimes: z.array(z.object({ runtime: z.literal("cloud") }).strict()).length(1),
  grant: ManagedModelGrantSchema,
}).strict().superRefine((value, ctx) => {
  if ((value.revision === 0) !== (value.source === "default")) {
    ctx.addIssue({ code: "custom", message: "revision_source", path: ["revision"] });
  }
  const aliases = value.models.map((model) => model.alias);
  if (new Set(aliases).size !== aliases.length) {
    ctx.addIssue({ code: "custom", message: "duplicate_alias", path: ["models"] });
  }
  const selected = value.models.find((model) => model.alias === value.choice.model);
  if (!selected) {
    ctx.addIssue({ code: "custom", message: "choice_not_offered", path: ["choice", "model"] });
    return;
  }
  const effort = value.choice.effort ?? selected.defaultEffort;
  if (!selected.efforts.includes(effort)) {
    ctx.addIssue({ code: "custom", message: "effort_not_offered", path: ["choice", "effort"] });
  }
  if (value.grant.policyDigest !== value.policyDigest) {
    ctx.addIssue({ code: "custom", message: "grant_policy_mismatch", path: ["grant", "policyDigest"] });
  }
  if (value.grant.state === "active") {
    const expectedAlias = value.source === "default" ? "default" : selected.alias;
    if (selected.eligibility.state !== "ready" || value.grant.alias !== expectedAlias
      || value.grant.model !== selected.alias || value.grant.effort !== effort
      || value.grant.contextBudget !== selected.contextBudget || value.grant.outputBudget !== selected.outputBudget
      || value.grant.maxTurnMicroProtons > selected.cost.maxTurnMicroProtons) {
      ctx.addIssue({ code: "custom", message: "grant_choice_mismatch", path: ["grant"] });
    }
  } else if (selected.eligibility.state !== "unavailable" || value.grant.reason !== selected.eligibility.reason) {
    ctx.addIssue({ code: "custom", message: "grant_unavailable_mismatch", path: ["grant"] });
  }
}));

export const ModelChoiceWriteSchema = privateMessage(z.object({
  profile: z.literal(MODEL_CHOICE_PROVIDER_CONTRACT),
  requestId: principal,
  expectedRevision: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  policyDigest: digest,
  choice: managedAtumChoice,
}).strict());

const reasonOnly = <T extends string>(status: 400 | 403 | 409 | 503, reason: T) => z.object({
  error: z.literal(`matrix_${status}`), details: z.object({ reason: z.literal(reason) }).strict(),
}).strict();
export const ModelChoiceProviderErrorSchema = privateMessage(z.union([
  reasonOnly(400, "invalid"),
  reasonOnly(403, "entitlement_required"),
  reasonOnly(403, "consent_required"),
  reasonOnly(409, "request_conflict"),
  reasonOnly(409, "model_unavailable"),
  reasonOnly(409, "effort_unavailable"),
  reasonOnly(409, "cost_limit"),
  reasonOnly(409, "data_restricted"),
  reasonOnly(503, "unavailable"),
  z.object({
    error: z.literal("matrix_409"),
    details: z.object({ reason: z.literal("revision_conflict") }).strict(),
    revision: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  }).strict(),
  z.object({
    error: z.literal("matrix_409"),
    details: z.object({ reason: z.literal("policy_changed") }).strict(),
    policyDigest: digest,
  }).strict(),
]));

export type ProductEffort = z.infer<typeof EffortSchema>;
export type ModelChoiceEntry = z.infer<typeof ModelChoiceEntrySchema>;
export type ModelChoice = z.infer<typeof ModelChoiceV2Schema>;
export type AgentModelsOffer = z.infer<typeof AgentModelsOfferSchema>;
export type ConnectionDescriptor = z.infer<typeof ConnectionDescriptorSchema>;
export type AnsweredWith = z.infer<typeof AnsweredWithSchema>;
export type ByoGrantDescriptor = z.infer<typeof ByoGrantDescriptorSchema>;
export type ManagedModelPolicy = z.infer<typeof ManagedModelPolicySchema>;
export type ManagedModelPolicyEntry = z.infer<typeof ManagedModelPolicyEntrySchema>;
export type OpenRouterCatalogEvidence = z.infer<typeof OpenRouterCatalogEvidenceSchema>;
export type ManagedModelGrant = z.infer<typeof ManagedModelGrantSchema>;
export type ModelChoiceProviderSnapshot = z.infer<typeof ModelChoiceProviderSnapshotSchema>;
export type ModelChoiceWrite = z.infer<typeof ModelChoiceWriteSchema>;

export const MODEL_DAILY_CAP = {
  defaultProtons: 0,
  unlimitedProtons: 0,
  warningPercent: 80,
  timeZone: "Asia/Ho_Chi_Minh",
  counts: "atum_billed_only",
} as const;

const macDestination = z.string().check(utf16Min(5)).check(utf16Max(132)).regex(/^mac:[A-Za-z0-9_-]+$/u);
const ownKeySource = z.string().check(utf16Min(9)).check(utf16Max(80)).regex(/^own_key:[a-z0-9][a-z0-9_-]*$/u);

export const ModelDestinationChoiceSchema = privateMessage(z.union([
  z.object({
    destination: z.literal("cloud"), source: z.literal("atum"),
    model: policyAlias, effort: managedEffort,
  }).strict(),
  z.object({
    destination: macDestination, source: z.literal("atum"),
    model: policyAlias, effort: managedEffort,
  }).strict(),
  z.object({
    destination: macDestination, source: z.literal("chatgpt_plan"),
    model: ModelRefSchema, effort: EffortSchema,
  }).strict(),
  z.object({
    destination: macDestination, source: ownKeySource,
    model: ModelRefSchema, effort: EffortSchema,
  }).strict(),
  z.object({
    destination: z.literal("cloud"), source: z.literal("openrouter_free"),
    model: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}:free$/u), effort: z.literal("medium"),
  }).strict(),
  z.object({
    destination: z.literal("cloud"), source: z.literal("opencode_go"),
    model: ModelRefSchema, effort: managedEffort,
  }).strict(),
  z.object({
    destination: z.literal("cloud"), source: z.literal("chatgpt_plan"),
    model: ModelRefSchema, effort: managedEffort,
  }).strict(),
]));
export type ModelDestinationChoice = z.infer<typeof ModelDestinationChoiceSchema>;

/** atum.model-choice/1.4: an account-wide subscription grant. Zero Protons; the managed gateway refuses it. */
export const ModelSubscriptionGrantSchema = privateMessage(z.object({
  profile: z.literal(MANAGED_MODEL_GRANT_PROFILE),
  state: z.literal("active"),
  source: z.literal("opencode_go"),
  alias: ModelRefSchema,
  model: ModelRefSchema,
  effort: managedEffort,
  policyDigest: digest,
  contextBudget: positiveTokens,
  outputBudget: positiveTokens,
  maxTurnMicroProtons: z.literal(0),
  connectionRevision: z.number().int().min(1).max(Number.MAX_SAFE_INTEGER),
}).strict());
export type ModelSubscriptionGrant = z.infer<typeof ModelSubscriptionGrantSchema>;

export function isSubscriptionDestinationChoice(
  choice: ModelDestinationChoice,
): choice is { destination: "cloud"; source: "opencode_go"; model: string; effort: "low" | "medium" | "high" } {
  return choice.source === "opencode_go";
}

export const ModelRecommendedChoiceSchema = z.object({
  source: z.literal("atum"), model: policyAlias, effort: managedEffort,
}).strict();

export const ModelDailyCapSchema = z.object({
  dailyProtons: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  timeZone: z.literal(MODEL_DAILY_CAP.timeZone),
  warningPercent: z.literal(MODEL_DAILY_CAP.warningPercent),
  counts: z.literal(MODEL_DAILY_CAP.counts),
}).strict();

const dailySpendBase = {
  day: z.string().regex(/^[0-9]{4}-[0-9]{2}-[0-9]{2}$/u),
  usedProtons: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
};
export const ModelDailySpendSchema = z.union([
  z.object({ ...dailySpendBase, state: z.literal("normal"), notice: z.literal("none") }).strict(),
  z.object({ ...dailySpendBase, state: z.literal("warning"), notice: z.literal("eighty_percent") }).strict(),
  z.object({ ...dailySpendBase, state: z.literal("exhausted"), notice: z.literal("exhausted") }).strict(),
]);

export const ModelDestinationChoiceWriteSchema = privateMessage(z.object({
  profile: z.enum([MODEL_CHOICE_DESTINATION_CONTRACT, MODEL_CHOICE_DESTINATION_CONTRACT_14, MODEL_CHOICE_DESTINATION_CONTRACT_15]),
  requestId: principal,
  expectedRevision: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  policyDigest: digest,
  choice: ModelDestinationChoiceSchema,
}).strict().superRefine((value, ctx) => {
  if (value.choice.destination === "cloud" && value.choice.source === "chatgpt_plan"
    && value.profile !== MODEL_CHOICE_DESTINATION_CONTRACT_15) {
    ctx.addIssue({ code: "custom", message: "relay_profile_required", path: ["profile"] });
  }
}));

export const ModelDailyCapWriteSchema = privateMessage(z.object({
  profile: z.literal(MODEL_CHOICE_DESTINATION_CONTRACT),
  requestId: principal,
  expectedRevision: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  dailyProtons: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
}).strict());

export const ModelDestinationSnapshotSchema = privateMessage(z.object({
  profile: z.enum([MODEL_CHOICE_DESTINATION_CONTRACT, MODEL_CHOICE_DESTINATION_CONTRACT_14, MODEL_CHOICE_DESTINATION_CONTRACT_15]),
  agentPrincipal: principal,
  revision: z.number().int().min(0).max(Number.MAX_SAFE_INTEGER),
  policyDigest: digest,
  recommended: ModelRecommendedChoiceSchema,
  choices: z.array(ModelDestinationChoiceSchema).max(65),
  dailyCap: ModelDailyCapSchema,
  spend: ModelDailySpendSchema,
}).strict().superRefine((value, ctx) => {
  if (value.profile !== MODEL_CHOICE_DESTINATION_CONTRACT_15
    && value.choices.some(choice => choice.destination === "cloud" && choice.source === "chatgpt_plan")) {
    ctx.addIssue({ code: "custom", message: "relay_profile_required", path: ["profile"] });
  }
  const destinations = value.choices.map(choice => choice.destination);
  if (new Set(destinations).size !== destinations.length) {
    ctx.addIssue({ code: "custom", message: "duplicate_destination", path: ["choices"] });
  }

  const cap = BigInt(value.dailyCap.dailyProtons);
  const used = BigInt(value.spend.usedProtons);
  const warningThreshold = (cap * BigInt(MODEL_DAILY_CAP.warningPercent) + 99n) / 100n;
  const expectedState = cap === 0n
    ? "normal"
    : used >= cap
      ? "exhausted"
      : used >= warningThreshold
        ? "warning"
        : "normal";
  if (value.spend.state !== expectedState) {
    ctx.addIssue({ code: "custom", message: "daily_spend_state_mismatch", path: ["spend", "state"] });
  }
}));
export type ModelDestinationSnapshot = z.infer<typeof ModelDestinationSnapshotSchema>;

export const MODEL_DAILY_CAP_STATES = ["available", "warned", "exhausted"] as const;
export type ModelDailyCapState = (typeof MODEL_DAILY_CAP_STATES)[number];
export const MODEL_DAILY_CAP_EVENTS = ["cross_80_percent", "call_finishes_past_100_percent", "day_reset"] as const;
export type ModelDailyCapEvent = (typeof MODEL_DAILY_CAP_EVENTS)[number];

const MODEL_DAILY_CAP_TRANSITIONS: Readonly<Record<
  ModelDailyCapState,
  Partial<Record<ModelDailyCapEvent, ModelDailyCapState>>
>> = {
  available: {
    cross_80_percent: "warned",
    call_finishes_past_100_percent: "exhausted",
    day_reset: "available",
  },
  warned: { call_finishes_past_100_percent: "exhausted", day_reset: "available" },
  exhausted: { day_reset: "available" },
};

export function modelDailyCapStep(state: ModelDailyCapState, event: ModelDailyCapEvent): ModelDailyCapState | null {
  return MODEL_DAILY_CAP_TRANSITIONS[state][event] ?? null;
}

/** Normalize legacy account data without reinterpreting malformed v2 content. */
export function parseModelChoice(input: unknown): ModelChoice {
  const parsed = ModelChoiceSchema.parse(input);
  return "v" in parsed ? parsed : { v: 2, source: "atum", model: parsed.model };
}
