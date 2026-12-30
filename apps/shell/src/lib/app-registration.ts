import "server-only";

import { createHash } from "node:crypto";
import { z } from "zod";
import {
  AgentSourceKindSchema,
  AgentSourceOperationRefSchema,
  AgentSourceTagListSchema,
  AppAboutSchema,
  AppAccentSchema,
  AppAffiliationSchema,
  AppIntakeOriginSchema,
  AppIntakeProfileSchema,
  AppLocalizedCopySchema,
  AppSlugSchema,
  AppSurfaceDeclarationShape,
  CapabilityNameSchema,
  IOS_COMMERCE_ROUTE_IDS,
  MemoryCategorySchema,
  canonicalJson,
  isIosCommerceRoute,
  validateAppSurfaceDeclaration,
} from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";

export { IOS_COMMERCE_ROUTE_IDS, isIosCommerceRoute };

import bundledRegistrations from "./app-registrations.json" with { type: "json" };
import { checkBundledRegistrations, type ApprovalProblem } from "./app-registration-approvals.ts";
import {
  I1A_SPECIALIST_CONFIG_FIELDS,
  appRegistrationGlyphIssues,
  hasPrivateAgentSources,
  stagedSpecialistConfigDiffs,
} from "./app-registry-admission.ts";
// A cycle by design (plan 2.5): app-registry.ts imports this file for the schema and the
// bundled entries. Neither file may read the other's exports while it is being evaluated.
import { appRegistrationResolution, resolveVerifiedApp } from "./app-registry.ts";
import type { SpecialistConfig } from "./specialists/config";

// The G8, G9 and glyph admission checks live in `app-registry-admission.ts`, shared with the registry
// promotion tool. They are re-exported here so every existing importer is unchanged.
export { I1A_SPECIALIST_CONFIG_FIELDS, appRegistrationGlyphIssues, stagedSpecialistConfigDiffs };

// Validate without transforming legacy digest bytes (in particular whitespace).
const copy = z.string().min(1).max(1000).refine(value => value.trim().length > 0);
const localized = z.object({ vi: copy, en: copy }).strict();
const httpsEndpoint = z.string().url().refine(value => {
  const url = new URL(value);
  return url.protocol === "https:" && !url.username && !url.password && !url.search && !url.hash;
});
const origin = httpsEndpoint.refine(value => new URL(value).origin === value);
const historySource = z.object({
  id: z.string().regex(/^[a-z][a-z0-9_-]{0,63}$/u),
  label: localized,
}).strict();
const historyPath = z.string().regex(/^\/api\/atum\/[a-z0-9/_-]+$/u).max(255);
const field = z.object({
  name: z.enum(["preferred_name", "dob", "birth_time", "birth_city", "gender"]),
  type: z.enum(["text", "date", "time", "select"]),
  options: z.array(z.object({ value: z.string(), label: localized }).strict()).optional(),
}).strict();
const agentSourceTemplate = z.object({
  id: z.string().regex(/^[a-z0-9][a-z0-9._:-]{0,63}$/u),
  kind: AgentSourceKindSchema,
  authority: z.literal("matrix_owner_room"),
  optOutGate: z.literal("team_spaces"),
  revision: z.number().int().positive().max(Number.MAX_SAFE_INTEGER),
  readCapabilities: z.array(z.object({
    operationRef: AgentSourceOperationRefSchema,
    backgroundSafe: z.boolean(),
  }).strict()).min(1).max(32),
  scan: z.object({
    operationRef: AgentSourceOperationRefSchema,
    cursorSemantics: z.literal("opaque-v1"),
  }).strict(),
  provenanceTags: AgentSourceTagListSchema,
  policyTags: AgentSourceTagListSchema,
}).strict().superRefine((value, context) => {
  const operations = value.readCapabilities.map(capability => capability.operationRef);
  if (new Set(operations).size !== operations.length) {
    context.addIssue({ code: "custom", path: ["readCapabilities"], message: "source operations must be unique" });
  }
  if (!operations.includes(value.scan.operationRef)) {
    context.addIssue({ code: "custom", path: ["scan", "operationRef"], message: "scan operation must be readable" });
  }
});

