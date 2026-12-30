import "server-only";

import { createHash } from "node:crypto";
import { AppSlugSchema, canonicalJson } from "@atum/protocol";
import type { SupabaseClient } from "@supabase/supabase-js";

import bundledLegacyAllowlist from "./app-registry-legacy-tuples.json" with { type: "json" };
import { logCatalogOmitted, type CatalogOmissionReason } from "./app-catalog-omission.ts";
// A cycle by design (plan 2.5): app-registration.ts wraps `resolveVerifiedApp`. Its exports
// are read inside functions only, never while this file is being evaluated.
import {
  AppRegistrationSchema,
  appRegistrationDigest,
  appRegistrations,
  configuredAppRegistration,
  configuredStagedAppRegistration,
  type AppRegistration,
  type AppRegistrationResolution,
} from "./app-registration.ts";
import {
  recordAppRegistryShadow,
  type AppRegistryShadowComparison,
  type AppRegistryShadowEntryPoint,
} from "./app-registry-shadow.ts";
import {
  APP_REGISTRATION_APPROVAL_PROFILE,
  AppRegistryLegacyAllowlistSchema,
  AppRegistryTupleSchema,
  AppVersionDeclarationsSchema,
  appVersionDeclarationsDigest,
  canonicalAppVersionDeclarations,
  legacyAllowlistDecision,
  parseAppRegistryTrustConfig,
  verifyAppRegistrationApproval,
  type AppRegistrationApprovalRow,
  type AppRegistryTrustConfig,
  type AppRegistryTuple,
} from "./app-registry-statement.ts";
import type { SpecialistConfig } from "./specialists/config";

/**
 * The database-backed app registry resolver (plug-and-play plan 2.5, slice B2).
 *
 * `ATUM_APP_REGISTRY_MODE` is one cutover control for the whole deployment:
 *
 * - `off` (the default, also when unset): the bundled rule in app-registration.ts,
 *   unchanged, with no registry call.
 * - `shadow`: serves the bundled result, and also computes the registry result with
 *   no fallback and records the comparison (app-registry-shadow.ts).
 * - `enforce`: serves the registry result. There is no per-request fallback to the
 *   bundle: a missing, withdrawn or invalid approval is a refusal.
 *
 * Any other value is a configuration error and fails closed: every resolution is
 * `temporarily_unavailable` with reason `registry_mode_invalid`.
 *
 * A registry resolution is one `atum.app_registry_resolve` read. Everything that is
 * verified and everything that is then served (the registration document, the runtime
 * tuple, and the launch, network and panel projections) comes from that one snapshot.
 * A failed read is `temporarily_unavailable`; an outage is never a denial.
 */

export const APP_REGISTRY_MODES = ["off", "shadow", "enforce"] as const;
export type AppRegistryMode = (typeof APP_REGISTRY_MODES)[number];

type Environment = Record<string, string | undefined>;

/** Unset is `off`. Anything but the three exact values, the empty string included, is `invalid`. */
export function appRegistryMode(environment: Environment = process.env): AppRegistryMode | "invalid" {
  const value = environment.ATUM_APP_REGISTRY_MODE;
  if (value === undefined) return "off";
  return value === "off" || value === "shadow" || value === "enforce" ? value : "invalid";
}

// ---------------------------------------------------------------------------
// Result types
// ---------------------------------------------------------------------------

type ReadyRegistration = Extract<AppRegistrationResolution, { status: "ready" }>;
type RefusedStatus = Exclude<AppRegistrationResolution["status"], "ready">;

export type AppRegistrySource = "db_approval" | "legacy_allowlist";

/** A launch, network or panel projection exactly as its declaration function returns it, or `null` for none. */
export type ServedDeclaration = Record<string, unknown> | null;
export type ServedDeclarationKind = "launch" | "network" | "panel";

/** What one verified registry read authorizes, for the callers that serve or call it. */
export interface VerifiedAppBinding {
  source: AppRegistrySource;
  /** The ten fields the approval (or the legacy allowlist) binds, built from the live rows. */
  tuple: AppRegistryTuple;
  /** The accepted approval generation; `null` for a legacy-allowlisted version, which has none. */
  approval: {
    approvalId: string;
    generation: number;
    keyId: string;
    keyState: "signing" | "verify_only";
    statementSha256: string;
  } | null;
  /**
   * The served projections from the same snapshot, each already checked against the
   * verified declarations. `null` means not enabled. A caller serves these and must not
   * read the declaration functions again (binding at use, P0-1).
   */
  served: Record<ServedDeclarationKind, ServedDeclaration>;
}

/** The registry's own answer for one slug, with no fallback to the bundle. */
export type RegistryOutcome =
  | (ReadyRegistration & { verified: VerifiedAppBinding })
  | {
    status: RefusedStatus;
    /** The closed reason; `null` only for `not_found`. */
    reason: CatalogOmissionReason | null;
    /** The slug to name in a log line once the bundle or the database confirmed it; never raw request text. */
    slug: string | null;
    /** The pin the read observed before it was refused, for shadow evidence. */
    observed: { appVersionId: string | null; manifestDigest: string | null } | null;
  };

/**
 * `resolveAppRegistration`'s result plus what the registry verified.
 *
 * - `off`: `verified` and `shadow` are `null`.
 * - `shadow`: the bundled result is served, so `verified` is `null`; `shadow` is the
 *   registry's own outcome for the callers that record more evidence.
 * - `enforce`: a ready result always carries `verified`.
 */
export type VerifiedAppResolution =
  | (ReadyRegistration & {
    mode: AppRegistryMode;
    /** `manifest_digest` of the pinned version that was served. */
    manifestDigest: string;
    verified: VerifiedAppBinding | null;
    shadow: RegistryOutcome | null;
  })
  | {
    status: RefusedStatus;
    mode: AppRegistryMode | "invalid";
    reason: CatalogOmissionReason | null;
    shadow: RegistryOutcome | null;
  };

/** Exactly the frozen `resolveAppRegistration` result: nothing the registry added survives. */
export function appRegistrationResolution(resolved: VerifiedAppResolution): AppRegistrationResolution {
  if (resolved.status !== "ready") return { status: resolved.status };
  const { mode: _mode, manifestDigest: _manifestDigest, verified: _verified, shadow: _shadow, ...ready } = resolved;
  return ready;
}

