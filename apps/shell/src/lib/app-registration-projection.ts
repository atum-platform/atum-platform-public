import {
  AppAffiliationSchema,
  AppSubmissionV2Schema,
  CapabilityNameSchema,
  MemoryCategorySchema,
  resolveAppSubmissionV2Endpoint,
  type AppSubmissionV2,
} from "@atum/protocol";
import { z } from "zod";

import type { AppRegistration } from "./app-registration.ts";

/**
 * Private projection of a public `atum.app-submission/2` document and the
 * operator's reviewed fields into one app registration. It never ships in
 * `@atum-platform/app-protocol`: what a registration contains is the platform's
 * decision, not a developer's.
 *
 * Every registration field has exactly one source. Nothing is defaulted, and a
 * field that both inputs supply is an error, not a merge. The caller runs the
 * result through `AppRegistrationSchema.parse`; this module imports only the
 * protocol, so the plain-Node promotion tool can use it.
 */

/** Where a re-encoded, operator-approved icon is served. */
export const APP_ICON_LOOK_ASSET_PATH_PREFIX = "/api/matrix/v1/look-assets/";

/** Every new app from a submission starts on the direct profile with no memory context. */
export const SUBMISSION_ORDINARY_PROFILE = "atum.turn/1" as const;
export const SUBMISSION_MEMORY_CONTEXT = "not_supplied" as const;

export type AppRegistrationProjectionErrorCode =
  | "submission_invalid"
  | "operator_fields_invalid"
  | "field_supplied_by_both"
  | "field_fixed_by_platform"
  | "grant_exceeds_request";

export class AppRegistrationProjectionError extends Error {
  readonly code: AppRegistrationProjectionErrorCode;
  readonly field: string | null;
  constructor(code: AppRegistrationProjectionErrorCode, message: string, field: string | null = null) {
    super(`${code}: ${message}`);
    this.name = "AppRegistrationProjectionError";
    this.code = code;
    this.field = field;
  }
}

/**
 * The fields only an operator decides, in the registration's own shape.
 * `iconAssetSha256` is the digest of the re-encoded PNG the operator approved,
 * never the hash of the file the developer submitted.
 */
export const AppRegistrationOperatorFieldsSchema = z.object({
  appId: z.string().uuid(),
  specialist: z.object({
    // The reserved slug: two or more characters and no hyphen (`<slug>_bot`, 0629).
    id: z.string().regex(/^[a-z][a-z0-9]{1,62}$/u),
    status: z.enum(["live", "coming_soon"]),
    verified: z.boolean(),
    rosterOrder: z.number().int().nonnegative().max(2147483647),
    avatar: z.string().min(1).max(16).nullable(),
    protocolCapabilities: z.array(CapabilityNameSchema).max(32),
    sharedMemoryCategories: z.array(MemoryCategorySchema).max(16),
  }).strict(),
  presentation: z.object({
    affiliation: AppAffiliationSchema.nullable(),
    roster_default: z.boolean(),
  }).strict(),
  iconAssetSha256: z.string().regex(/^[0-9a-f]{64}$/u),
  artifactAccess: z.enum(["action_resource", "linked_subject"]),
}).strict();
export type AppRegistrationOperatorFields = z.infer<typeof AppRegistrationOperatorFieldsSchema>;

// Registration fields the submission supplies. An operator file naming one is a conflict.
const SUBMISSION_OWNED: ReadonlyArray<readonly string[]> = [
  ["specialist", "name"], ["specialist", "subtitle"], ["specialist", "accent"], ["specialist", "avatarSrc"],
  ["presentation", "name"], ["presentation", "subtitle"], ["presentation", "description"],
  ["presentation", "accent"], ["presentation", "about"],
  ["connection"], ["surface"],
  // The submission's own vocabulary, in case a whole section is pasted in.
  ["profile"], ["declared_origin"], ["app_revision"], ["identity"], ["legal"], ["endpoints"],
  ["transport"], ["requests"], ["look"],
];
// Fixed for every new app from a submission, or absent for one. Neither input sets them.
const PLATFORM_FIXED: ReadonlyArray<readonly string[]> = [
  ["ordinaryProfile"], ["memoryContext"],
  ["specialist", "intake"], ["specialist", "bio"], ["intake_profile"], ["history"], ["agentSources"],
];

function hasPath(value: unknown, path: readonly string[]): boolean {
  let current = value;
  for (const key of path) {
    if (current === null || typeof current !== "object" || Array.isArray(current) || !Object.hasOwn(current, key)) return false;
    current = (current as Record<string, unknown>)[key];
  }
  return true;
}

function issueText(error: z.ZodError): string {
  return error.issues.map(issue => `${issue.path.join(".") || "root"}: ${issue.message}`).join("; ");
}

function parseInputs(submission: unknown, operatorFields: unknown) {
  const parsedSubmission = AppSubmissionV2Schema.safeParse(submission);
  if (!parsedSubmission.success) {
    throw new AppRegistrationProjectionError("submission_invalid", issueText(parsedSubmission.error));
  }
  for (const path of SUBMISSION_OWNED) {
    if (hasPath(operatorFields, path)) {
      throw new AppRegistrationProjectionError(
        "field_supplied_by_both", `${path.join(".")} comes from the submission and must not be in the operator fields`, path.join("."),
      );
    }
  }
  for (const path of PLATFORM_FIXED) {
    if (hasPath(operatorFields, path)) {
      throw new AppRegistrationProjectionError(
        "field_fixed_by_platform", `${path.join(".")} is not set for a new app from a submission`, path.join("."),
      );
    }
  }
  const parsedOperator = AppRegistrationOperatorFieldsSchema.safeParse(operatorFields);
  if (!parsedOperator.success) {
    throw new AppRegistrationProjectionError("operator_fields_invalid", issueText(parsedOperator.error));
  }
  return { submission: parsedSubmission.data, operator: parsedOperator.data };
}