/** Operator-reviewed data, never a provider's self-authorizing HTTP response. */
export const AppRegistrationSchema = z.object({
  appId: z.string().uuid(),
  // Optional with no parser defaults: existing approved digests remain exact.
  // Adding/changing these fields requires a newly approved registration digest.
  presentation: z.object({
    name: AppLocalizedCopySchema.optional(),
    subtitle: AppLocalizedCopySchema.nullable().optional(),
    description: AppLocalizedCopySchema.nullable().optional(),
    accent: AppAccentSchema.nullable().optional(),
    affiliation: AppAffiliationSchema.nullable().optional(),
    roster_default: z.boolean().optional(),
    about: AppAboutSchema.optional(),
  }).strict().optional(),
  specialist: z.object({
    id: AppSlugSchema, name: copy.refine(value => value.length <= 120), subtitle: localized.nullable(),
    status: z.enum(["live", "coming_soon"]), accent: z.string().nullable(), verified: z.boolean(),
    rosterOrder: z.number().int().nonnegative().max(2147483647), avatar: z.string().nullable(), avatarSrc: z.string().nullable().optional(),
    intake: z.object({ fields: z.array(field).max(32) }).strict().optional(),
    protocolCapabilities: z.array(CapabilityNameSchema).max(32),
    sharedMemoryCategories: z.array(MemoryCategorySchema).max(16),
    bio: z.object({ description: localized, capabilities: z.tuple([localized, localized, localized]) }).strict().optional(),
  }).strict(),
  artifactAccess: z.enum(["action_resource", "linked_subject"]),
  ordinaryProfile: z.enum(["atum.turn/1", "atum.turn-memory/1", "atum.turn-memory/2"]).nullable(),
  memoryContext: z.enum(["consented", "not_supplied"]),
  connection: z.object({ authorizeUrl: httpsEndpoint }).strict().nullable(),
  surface: z.object({
    web_origin: origin,
    ...AppSurfaceDeclarationShape,
  }).strict().nullable(),
  intake_profile: AppIntakeProfileSchema.optional(),
  history: z.object({
    path: historyPath,
    disclosureVersion: z.number().int().min(2).max(2_147_483_647),
    sources: z.array(historySource).min(1).max(16),
  }).strict().nullable().optional(),
  /** Operator-reviewed private source declarations. The host supplies live owner/room bindings. */
  agentSources: z.array(agentSourceTemplate).max(16).optional(),
}).strict().superRefine((entry, ctx) => {
  if (entry.memoryContext === "consented" && entry.ordinaryProfile !== "atum.turn-memory/1") {
    ctx.addIssue({ code: "custom", message: "consented memory requires the pairwise Turn profile" });
  }
  if (entry.intake_profile && (!entry.connection || !entry.surface
    || !AppIntakeOriginSchema.safeParse(entry.surface.web_origin).success)) {
    ctx.addIssue({ code: "custom", path: ["intake_profile"], message: "intake requires a connected HTTPS app surface" });
  }
  if (entry.history && (!entry.connection || !entry.surface)) {
    ctx.addIssue({ code: "custom", message: "history requires a connected app surface" });
  }
  if (entry.history && new Set(entry.history.sources.map((source) => source.id)).size !== entry.history.sources.length) {
    ctx.addIssue({ code: "custom", message: "history source ids must be unique" });
  }
  if (entry.agentSources && new Set(entry.agentSources.map(source => source.id)).size !== entry.agentSources.length) {
    ctx.addIssue({ code: "custom", message: "agent source ids must be unique" });
  }
  if (entry.surface) {
    validateAppSurfaceDeclaration(entry.surface, ctx, ["surface"]);
  }
});
export type AppRegistration = z.infer<typeof AppRegistrationSchema>;