export interface ResolveVerifiedAppOptions {
  /** Clock for the legacy allowlist's `not_after`. */
  now?: Date;
  /** Test seam: replaces `app-registry-legacy-tuples.json`. */
  legacyAllowlist?: unknown;
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

const record = (value: unknown): Record<string, unknown> | null =>
  value !== null && typeof value === "object" && !Array.isArray(value) ? value as Record<string, unknown> : null;
const text = (value: unknown): string | null => (typeof value === "string" ? value : null);
const sha256 = (value: string): string => createHash("sha256").update(value, "utf8").digest("hex");
const byCodeUnit = (left: string, right: string): number => (left < right ? -1 : left > right ? 1 : 0);

function refused(
  status: RefusedStatus, reason: CatalogOmissionReason | null, slug: string | null = null,
  observed: { appVersionId: string | null; manifestDigest: string | null } | null = null,
): RegistryOutcome {
  return { status, reason, slug, observed };
}

// ---------------------------------------------------------------------------
// The bundled rule (mode `off`)
// ---------------------------------------------------------------------------

/** The bundled resolution with what the wrapper drops: the closed refusal reason and the matched pin's digest. */
export type BundledAppResolution = {
  resolution: AppRegistrationResolution;
  reason: CatalogOmissionReason | null;
  manifestDigest: string | null;
  observedVersionId?: string | null;
};

/**
 * The bundled entry a pinned `manifest_digest` selects, or `null`.
 * A P3 staged successor entry matches ONLY its own exact digest (never derived),
 * and exact staged match takes precedence over the active intake-derived fallback
 * so an explicit staged entry removing intake_profile is never shadowed by active
 * private fields (Guardrail G6).
 */
function selectBundledRegistration(
  configured: AppRegistration, staged: AppRegistration | null, manifestDigest: unknown,
): AppRegistration | null {
  const { intake_profile, ...legacy } = configured;
  return manifestDigest === appRegistrationDigest(configured) ? configured
    : staged !== null && manifestDigest === appRegistrationDigest(staged) ? staged
    : intake_profile !== undefined && manifestDigest === appRegistrationDigest(legacy) ? legacy
    : null;
}

/**
 * The bundled rule: two queries, the bundled entry, exact staged precedence, the
 * override and the intake-less match. This is the whole `ATUM_APP_REGISTRY_MODE=off`
 * path, moved here unchanged from `resolveAppRegistration`, and it makes no registry
 * call. `resolveVerifiedApp` serves it in `off` and `shadow`.
 */
async function resolveBundledAppRegistration(
  slug: string, service: SupabaseClient, environment: Environment,
): Promise<BundledAppResolution> {
  // A refusal is never silent: each one names the registered app and a closed reason (see app-catalog-omission).
  let registeredSlug: string | null = null;
  let observedVersionId: string | null = null;
  let manifestDigest: string | null = null;
  const refuse = (status: "feature_unavailable" | "temporarily_unavailable", reason: CatalogOmissionReason): BundledAppResolution => {
    logCatalogOmitted(registeredSlug, reason);
    return { resolution: { status }, reason, manifestDigest, observedVersionId };
  };
  try {
    const configured = configuredAppRegistration(slug, environment);
    if (!configured) return { resolution: { status: "not_found" }, reason: null, manifestDigest: null };
    const staged = await configuredStagedAppRegistration(slug, environment);
    registeredSlug = configured.specialist.id;
    const { data: app, error } = await service.schema("atum").from("apps")
      .select("id, slug, status, active_version_id, room_context_profile, advisory_context_profile, verification_tier")
      .eq("slug", configured.specialist.id).maybeSingle();
    if (error) return refuse("temporarily_unavailable", "lookup_failed");
    if (!app) return refuse("feature_unavailable", "app_missing");
    if (app.id !== configured.appId) return refuse("feature_unavailable", "app_id_mismatch");
    observedVersionId = text(app.active_version_id);
    if (app.status !== "active") return refuse("feature_unavailable", "app_inactive");
    if (!app.active_version_id) return refuse("feature_unavailable", "no_active_version");
    const { data: version, error: versionError } = await service.schema("atum").from("app_versions")
      .select("id, app_id, status, conformance_status, manifest_digest, runtime_kind")
      .eq("id", app.active_version_id).maybeSingle();
    if (versionError) return refuse("temporarily_unavailable", "lookup_failed");
    if (!version) return refuse("feature_unavailable", "version_missing");
    if (!["remote", "internal"].includes(version.runtime_kind)) return refuse("feature_unavailable", "runtime_kind_invalid");
    if (version.id !== app.active_version_id || version.app_id !== app.id) return refuse("feature_unavailable", "version_mismatch");
    manifestDigest = text(version.manifest_digest);
    if (version.status !== "approved") return refuse("feature_unavailable", "version_not_approved");
    if (version.conformance_status !== "passed") return refuse("feature_unavailable", "conformance_not_passed");
    const registration = selectBundledRegistration(configured, staged, version.manifest_digest);
    if (!registration) return refuse("feature_unavailable", "fingerprint_mismatch");
    return { reason: null, manifestDigest: version.manifest_digest, resolution: { status: "ready", registration, specialist: registration.specialist as SpecialistConfig,
      appId: app.id, appVersionId: version.id, runtimeKind: version.runtime_kind, roomProfile: app.room_context_profile ?? null,
      advisoryProfile: app.advisory_context_profile ?? null,
      // Anything but the two vouching tiers is unverified: a missing or unknown value never earns a mark.
      verificationTier: app.verification_tier === "official" || app.verification_tier === "verified" ? app.verification_tier : "unverified" } };
  } catch { return refuse("temporarily_unavailable", "lookup_failed"); }
}

// ---------------------------------------------------------------------------
// Declarations bound at use
// ---------------------------------------------------------------------------

const NOT_COMPARABLE = Symbol("not comparable");

/**
 * One spelling of a served projection's binding fields: the fields the manifest
 * serves and `declarations_digest` covers. `null` stays `null`. A value that is not a
 * projection of that kind is `NOT_COMPARABLE`, which equals nothing, itself included.
 */
function servedBinding(kind: ServedDeclarationKind, value: unknown): string | null | typeof NOT_COMPARABLE {
  if (value === null || value === undefined) return null;
  const row = record(value);
  if (!row || typeof row.app_version_id !== "string") return NOT_COMPARABLE;
  try {
    if (kind === "launch") {
      const routes = row.session_route_ids;
      const embed = row.embed ?? null;
      if (typeof row.path !== "string" || !Array.isArray(routes) || routes.some(route => typeof route !== "string")
        || (embed !== null && !record(embed))) return NOT_COMPARABLE;
      return canonicalJson({
        app_version_id: row.app_version_id, path: row.path, profile: row.profile ?? null,
        session_route_ids: routes, embed,
      });
    }
    if (kind === "network") {
      // Validate the whole entries that reach the manifest, not just a subset of each.
      const parsed = AppVersionDeclarationsSchema.shape.network_origins.safeParse(row.network_origins);
      if (!parsed.success) return NOT_COMPARABLE;
      const origins = parsed.data.map(entry => ({
        origin: entry.origin.normalize("NFC"),
        kinds: entry.kinds.map(name => name.normalize("NFC")).sort(byCodeUnit),
      }));
      origins.sort((left, right) => byCodeUnit(left.origin, right.origin));
      return canonicalJson({ app_version_id: row.app_version_id, network_origins: origins });
    }
    if (!record(row.panel)) return NOT_COMPARABLE;
    return canonicalJson({ app_version_id: row.app_version_id, panel: row.panel });
  } catch {
    return NOT_COMPARABLE;
  }
}

/** Whether two served projections of one kind bind the same thing; absence equals only absence. */
export function servedDeclarationEqual(kind: ServedDeclarationKind, left: unknown, right: unknown): boolean {
  const a = servedBinding(kind, left);
  const b = servedBinding(kind, right);
  return a !== NOT_COMPARABLE && b !== NOT_COMPARABLE && a === b;
}

type CanonicalDeclarations = ReturnType<typeof canonicalAppVersionDeclarations>;

/** What a present served projection must equal: the verified declaration in the served rendering, or `null` for none. */
function declaredProjection(kind: ServedDeclarationKind, declarations: CanonicalDeclarations): ServedDeclaration {
  const app_version_id = declarations.app_version_id;
  if (kind === "launch") {
    const launch = declarations.launch;
    return launch && {
      app_version_id, path: launch.path, profile: launch.profile, session_route_ids: launch.session_route_ids,
      // 0403: the served rendering of `embed_host`.
      embed: launch.embed ? { profile: "atum.panel/1", chrome: "host" } : null,
    };
  }
  if (kind === "network") return { app_version_id, network_origins: declarations.network_origins };
  return declarations.panel && { app_version_id, panel: declarations.panel };
}

// ---------------------------------------------------------------------------
// One projection, verified
// ---------------------------------------------------------------------------

function legacyAllowlistOf(options: ResolveVerifiedAppOptions) {
  return AppRegistryLegacyAllowlistSchema.safeParse(
    options.legacyAllowlist === undefined ? bundledLegacyAllowlist : options.legacyAllowlist);
}

interface VerifyProjectionInput {
  /** The normalized slug that was asked for. */
  slug: string;
  projection: unknown;
  trust: AppRegistryTrustConfig;
  environment?: Environment;
  options?: ResolveVerifiedAppOptions;
}

/**
 * Verifies one `app_registry_resolve` projection for one slug (plan 2.5 steps 2 to 5,
 * then binding at use). `projection` is `null` when the database has no such app.
 * `atum.app_registry_active()` returns the same projection per app, so a listing
 * verifies each of its rows with this function. Never throws: unreadable bundled
 * configuration is a failed read, as it is for the bundled rule.
 */
export async function verifyAppRegistryProjection(input: VerifyProjectionInput): Promise<RegistryOutcome> {
  try {
    return await verifyProjection(input);
  } catch {
    return refused("temporarily_unavailable", "lookup_failed");
  }
}

async function verifyProjection(input: VerifyProjectionInput): Promise<RegistryOutcome> {
  const { slug, trust } = input;
  const environment = input.environment ?? process.env;
  const options = input.options ?? {};
  // A bundled entry for the slug, if one exists, must agree with the database on the app id.
  const configured = configuredAppRegistration(slug, environment);
  let known: string | null = configured?.specialist.id ?? null;

  if (input.projection === null) {
    return configured ? refused("feature_unavailable", "app_missing", known) : refused("not_found", null);
  }

  // Shape first. A projection this reader cannot interpret is a failed read, not a denial.
  const projection = record(input.projection);
  const app = record(projection?.app);
  const served = record(projection?.served);
  const failedRead = () => refused("temporarily_unavailable", "lookup_failed", known);
  if (!projection || !app || !served || typeof app.id !== "string" || app.slug !== slug) return failedRead();
  const version = projection.version === null ? null : record(projection.version);
  const approval = projection.approval === null ? null : record(projection.approval);
  const generations = projection.approval_generations;
  if ((projection.version !== null && !version) || (projection.approval !== null && !approval)
    || (projection.document !== null && typeof projection.document !== "string")
    || typeof generations !== "number" || !Number.isSafeInteger(generations) || generations < 0
    || (approval !== null && !("withdrawal" in approval))) return failedRead();
  known = slug;
  const refuse = (reason: CatalogOmissionReason, status: RefusedStatus = "feature_unavailable") => refused(status, reason, known, {
    appVersionId: text(app.active_version_id), manifestDigest: text(version?.manifest_digest),
  });

  // Step 2: the existing checks, in the existing order, with the existing reasons.
  if (configured && app.id !== configured.appId) return refuse("app_id_mismatch");
  if (app.status !== "active") return refuse("app_inactive");
  if (!app.active_version_id) return refuse("no_active_version");
  if (!version) return refuse("version_missing");
  if (version.runtime_kind !== "remote" && version.runtime_kind !== "internal") return refuse("runtime_kind_invalid");
  if (version.id !== app.active_version_id || version.app_id !== app.id) return refuse("version_mismatch");
  if (version.status !== "approved") return refuse("version_not_approved");
  if (version.conformance_status !== "passed") return refuse("conformance_not_passed");

  // Step 3: the stored document is the pinned digest's bytes and names this app.
  let document: AppRegistration | null = null;
  if (typeof projection.document === "string") {
    if (sha256(projection.document) !== version.manifest_digest) return refuse("registry_document_invalid");
    let raw: unknown;
    try { raw = JSON.parse(projection.document); } catch { return refuse("registry_document_invalid"); }
    const parsed = AppRegistrationSchema.safeParse(raw);
    if (!parsed.success || appRegistrationDigest(parsed.data) !== version.manifest_digest
      || parsed.data.specialist.id !== slug || parsed.data.appId !== app.id) return refuse("registry_document_invalid");
    document = parsed.data;
  }

  // The live tuple: the ten fields an approval binds, read from the rows that are served.
  let declarations: CanonicalDeclarations | null = null;
  let declarationsDigest: string | null = null;
  const parsedDeclarations = AppVersionDeclarationsSchema.safeParse(projection.declarations);
  if (parsedDeclarations.success && parsedDeclarations.data.app_version_id === version.id) {
    try {
      declarations = canonicalAppVersionDeclarations(parsedDeclarations.data);
      declarationsDigest = appVersionDeclarationsDigest(parsedDeclarations.data);
    } catch { /* not a valid declaration set: nothing can be verified against it */ }
  }
  const tuple = AppRegistryTupleSchema.safeParse({
    slug, app_id: app.id, app_version_id: version.id, manifest_digest: version.manifest_digest,
    runtime_kind: version.runtime_kind, runtime_base_url: version.runtime_base_url,
    protocol_version: version.protocol_version, config_digest: version.config_digest,
    declarations_digest: declarationsDigest, evidence_digest: version.conformance_evidence_digest,
  });

  // Steps 4 and 5. Only the current generation counts; there is no fall-through to an older one.
  let registration: AppRegistration;
  let source: AppRegistrySource;
  let accepted: VerifiedAppBinding["approval"] = null;
  if (approval !== null || generations > 0) {
    if (!document) return refuse("registry_document_invalid");
    if (!approval) return refuse("registry_statement_mismatch");
    if (approval.withdrawal !== null) return refuse("registry_approval_withdrawn");
    if (typeof approval.statement !== "string" || typeof approval.signature !== "string"
      || !tuple.success || !declarations) return refuse("registry_statement_mismatch");
    const verdict = verifyAppRegistrationApproval({
      statement: approval.statement, signature: approval.signature, trust, expected: tuple.data,
      // Row equality is the verifier's: it compares these columns with the signed statement.
      row: approval as unknown as AppRegistrationApprovalRow,
    });
    if (!verdict.ok) return refuse(verdict.reason);
    // 0651 numbers generations per app, but counts approvals per version. A
    // first approval cannot be current if the snapshot already has successors.
    if (generations === 0 || verdict.statement.generation < generations
      || (verdict.statement.supersedes === null) !== (generations === 1)) {
      return refuse("registry_statement_mismatch");
    }
    registration = document;
    source = "db_approval";
    accepted = {
      approvalId: verdict.statement.approval_id, generation: verdict.statement.generation,
      keyId: verdict.statement.key_id, keyState: verdict.keyState, statementSha256: verdict.statementSha256,
    };
  } else {
    // No approval row at all: the reviewed legacy allowlist, or nothing. The registration is
    // the bundled entry the bundled rule would select, so its digest equals the pin.
    const allowlist = legacyAllowlistOf(options);
    const bundled = configured && selectBundledRegistration(
      configured, await configuredStagedAppRegistration(slug, environment), version.manifest_digest);
    if (!bundled || !tuple.success || !declarations || !allowlist.success
      || legacyAllowlistDecision(allowlist.data, trust.project, tuple.data, options.now ?? new Date()) !== "listed") {
      return refuse("registry_approval_missing");
    }
    registration = bundled;
    source = "legacy_allowlist";
  }

  // Binding at use (P0-1): a present served projection is the verified declaration, or nothing is served.
  const servedRows = {} as Record<ServedDeclarationKind, ServedDeclaration>;
  for (const kind of ["launch", "network", "panel"] as const) {
    const row = served[kind];
    if (row != null && !servedDeclarationEqual(kind, row, declaredProjection(kind, declarations))) {
      return refuse("declaration_mismatch", "temporarily_unavailable");
    }
    servedRows[kind] = record(row);
  }

  return {
    status: "ready", registration, specialist: registration.specialist as SpecialistConfig,
    appId: app.id, appVersionId: version.id as string, runtimeKind: version.runtime_kind,
    roomProfile: text(app.room_context_profile), advisoryProfile: text(app.advisory_context_profile),
    // Anything but the two vouching tiers is unverified: a missing or unknown value never earns a mark.
    verificationTier: app.verification_tier === "official" || app.verification_tier === "verified" ? app.verification_tier : "unverified",
    verified: { source, tuple: tuple.data, approval: accepted, served: servedRows },
  };
}

/** The registry's answer for one slug: one read, then verification. Never throws and never falls back. */
async function resolveFromRegistry(
  requested: string, service: SupabaseClient, environment: Environment, options: ResolveVerifiedAppOptions,
): Promise<RegistryOutcome> {
  const trust = parseAppRegistryTrustConfig(environment.ATUM_APP_REGISTRY_TRUST);
  if (!trust.ok) return refused("temporarily_unavailable", trust.reason);
  try {
    // The bundled lookup's normalization, so both rules answer the same question.
    const slug = requested.trim().toLowerCase();
    if (!AppSlugSchema.safeParse(slug).success) return refused("not_found", null);
    const { data, error } = await service.schema("atum").rpc("app_registry_resolve", { p_slug: slug });
    if (error) return refused("temporarily_unavailable", "lookup_failed");
    return await verifyAppRegistryProjection({ slug, projection: data, trust: trust.config, environment, options });
  } catch {
    return refused("temporarily_unavailable", "lookup_failed");
  }
}

// ---------------------------------------------------------------------------
// Shadow evidence
// ---------------------------------------------------------------------------

function publicProjection(registration: AppRegistration): string | null {
  try {
    const { agentSources: _agentSources, ...publicRegistration } = registration;
    return canonicalJson(publicRegistration);
  } catch {
    return null;
  }
}

/**
 * One shadow comparison: the bundled result that was served against the registry's own
 * outcome. Equal means the same status and reason and, when both are ready, the same pinned
 * version, the same `manifest_digest` and the same canonical public projection.
 * `difference` marks a follow-up comparison (runtime, manifest) that found drift.
 */
export function appRegistryShadowComparison(
  slug: string, entryPoint: AppRegistryShadowEntryPoint, bundled: BundledAppResolution, registry: RegistryOutcome,
  difference: string | null = null,
): AppRegistryShadowComparison {
  const served = bundled.resolution;
  const binding = registry.status === "ready" ? registry.verified : null;
  const left = served.status === "ready" ? publicProjection(served.registration) : null;
  const right = registry.status === "ready" ? publicProjection(registry.registration) : null;
  const projectionEqual = served.status === "ready" && registry.status === "ready"
    ? left !== null && left === right : null;
  const sameResolution = served.status === "ready" && registry.status === "ready"
    ? served.appVersionId === registry.appVersionId && bundled.manifestDigest === registry.verified.tuple.manifest_digest
      && projectionEqual === true
    : registry.status !== "ready" && served.status === registry.status && bundled.reason === registry.reason;
  return {
    slug, entryPoint,
    bundled: {
      status: served.status, reason: bundled.reason,
      app_version_id: served.status === "ready" ? served.appVersionId : bundled.observedVersionId ?? null,
      manifest_digest: bundled.manifestDigest,
    },
    db: {
      status: registry.status,
      reason: registry.status === "ready" ? null : registry.reason,
      app_version_id: registry.status === "ready" ? registry.appVersionId : registry.observed?.appVersionId ?? null,
      manifest_digest: binding?.tuple.manifest_digest ?? (registry.status === "ready" ? null : registry.observed?.manifestDigest ?? null),
      source: binding?.source ?? null,
      key_id: binding?.approval?.keyId ?? null,
      generation: binding?.approval?.generation ?? null,
      runtime_url_sha256: binding?.tuple.runtime_base_url ? sha256(binding.tuple.runtime_base_url) : null,
      declarations_digest: binding?.tuple.declarations_digest ?? null,
    },
    projectionEqual,
    equal: sameResolution && difference === null,
    detail: difference ?? (sameResolution ? null : "resolution"),
  };
}

/**
 * Records a follow-up comparison for a resolution that was served in `shadow`: the
 * runtime row or a declaration read against the registry's snapshot. A no-op in any
 * other mode. `difference` is `null` when the follow-up agreed with the registry.
 */
export function recordAppRegistryShadowFollowUp(
  resolved: VerifiedAppResolution, entryPoint: Extract<AppRegistryShadowEntryPoint, "runtime" | "manifest">,
  difference: string | null,
): void {
  if (resolved.mode !== "shadow" || resolved.status !== "ready" || !resolved.shadow) return;
  const { mode: _mode, manifestDigest, verified: _verified, shadow, ...ready } = resolved;
  recordAppRegistryShadow(appRegistryShadowComparison(
    ready.specialist.id, entryPoint, { resolution: ready, reason: null, manifestDigest }, shadow, difference));
}

// ---------------------------------------------------------------------------
// The resolver
// ---------------------------------------------------------------------------

function servedBundled(
  mode: "off" | "shadow", bundled: BundledAppResolution, shadow: RegistryOutcome | null,
): VerifiedAppResolution {
  const resolution = bundled.resolution;
  if (resolution.status !== "ready") return { status: resolution.status, mode, reason: bundled.reason, shadow };
  // A ready bundled resolution always matched a pinned digest.
  return { ...resolution, mode, manifestDigest: bundled.manifestDigest ?? "", verified: null, shadow };
}

/**
 * Resolves an app for use: `resolveAppRegistration`'s result plus the verified tuple,
 * its source and the served declaration projections. `resolveAppRegistration` is a thin
 * wrapper that drops the additions.
 */
export async function resolveVerifiedApp(
  slug: string, service: SupabaseClient, environment: Environment = process.env,
  options: ResolveVerifiedAppOptions = {},
): Promise<VerifiedAppResolution> {
  const mode = appRegistryMode(environment);
  if (mode === "off") return servedBundled("off", await resolveBundledAppRegistration(slug, service, environment), null);
  if (mode === "invalid") {
    logCatalogOmitted(null, "registry_mode_invalid");
    return { status: "temporarily_unavailable", mode, reason: "registry_mode_invalid", shadow: null };
  }
  // In `shadow` the registry result is computed first, with no fallback, and then the bundled one.
  const registry = await resolveFromRegistry(slug, service, environment, options);
  if (mode === "shadow") {
    const bundled = await resolveBundledAppRegistration(slug, service, environment);
    recordAppRegistryShadow(appRegistryShadowComparison(slug.trim().toLowerCase(), "resolve", bundled, registry));
    return servedBundled("shadow", bundled, registry);
  }
  if (registry.status === "ready") {
    return { ...registry, mode, manifestDigest: registry.verified.tuple.manifest_digest, shadow: null };
  }
  // A refusal is never silent, and in `enforce` it is never papered over by the bundle.
  if (registry.reason !== null) logCatalogOmitted(registry.slug, registry.reason);
  return { status: registry.status, mode, reason: registry.reason, shadow: null };
}

/**
 * Runtime bound at egress (P0-1): the first field on which the row `resolve_app_runtime`
 * returned differs from the verified tuple, or `null`. An internal runtime has a null URL
 * on both sides.
 */
export function verifiedRuntimeDifference(
  tuple: AppRegistryTuple, runtime: Record<string, unknown>,
): "runtime_kind" | "runtime_base_url" | "protocol_version" | "app_version_id" | null {
  if (runtime.runtime_kind !== tuple.runtime_kind) return "runtime_kind";
  if (runtime.runtime_base_url !== tuple.runtime_base_url) return "runtime_base_url";
  if (runtime.protocol_version !== tuple.protocol_version) return "protocol_version";
  if (runtime.app_version_id !== tuple.app_version_id) return "app_version_id";
  return null;
}

// ---------------------------------------------------------------------------
// Identity lookups (plan 2.6)
// ---------------------------------------------------------------------------

/** No caller can collapse an outage into "no such app": the three states are distinct. */
export type AppLookup<T> = { status: "found"; value: T } | { status: "missing" } | { status: "unavailable" };

/**
 * Who an app is, for any app the database knows: disabled, withdrawn and unpinned
 * database-only apps included. Identity is not capability; anything that needs an
 * active, verified registration calls `resolveVerifiedApp`.
 */
export interface AppIdentity {
  appId: string;
  slug: string;
  /** `atum.apps.status`; `null` for a bundled entry with no database row. */
  status: string | null;
  hasPin: boolean;
  source: "database" | "bundled";
}

const IDENTITY_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u;
// 0012 also permits digit-leading identities, even though they cannot be approved as AppSlugSchema.
const DATABASE_SLUG = /^[a-z0-9][a-z0-9-]{1,62}$/u;

async function appIdentity(
  column: "slug" | "id", value: string, service: SupabaseClient, environment: Environment,
): Promise<AppLookup<AppIdentity>> {
  try {
    const { data, error } = await service.schema("atum").from("apps")
      .select("id, slug, status, active_version_id").eq(column, value).maybeSingle();
    if (error) return { status: "unavailable" };
    if (data !== null) {
      const row = record(data);
      if (!row || row[column] !== value || typeof row.id !== "string" || !IDENTITY_UUID.test(row.id)
        || typeof row.slug !== "string" || !DATABASE_SLUG.test(row.slug)
        || (row.status !== "active" && row.status !== "disabled")
        || (row.active_version_id !== null && (typeof row.active_version_id !== "string" || !IDENTITY_UUID.test(row.active_version_id)))) {
        return { status: "unavailable" };
      }
      return { status: "found", value: {
        appId: row.id, slug: row.slug, status: row.status, hasPin: row.active_version_id !== null,
        source: "database",
      } };
    }
    // The bundle answers only where the database has no row; it never overrides one.
    const bundled = appRegistrations(environment)
      .find(entry => (column === "slug" ? entry.specialist.id : entry.appId) === value);
    return bundled
      ? { status: "found", value: { appId: bundled.appId, slug: bundled.specialist.id, status: null, hasPin: false, source: "bundled" } }
      : { status: "missing" };
  } catch {
    return { status: "unavailable" };
  }
}

export async function appIdentityBySlug(
  slug: string, service: SupabaseClient, environment: Environment = process.env,
): Promise<AppLookup<AppIdentity>> {
  if (typeof slug !== "string") return { status: "missing" };
  const normalized = slug.trim().toLowerCase();
  if (!DATABASE_SLUG.test(normalized) && !AppSlugSchema.safeParse(normalized).success) return { status: "missing" };
  return appIdentity("slug", normalized, service, environment);
}

export async function appIdentityById(
  appId: string, service: SupabaseClient, environment: Environment = process.env,
): Promise<AppLookup<AppIdentity>> {
  if (typeof appId !== "string") return { status: "missing" };
  const normalized = appId.trim().toLowerCase();
  if (!IDENTITY_UUID.test(normalized)) return { status: "missing" };
  return appIdentity("id", normalized, service, environment);
}

// ---------------------------------------------------------------------------
// Listing (plan 2.5 "Listing (P1-6)", slice B4)
// ---------------------------------------------------------------------------

/** The catalog wire's entry cap (`@atum/protocol` app-catalog, desktop and iOS readers). */
export const APP_CATALOG_MAX_ENTRIES = 100;
/** A verified snapshot is reused for this long, so a kill reaches listings within it. */
export const APP_REGISTRY_LISTING_FRESH_MS = 15_000;
/** When a read fails, the last snapshot may be served until it is this old; after that the listing is unavailable. */
export const APP_REGISTRY_LISTING_STALE_MS = 60_000;

type ReadyResolution = Extract<VerifiedAppResolution, { status: "ready" }>;

/** One app a listing serves. */
export interface ListedApp {
  slug: string;
  appId: string;
  /**
   * `enforce`: the resolution verified from the listing's one snapshot. The caller serves
   * it as is and makes no second resolution, so one listing never mixes two pins.
   * `shadow`: the bundled resolution used in the comparison. `off`: resolve as before.
   */
  resolution: ReadyResolution | null;
}

export type RegisteredAppListing =
  | {
    status: "ready";
    mode: AppRegistryMode;
    /** Served apps: bundled order in `off` and `shadow`; `(roster_order, app_id)` within the budget in `enforce`. */
    apps: ListedApp[];
    /** Rows omitted only because a read failed (`temporarily_unavailable`), never because they were refused. */
    unavailable: number;
    source: "bundled" | "snapshot" | "cached" | "stale";
  }
  | { status: "unavailable"; mode: AppRegistryMode | "invalid"; reason: CatalogOmissionReason };

export interface ListRegisteredAppsOptions extends ResolveVerifiedAppOptions {
  /** Placeholder rows the caller appends after the listing; they share the 100-entry budget. */
  reserve?: number | ((active: readonly ListedApp[]) => number);
  /** Effective order is owner-specific: apply it after the cache, before truncation. */
  rosterOrder?: (appId: string) => number | undefined;
  /** Test seam: milliseconds clock for the snapshot cache. */
  clock?: () => number;
}

interface SnapshotRow {
  slug: string;
  appId: string;
  outcome: RegistryOutcome;
}

/** The verified public snapshot: documents and verified tuples, never per-owner data. */
interface ListingSnapshot {
  at: number;
  rows: SnapshotRow[];
  /** Rows whose identity could not even be read. */
  unreadable: number;
}

/**
 * The only cache in the registry, keyed by `(project, mode, trust generation)`. It is read by
 * `listRegisteredApps` alone: single-slug resolution, link start, launch, manifest, turn
 * dispatch, disconnect and every other authorization path read the database each time.
 */
const listingCache = new Map<string, ListingSnapshot>();
const MAX_LISTING_CACHE_KEYS = 8;
let lastBudgetLine: string | null = null;

/** Test seam: forget cached snapshots and the last budget line. */
export function resetAppRegistryListingCache(): void {
  listingCache.clear();
  lastBudgetLine = null;
}

const byRosterOrder = (left: { order: number; appId: string }, right: { order: number; appId: string }) =>
  left.order - right.order || left.appId.localeCompare(right.appId);

/** One `atum.app_registry_active()` read, every row verified as a single-slug resolution would be. `null` is a failed read. */
async function readListingSnapshot(
  service: SupabaseClient, environment: Environment, trust: AppRegistryTrustConfig,
  options: ResolveVerifiedAppOptions, at: number,
): Promise<ListingSnapshot | null> {
  let data: unknown;
  try {
    const result = await service.schema("atum").rpc("app_registry_active");
    if (result.error) return null;
    data = result.data;
  } catch {
    return null;
  }
  if (!Array.isArray(data)) return null;
  const rows: SnapshotRow[] = [];
  const seen = new Set<string>();
  let unreadable = 0;
  for (const entry of data) {
    const app = record(record(entry)?.app);
    const slug = typeof app?.slug === "string" && AppSlugSchema.safeParse(app.slug).success ? app.slug : null;
    const appId = typeof app?.id === "string" && IDENTITY_UUID.test(app.id) ? app.id : null;
    if (slug === null || appId === null || seen.has(slug) || seen.has(appId)) {
      // A row the reader cannot even name is a failed read, never a silent drop.
      unreadable += 1;
      logCatalogOmitted(slug, "lookup_failed");
      continue;
    }
    seen.add(slug);
    seen.add(appId);
    const outcome = await verifyAppRegistryProjection({ slug, projection: entry, trust, environment, options });
    if (outcome.status !== "ready" && outcome.reason !== null) logCatalogOmitted(slug, outcome.reason);
    if (outcome.status === "ready" && outcome.registration.agentSources !== undefined) {
      // Legacy allowlisted entries can carry private host templates outside the signed digest.
      const { agentSources: _private, ...registration } = outcome.registration;
      rows.push({ slug, appId, outcome: { ...outcome, registration } });
      continue;
    }
    rows.push({ slug, appId, outcome });
  }
  return { at, rows, unreadable };
}

type SnapshotRead =
  | { status: "ready"; snapshot: ListingSnapshot; source: "snapshot" | "cached" | "stale" }
  | { status: "unavailable"; reason: CatalogOmissionReason };

async function listingSnapshot(
  service: SupabaseClient, environment: Environment, mode: "shadow" | "enforce", options: ListRegisteredAppsOptions,
): Promise<SnapshotRead> {
  const trust = parseAppRegistryTrustConfig(environment.ATUM_APP_REGISTRY_TRUST);
  if (!trust.ok) {
    logCatalogOmitted(null, trust.reason);
    return { status: "unavailable", reason: trust.reason };
  }
  const clock = options.clock ?? Date.now;
  const now = clock();
  const key = JSON.stringify([trust.config.project, mode, trust.generation]);
  const cached = listingCache.get(key);
  const age = cached ? now - cached.at : Number.POSITIVE_INFINITY;
  if (cached && age >= 0 && age < APP_REGISTRY_LISTING_FRESH_MS) return { status: "ready", snapshot: cached, source: "cached" };
  const read = await readListingSnapshot(service, environment, trust.config, options, now);
  if (read) {
    if (!listingCache.has(key) && listingCache.size >= MAX_LISTING_CACHE_KEYS) listingCache.clear();
    listingCache.set(key, read);
    return { status: "ready", snapshot: read, source: "snapshot" };
  }
  // A failed read never empties the catalog at once, and never serves a snapshot older than a minute.
  const staleAge = cached ? clock() - cached.at : Number.POSITIVE_INFINITY;
  if (cached && staleAge >= 0 && staleAge <= APP_REGISTRY_LISTING_STALE_MS) {
    console.warn(`[apps] catalog_snapshot_stale age_ms=${Math.trunc(staleAge)}`);
    return { status: "ready", snapshot: cached, source: "stale" };
  }
  logCatalogOmitted(null, "lookup_failed");
  return { status: "unavailable", reason: "lookup_failed" };
}

/** One line per change of `(count, limit)`; never a throw. */
function logBudgetExceeded(count: number, limit: number): void {
  const line = `[apps] catalog_budget_exceeded count=${count} limit=${limit}`;
  if (line === lastBudgetLine) return;
  lastBudgetLine = line;
  console.warn(line);
}

/**
 * Shadow evidence for the listing: what each listing would have served from the snapshot,
 * against the bundled rule that was served. Recorded only when the snapshot was read fresh,
 * so a cached listing does not repeat the comparison. Never throws and never changes what
 * is served.
 */
async function recordListingShadow(
  service: SupabaseClient, environment: Environment, options: ListRegisteredAppsOptions, bundled: Map<string, BundledAppResolution>,
): Promise<void> {
  try {
    const read = await listingSnapshot(service, environment, "shadow", options);
    if (read.status === "ready" && read.source !== "snapshot") return;
    const rows = read.status === "ready" ? new Map(read.snapshot.rows.map(row => [row.slug, row.outcome])) : null;
    const slugs = new Set([...bundled.keys(), ...(rows?.keys() ?? [])]);
    for (const slug of [...slugs].sort(byCodeUnit)) {
      const served = bundled.get(slug) ?? { resolution: { status: "not_found" }, reason: null, manifestDigest: null };
      const registry = rows === null
        ? refused("temporarily_unavailable", read.status === "unavailable" ? read.reason : "lookup_failed", slug)
        : rows.get(slug) ?? refused("not_found", null);
      // Neither side would list it: there is nothing to compare.
      if (rows !== null && served.resolution.status !== "ready" && registry.status !== "ready") continue;
      recordAppRegistryShadow(appRegistryShadowComparison(slug, "list", served, registry));
    }
  } catch {
    // Evidence only.
  }
}

/**
 * Every app a catalog lists (plan 2.5, P1-6). It replaces every loop over the bundled
 * registrations.
 *
 * - `off`: exactly the bundled entries, in bundled order, with no registry call. Callers
 *   resolve each slug as before, so the catalog is byte-identical.
 * - `shadow`: serves the `off` listing, and records what the snapshot would have listed.
 * - `enforce`: one `atum.app_registry_active()` snapshot, each row verified like a single
 *   slug, sorted by `(roster_order, app_id)` and cut to the 100-entry wire budget less
 *   `reserve`. Bundled entries are not appended; a legacy app appears only through the
 *   allowlist rule, like any other row. The verified snapshot is cached for 15 seconds, and
 *   served up to 60 seconds old when a read fails; then the listing is unavailable.
 *
 * Per-owner data (roster policy, bot catalog, link state) is never read or cached here.
 */
export async function listRegisteredApps(
  service: SupabaseClient, environment: Environment = process.env, options: ListRegisteredAppsOptions = {},
): Promise<RegisteredAppListing> {
  const mode = appRegistryMode(environment);
  if (mode === "invalid") {
    logCatalogOmitted(null, "registry_mode_invalid");
    return { status: "unavailable", mode, reason: "registry_mode_invalid" };
  }
  if (mode === "off" || mode === "shadow") {
    let bundled: AppRegistration[];
    try {
      bundled = appRegistrations(environment);
    } catch {
      return { status: "unavailable", mode, reason: "lookup_failed" };
    }
    if (mode === "shadow") {
      // Compare exactly the pins we serve, not a second round of independent slug reads.
      const served = new Map(await Promise.all(bundled.map(async ({ specialist }) =>
        [specialist.id, await resolveBundledAppRegistration(specialist.id, service, environment)] as const)));
      await recordListingShadow(service, environment, options, served);
      const apps: ListedApp[] = [];
      let unavailable = 0;
      for (const [slug, entry] of served) {
        const resolution = servedBundled(mode, entry, null);
        if (resolution.status === "ready") apps.push({ slug, appId: resolution.appId, resolution });
        else if (resolution.status === "temporarily_unavailable") unavailable++;
      }
      return { status: "ready", mode, source: "bundled", unavailable, apps };
    }
    return {
      status: "ready", mode, source: "bundled", unavailable: 0,
      apps: bundled.map(entry => ({ slug: entry.specialist.id, appId: entry.appId, resolution: null })),
    };
  }

  const read = await listingSnapshot(service, environment, mode, options);
  if (read.status !== "ready") return { status: "unavailable", mode, reason: read.reason };
  const { snapshot } = read;
  const ready = snapshot.rows.flatMap(row => row.outcome.status === "ready"
    ? [{ row, outcome: row.outcome, order: options.rosterOrder?.(row.appId) ?? row.outcome.specialist.rosterOrder, appId: row.appId }] : []);
  ready.sort(byRosterOrder);
  const apps: ListedApp[] = ready.map(({ row, outcome }) => ({
    slug: row.slug, appId: row.appId,
    resolution: { ...outcome, mode, manifestDigest: outcome.verified.tuple.manifest_digest, shadow: null },
  }));
  const requested = typeof options.reserve === "function" ? options.reserve(apps) : options.reserve ?? 0;
  const reserve = Number.isSafeInteger(requested) && requested > 0 ? requested : 0;
  const limit = Math.max(0, APP_CATALOG_MAX_ENTRIES - reserve);
  if (ready.length > limit) logBudgetExceeded(ready.length, limit);
  return {
    status: "ready", mode, source: read.source,
    unavailable: snapshot.unreadable + snapshot.rows.filter(row => row.outcome.status === "temporarily_unavailable").length,
    apps: apps.slice(0, limit),
  };
}

// ---------------------------------------------------------------------------
// Private agent sources (plan 2.6, seeded via B6 operator script)
// ---------------------------------------------------------------------------

export type AgentSourceTemplates = NonNullable<AppRegistration["agentSources"]>;

/** An app's private agent-source templates: the slug it is matched on, its id and the templates. */
export interface AgentSourceRegistrationEntry {
  appId: string;
  specialist: { id: string };
  agentSources: AgentSourceTemplates | undefined;
}

/**
 * Agent-source templates per app:
 * - `off`: bundled-only (no database read).
 * - `shadow` / `enforce`: reads `atum.app_agent_sources_read()`, binding each row strictly
 *   to the resolved active `(app_id, app_version_id)` pin, with bundled fallback when the
 *   table is empty, unread, or no client is supplied. A well-formed row for a different
 *   version can fall back only to the matching verified bundled registration. Invalid
 *   rows and inactive pins never revive a template.
 */
export async function agentSourceRegistrations(
  service: SupabaseClient | null, environment: Environment = process.env,
): Promise<AgentSourceRegistrationEntry[]> {
  const bundled = appRegistrations(environment).map(entry => ({
    appId: entry.appId, specialist: { id: entry.specialist.id }, agentSources: entry.agentSources,
  }));
  const mode = appRegistryMode(environment);
  if (mode === "invalid") throw new Error("agent_sources_unavailable");
  if (!service || mode === "off") return bundled;
  let rows: unknown;
  try {
    const { data, error } = await service.schema("atum").rpc("app_agent_sources_read");
    if (error || !Array.isArray(data)) throw new Error("agent_sources_unavailable");
    rows = data;
  } catch {
    if (!bundled.some(entry => entry.agentSources?.length)) throw new Error("agent_sources_unavailable");
    console.warn("[apps] agent_sources_read_failed fallback=bundled");
    return bundled;
  }
  if (!Array.isArray(rows) || rows.length === 0) return bundled;
  const byAppId = new Map(bundled.map(entry => [entry.appId, entry]));
  const templatesSchema = AppRegistrationSchema.shape.agentSources;
  const seen = new Set<string>();
  for (const value of rows) {
    const row = record(value);
    const appId = typeof row?.app_id === "string" && IDENTITY_UUID.test(row.app_id) ? row.app_id : null;
    const parsed = templatesSchema.safeParse(row?.sources);
    if (appId !== null) {
      byAppId.delete(appId);
      if (seen.has(appId)) {
        console.warn("[apps] agent_sources_row_invalid");
        continue;
      }
      seen.add(appId);
    }
    if (appId === null || typeof row?.app_version_id !== "string" || !IDENTITY_UUID.test(row.app_version_id)
      || !AppRegistrationSchema.shape.appId.safeParse(row.app_version_id).success
      || Object.keys(row).some(key => !["app_id", "app_version_id", "sources", "updated_at"].includes(key))
      || !parsed.success || parsed.data === undefined
      || new Set(parsed.data.map(source => source.id)).size !== parsed.data.length) {
      console.warn("[apps] agent_sources_row_invalid");
      continue;
    }
    const identity = await appIdentityById(appId, service, environment);
    if (identity.status === "unavailable") throw new Error("agent_sources_unavailable");
    if (identity.status === "missing") {
      console.warn("[apps] agent_sources_row_invalid");
      continue;
    }
    const active = await resolveVerifiedApp(identity.value.slug, service, environment);
    if (active.status === "temporarily_unavailable") throw new Error("agent_sources_unavailable");
    if (active.status !== "ready" || active.appId !== appId) {
      console.warn("[apps] agent_sources_row_invalid");
      continue;
    }
    if (active.appVersionId !== row.app_version_id) {
      const fallback = configuredAppRegistration(identity.value.slug, environment);
      if (fallback?.appId === appId && fallback.agentSources && appRegistrationDigest(fallback) === active.manifestDigest) {
        byAppId.set(appId, { appId, specialist: { id: identity.value.slug }, agentSources: fallback.agentSources });
      }
      console.warn("[apps] agent_sources_version_mismatch");
      continue;
    }
    byAppId.set(appId, { appId, specialist: { id: identity.value.slug }, agentSources: parsed.data });
  }
  return [...byAppId.values()];
}

// ---------------------------------------------------------------------------
// Readiness (plan 2.5)
// ---------------------------------------------------------------------------

export interface AppRegistryReadiness {
  ready: boolean;
  /** Why the deployment is not ready; `null` when it is. */
  reason: "registry_mode_invalid" | "registry_trust_config_invalid" | null;
  mode: AppRegistryMode | "invalid";
  environment: string | null;
  project: string | null;
  /** SHA-256 of the trust configuration's exact text. */
  trust_generation: string | null;
  /** Every key the verifier accepts, by id. Public keys themselves are not returned. */
  key_ids: string[];
  /** The subset an operator may sign new approvals with. */
  signing_key_ids: string[];
  legacy_allowlist_not_after: string | null;
  build_commit: string | null;
  statement_profile: typeof APP_REGISTRATION_APPROVAL_PROFILE;
}

/**
 * What this deployment's registry verifier is configured with. Public keys are named by
 * id only and no configuration text is returned. `ready` is false for an invalid mode,
 * and for an absent or invalid trust configuration in `shadow` or `enforce`; in `off`
 * the trust configuration is optional and is reported when it parses.
 */
export function appRegistryReadiness(
  environment: Environment = process.env, options: Pick<ResolveVerifiedAppOptions, "legacyAllowlist"> = {},
): AppRegistryReadiness {
  const mode = appRegistryMode(environment);
  const trust = parseAppRegistryTrustConfig(environment.ATUM_APP_REGISTRY_TRUST);
  const allowlist = legacyAllowlistOf(options);
  const commit = environment.ATUM_SHELL_BUILD_COMMIT ?? environment.VERCEL_GIT_COMMIT_SHA;
  const reason = mode === "invalid" ? "registry_mode_invalid"
    : mode !== "off" && !trust.ok ? "registry_trust_config_invalid" : null;
  return {
    ready: reason === null,
    reason,
    mode,
    environment: trust.ok ? trust.config.environment : null,
    project: trust.ok ? trust.config.project : null,
    trust_generation: trust.ok ? trust.generation : null,
    key_ids: trust.ok ? trust.config.keys.map(key => key.key_id) : [],
    signing_key_ids: trust.ok ? trust.config.keys.filter(key => key.state === "signing").map(key => key.key_id) : [],
    legacy_allowlist_not_after: allowlist.success ? allowlist.data.not_after : null,
    build_commit: typeof commit === "string" && /^[0-9a-f]{40}$/u.test(commit) ? commit : null,
    statement_profile: APP_REGISTRATION_APPROVAL_PROFILE,
  };
}