function endpointUrl(submission: AppSubmissionV2, path: string, field: string): string {
  const url = resolveAppSubmissionV2Endpoint(submission.declared_origin, path);
  // Unreachable for a parsed submission; kept so a URL is never built by concatenation.
  if (url === null) throw new AppRegistrationProjectionError("submission_invalid", `${field} leaves declared_origin`, field);
  return url;
}

function requireGrantWithinRequest(granted: readonly string[], requested: readonly string[], field: string) {
  if (new Set(granted).size !== granted.length) {
    throw new AppRegistrationProjectionError("operator_fields_invalid", `${field} must be unique`, field);
  }
  const asked = new Set(requested);
  const excess = granted.filter(name => !asked.has(name));
  if (excess.length > 0) {
    throw new AppRegistrationProjectionError(
      "grant_exceeds_request", `${field} grants ${excess.join(", ")}, which the submission did not request`, field,
    );
  }
}

/**
 * One registration from one submission and one set of operator fields.
 *
 * - `specialist.name` is the submitted scalar `identity.name`;
 *   `presentation.name` is the submitted locale map `identity.name_i18n`.
 *   One submitted name is never used for both.
 * - Account-linking: `connection.authorizeUrl` is `authorize_path` on
 *   `declared_origin`. Chat-only: `connection` is `null`, the whole object.
 * - The grant is the operator's and must be a subset of what was requested.
 * - `intake`, `bio`, `intake_profile` and `history` are absent.
 */
export function projectRegistration(submission: unknown, operatorFields: unknown): AppRegistration {
  const { submission: source, operator } = parseInputs(submission, operatorFields);
  const { identity, legal, endpoints } = source;

  requireGrantWithinRequest(
    operator.specialist.protocolCapabilities, source.requests.capabilities, "specialist.protocolCapabilities",
  );
  requireGrantWithinRequest(
    operator.specialist.sharedMemoryCategories, source.requests.memory_categories, "specialist.sharedMemoryCategories",
  );

  return {
    appId: operator.appId,
    presentation: {
      name: { ...identity.name_i18n },
      subtitle: identity.subtitle === null ? null : { ...identity.subtitle },
      description: identity.description === null ? null : { ...identity.description },
      accent: identity.accent,
      affiliation: operator.presentation.affiliation,
      roster_default: operator.presentation.roster_default,
      about: {
        terms_url: legal.terms_url,
        privacy_url: legal.privacy_url,
        ...(legal.support_url === undefined ? {} : { support_url: legal.support_url }),
      },
    },
    specialist: {
      id: operator.specialist.id,
      name: identity.name,
      subtitle: identity.subtitle === null ? null : { ...identity.subtitle },
      status: operator.specialist.status,
      accent: identity.accent,
      verified: operator.specialist.verified,
      rosterOrder: operator.specialist.rosterOrder,
      avatar: operator.specialist.avatar,
      avatarSrc: `${APP_ICON_LOOK_ASSET_PATH_PREFIX}${operator.iconAssetSha256}`,
      protocolCapabilities: [...operator.specialist.protocolCapabilities],
      sharedMemoryCategories: [...operator.specialist.sharedMemoryCategories],
    },
    artifactAccess: operator.artifactAccess,
    ordinaryProfile: SUBMISSION_ORDINARY_PROFILE,
    memoryContext: SUBMISSION_MEMORY_CONTEXT,
    connection: endpoints.authorize_path === null
      ? null
      : { authorizeUrl: endpointUrl(source, endpoints.authorize_path, "endpoints.authorize_path") },
    surface: source.surface === null
      ? null
      : { web_origin: source.declared_origin, ...structuredClone(source.surface) },
  };
}

/**
 * What a submission declares about a version, for the promotion plan. None of
 * it is part of the registration document.
 */
export interface SubmissionVersionDeclarations {
  /** Claim return URIs, in ascending order. Empty for a chat-only app. */
  return_uris: string[];
  /** Lifecycle delivery URL, or `null` for a chat-only app. */
  lifecycle_delivery_url: string | null;
  /** Launch endpoint: the audience is the app's origin. `null` when none is declared. */
  launch: { audience: string; path: string } | null;
  /** The app's own origin is the only network origin a submission can ask for. */
  network_origins: Array<{ origin: string; kinds: ["connect"] }>;
}

export function projectVersionDeclarations(submission: unknown): SubmissionVersionDeclarations {
  const parsed = AppSubmissionV2Schema.safeParse(submission);
  if (!parsed.success) throw new AppRegistrationProjectionError("submission_invalid", issueText(parsed.error));
  const source = parsed.data;
  const { endpoints } = source;
  if (endpoints.launch_path !== null) endpointUrl(source, endpoints.launch_path, "endpoints.launch_path");
  return {
    return_uris: endpoints.return_paths
      .map((path, index) => endpointUrl(source, path, `endpoints.return_paths.${index}`)).sort(),
    lifecycle_delivery_url: endpoints.lifecycle_path === null
      ? null : endpointUrl(source, endpoints.lifecycle_path, "endpoints.lifecycle_path"),
    launch: endpoints.launch_path === null ? null : { audience: source.declared_origin, path: endpoints.launch_path },
    network_origins: [{ origin: source.declared_origin, kinds: ["connect"] }],
  };
}