const registrationsSchema = z.array(AppRegistrationSchema).max(100).superRefine((entries, ctx) => {
  if (new Set(entries.map(entry => entry.specialist.id)).size !== entries.length
    || new Set(entries.map(entry => entry.appId)).size !== entries.length) {
    ctx.addIssue({ code: "custom", message: "registration identities must be unique" });
  }
});

export type StagedRegistrationIssueCode =
  | "invalid_staged_entry"
  | "duplicate_staged_entry"
  | "staged_unknown_slug"
  | "staged_app_id_mismatch"
  | "staged_digest_equals_active"
  | "staged_agent_sources_forbidden"
  | "staged_specialist_config_mismatch";

export interface StagedRegistrationIssue {
  slug: string;
  code: StagedRegistrationIssueCode;
  message: string;
}

/**
 * Pure validator enforcing P3 guardrails G2, G3, G8, and G9 over a candidate
 * staged registrations array against the active registrations list.
 */
export function validateStagedAppRegistrations(
  activeEntries: readonly AppRegistration[],
  rawStaged: unknown,
): { entries: AppRegistration[]; issues: StagedRegistrationIssue[] } {
  if (!Array.isArray(rawStaged)) {
    return {
      entries: [],
      issues: [{ slug: "*", code: "invalid_staged_entry", message: "app-registrations.staged.json must be a JSON array" }],
    };
  }
  if (rawStaged.length > 100) {
    return {
      entries: [],
      issues: [{ slug: "*", code: "invalid_staged_entry", message: "app-registrations.staged.json exceeds 100 entries" }],
    };
  }
  const activeBySlug = new Map(activeEntries.map(entry => [entry.specialist.id, entry]));
  const seenSlugs = new Set<string>();
  const seenAppIds = new Set<string>();
  const validEntries: AppRegistration[] = [];
  const issues: StagedRegistrationIssue[] = [];

  for (let index = 0; index < rawStaged.length; index++) {
    const raw = rawStaged[index];
    const rawSlug = raw && typeof raw === "object" && !Array.isArray(raw)
      && typeof (raw as { specialist?: { id?: unknown } }).specialist?.id === "string"
      ? (raw as { specialist: { id: string } }).specialist.id
      : `#${index}`;

    // G8: private agentSources are strictly refused in app-registrations.staged.json.
    if (hasPrivateAgentSources(raw)) {
      issues.push({
        slug: rawSlug,
        code: "staged_agent_sources_forbidden",
        message: `${rawSlug}: staged registrations must not include private agentSources (Guardrail G8)`,
      });
      continue;
    }

    const parsed = AppRegistrationSchema.safeParse(raw);
    if (!parsed.success) {
      issues.push({
        slug: rawSlug,
        code: "invalid_staged_entry",
        message: `${rawSlug}: invalid staged registration (${parsed.error.issues.map(i => `${i.path.join(".") || "root"}: ${i.message}`).join("; ")})`,
      });
      continue;
    }

    const entry = parsed.data;
    const slug = entry.specialist.id;

    // G3: at most one staged entry per app (unique slug and unique appId).
    if (seenSlugs.has(slug) || seenAppIds.has(entry.appId)) {
      issues.push({
        slug,
        code: "duplicate_staged_entry",
        message: `${slug}: at most one staged registration is allowed per app (Guardrail G3)`,
      });
      continue;
    }
    seenSlugs.add(slug);
    seenAppIds.add(entry.appId);

    // G2: exact same slug and appId as an active entry in app-registrations.json.
    const active = activeBySlug.get(slug);
    if (!active) {
      issues.push({
        slug,
        code: "staged_unknown_slug",
        message: `${slug}: staged entry has no matching active entry in app-registrations.json (Guardrail G2)`,
      });
      continue;
    }
    if (entry.appId !== active.appId) {
      issues.push({
        slug,
        code: "staged_app_id_mismatch",
        message: `${slug}: staged appId ${entry.appId} differs from active appId ${active.appId} (Guardrail G2)`,
      });
      continue;
    }

    // G3: staged digest must differ from active digest.
    if (appRegistrationDigest(entry) === appRegistrationDigest(active)) {
      issues.push({
        slug,
        code: "staged_digest_equals_active",
        message: `${slug}: staged registration digest equals the active registration digest (Guardrail G3)`,
      });
      continue;
    }

    // G9: specialist fields consumed by I1A-pinned specialists/config.ts must be deeply identical.
    const specialistDiffs = stagedSpecialistConfigDiffs(active, entry);
    if (specialistDiffs.length > 0) {
      issues.push({
        slug,
        code: "staged_specialist_config_mismatch",
        message: `${slug}: staged entry differs from active entry on I1A-pinned specialist config fields (${specialistDiffs.join(", ")}); promote via a separately reviewed lock change, not P3 staging (Guardrail G9)`,
      });
      continue;
    }

    validEntries.push(entry);
  }

  return { entries: validEntries, issues };
}

export function parseStagedAppRegistrations(
  activeEntries: readonly AppRegistration[],
  rawStaged: unknown,
): AppRegistration[] {
  const { entries, issues } = validateStagedAppRegistrations(activeEntries, rawStaged);
  if (issues.length > 0) {
    throw new Error(`Invalid staged app registrations: ${issues.map(issue => `[${issue.code}] ${issue.message}`).join("; ")}`);
  }
  return entries;
}

export interface CompleteBundledRegistrationsResult {
  activeEntries: AppRegistration[];
  stagedEntries: AppRegistration[];
  activeIssues: string[];
  stagedIssues: StagedRegistrationIssue[];
  approvalProblems: ApprovalProblem[];
  glyphIssues: string[];
  ok: boolean;
}

/**
 * Single authoritative active+staged bundle validator shared by required CI
 * (`app-registration-approvals.test.ts`), the operator check CLI
 * (`scripts/app-registration.mjs --check`), and deployed-Shell staged proof
 * (`scripts/app-promote.mjs`). Enforces schema validity, Guardrails G2/G3/G4/G8/G9,
 * symmetric approvals, and shared glyph vocabulary on BOTH active and staged entries.
 */
export function validateCompleteBundledRegistrations(input: {
  rawActive: unknown;
  rawStaged: unknown;
  approvals: unknown;
  ignoreStaged?: boolean;
}): CompleteBundledRegistrationsResult {
  const parsedActive = registrationsSchema.safeParse(input.rawActive);
  if (!parsedActive.success) {
    return {
      activeEntries: [],
      stagedEntries: [],
      activeIssues: parsedActive.error.issues.map(issue => `${issue.path.join(".") || "root"}: ${issue.message}`),
      stagedIssues: [],
      approvalProblems: [],
      glyphIssues: [],
      ok: false,
    };
  }
  const activeEntries = parsedActive.data;
  const ignoreStaged = input.ignoreStaged === true;
  const stagedValidation = ignoreStaged
    ? { entries: [] as AppRegistration[], issues: [] as StagedRegistrationIssue[] }
    : validateStagedAppRegistrations(activeEntries, input.rawStaged);
  const stagedEntries = stagedValidation.entries;
  const stagedIssues = stagedValidation.issues;

  const approvalProblems = checkBundledRegistrations(
    activeEntries.map(entry => ({
      slug: entry.specialist.id,
      appId: entry.appId,
      digest: appRegistrationDigest(entry),
    })),
    input.approvals,
    stagedEntries.map(entry => ({
      slug: entry.specialist.id,
      appId: entry.appId,
      digest: appRegistrationDigest(entry),
    })),
    { ignoreStaged },
  );

  const glyphIssues = [
    ...activeEntries.flatMap(entry => appRegistrationGlyphIssues(entry)),
    ...stagedEntries.flatMap(entry => appRegistrationGlyphIssues(entry).map(issue => `[staged] ${issue}`)),
  ];

  return {
    activeEntries,
    stagedEntries,
    activeIssues: [],
    stagedIssues,
    approvalProblems,
    glyphIssues,
    ok: stagedIssues.length === 0 && approvalProblems.length === 0 && glyphIssues.length === 0,
  };
}

/** Guardrail G5 presence check: even an empty or whitespace string counts as defined. */
export function hasAppRegistrationsOverride(
  environment: Record<string, string | undefined> = process.env,
): boolean {
  return Object.hasOwn(environment, "ATUM_APP_REGISTRATIONS_JSON")
    && environment.ATUM_APP_REGISTRATIONS_JSON !== undefined;
}

/** Lazy loader for `app-registrations.staged.json`; never touched when an override is defined (Guardrail G5). */
async function loadBundledStagedRegistrations(): Promise<unknown> {
  const mod = await import("./app-registrations.staged.json", { with: { type: "json" } });
  return mod.default;
}

/** A deployment may supply its reviewed data as JSON; invalid data is an error, never a fallback. */
export function appRegistrations(environment: Record<string, string | undefined> = process.env): AppRegistration[] {
  return registrationsSchema.parse(!hasAppRegistrationsOverride(environment)
    ? bundledRegistrations : JSON.parse(environment.ATUM_APP_REGISTRATIONS_JSON!));
}

/**
 * Bundled staged successor entries (Slice P3).
 * Guardrail G5: when `ATUM_APP_REGISTRATIONS_JSON` is set, `app-registrations.staged.json`
 * is never loaded and zero staged entries are returned.
 */
export async function stagedAppRegistrations(
  environment: Record<string, string | undefined> = process.env,
  rawStaged?: unknown,
): Promise<AppRegistration[]> {
  if (hasAppRegistrationsOverride(environment)) return [];
  const activeEntries = appRegistrations(environment);
  const stagedPayload = rawStaged === undefined ? await loadBundledStagedRegistrations() : rawStaged;
  return parseStagedAppRegistrations(activeEntries, stagedPayload);
}

export function configuredAppRegistration(slug: string, environment: Record<string, string | undefined> = process.env) {
  return appRegistrations(environment).find(entry => entry.specialist.id === slug.trim().toLowerCase()) ?? null;
}

export async function configuredStagedAppRegistration(
  slug: string,
  environment: Record<string, string | undefined> = process.env,
  rawStaged?: unknown,
): Promise<AppRegistration | null> {
  return (await stagedAppRegistrations(environment, rawStaged))
    .find(entry => entry.specialist.id === slug.trim().toLowerCase()) ?? null;
}
export function appRegistrationDigest(entry: AppRegistration): string {
  // `manifest_digest` is the frozen public app-version approval seam. Private agent-source
  // declarations are separately trusted host data and must not silently invalidate an app's
  // active public version or expand the public app catalog.
  const { agentSources: _agentSources, ...publicRegistration } = AppRegistrationSchema.parse(entry);
  return createHash("sha256").update(canonicalJson(publicRegistration)).digest("hex");
}
/** The platform's own tier for an app (atum.apps.verification_tier, 0012), never registration bytes. */
export type AppVerificationTier = "unverified" | "verified" | "official";
export type AppRegistrationResolution =
  | { status: "ready"; registration: AppRegistration; specialist: SpecialistConfig; appId: string; appVersionId: string; roomProfile: string | null; advisoryProfile: string | null; runtimeKind: "remote" | "internal"; verificationTier: AppVerificationTier }
  | { status: "not_found" | "feature_unavailable" | "temporarily_unavailable" };

/**
 * The one capability lookup every caller uses. A thin wrapper over `resolveVerifiedApp`
 * (app-registry.ts), where `ATUM_APP_REGISTRY_MODE` decides whether the bundled rule or the
 * database-backed registry answers (plug-and-play plan 2.5). With the mode `off`, the
 * default, the bundled rule is unchanged. The name, the parameters and the result type are
 * frozen: the I1A-pinned `specialists/dispatch.ts` calls this.
 */
export async function resolveAppRegistration(
  slug: string, service: SupabaseClient, environment: Record<string, string | undefined> = process.env,
): Promise<AppRegistrationResolution> {
  return appRegistrationResolution(await resolveVerifiedApp(slug, service, environment));
}
