import { z } from "zod";

/**
 * Which registration fingerprint each bundled app was promoted with.
 *
 * `app-registrations.json` is bound to the database by one digest
 * (`appRegistrationDigest`). The Shell serves an app only while that digest
 * equals the active `atum.app_versions.manifest_digest`, so editing any byte of
 * an entry without promoting a successor version takes the app offline (Moon,
 * 2026-10-13..17). `app-registration-approvals.json` is the committed record of
 * the promotions. `checkBundledRegistrations` is the contract CI enforces: a
 * registration whose digest has no matching active record cannot merge.
 *
 * This file is a record for review and CI. It is never read at runtime and
 * grants nothing: the database stays the only authority.
 */
export const APPROVALS_PROFILE = "atum.app-registration-approvals/1";

const uuid = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/u);
const approvedVersion = z.object({
  appVersionId: uuid,
  digest: z.string().regex(/^[0-9a-f]{64}$/u),
  // `atum.app_versions.version`. By convention it carries the digest's first twelve hex characters.
  label: z.string().min(1).max(200),
  // `active` is the version `atum.apps.active_version_id` points at; at most one per app.
  // `staged` is an explicitly staged P3 successor in `app-registrations.staged.json`; at most one per app.
  state: z.enum(["active", "staged", "superseded"]),
  // Repo-relative path of the promotion SQL or evidence that created the version.
  record: z.string().regex(/^docs\/[A-Za-z0-9._/-]+$/u),
}).strict();
const approvedApp = z.object({
  slug: z.string().regex(/^[a-z][a-z0-9_-]{0,63}$/u),
  appId: uuid,
  // Empty while the app is bundled but has never been promoted: the Shell refuses it (`no_active_version`).
  versions: z.array(approvedVersion).max(64),
}).strict();
export const AppRegistrationApprovalsSchema = z.object({
  profile: z.literal(APPROVALS_PROFILE),
  apps: z.array(approvedApp).max(100),
}).strict();
export type AppRegistrationApprovals = z.infer<typeof AppRegistrationApprovalsSchema>;

export interface BundledRegistrationFingerprint { slug: string; appId: string; digest: string }

export type ApprovalProblemCode =
  | "invalid_record"
  | "no_approval_entry"
  | "app_id_mismatch"
  | "no_active_version"
  | "multiple_active_versions"
  | "fingerprint_not_approved"
  | "multiple_staged_versions"
  | "staged_without_active_version"
  | "staged_digest_matches_active"
  | "staged_approval_missing"
  | "staged_entry_missing"
  | "staged_fingerprint_not_approved"
  | "staged_unknown_app"
  | "staged_app_id_mismatch"
  | "duplicate_staged_entry";
export interface ApprovalProblem { slug: string; code: ApprovalProblemCode; message: string }

const short = (digest: string) => digest.slice(0, 12);

export interface CheckBundledRegistrationsOptions {
  /** When true (ATUM_APP_REGISTRATIONS_JSON override diagnostics, Guardrail G5), ignore staged approval records. */
  ignoreStaged?: boolean;
}

/** Pure: compares computed active and staged registration digests with the committed promotions. Empty means the contract holds. */
export function checkBundledRegistrations(
  bundled: readonly BundledRegistrationFingerprint[],
  approvals: unknown,
  staged: readonly BundledRegistrationFingerprint[] = [],
  options: CheckBundledRegistrationsOptions = {},
): ApprovalProblem[] {
  const parsed = AppRegistrationApprovalsSchema.safeParse(approvals);
  if (!parsed.success) {
    return [{ slug: "*", code: "invalid_record", message: `app-registration-approvals.json is not a valid ${APPROVALS_PROFILE} record` }];
  }
  const ignoreStaged = options.ignoreStaged === true;
  const problems: ApprovalProblem[] = [];
  const slugs = new Set<string>();
  const globalVersionOwners = new Map<string, string>();
  for (const app of parsed.data.apps) {
    if (slugs.has(app.slug)) problems.push({ slug: app.slug, code: "invalid_record", message: `${app.slug} appears twice in the approvals` });
    slugs.add(app.slug);
    const ids = new Set<string>();
    for (const version of app.versions) {
      if (ids.has(version.appVersionId)) {
        problems.push({ slug: app.slug, code: "invalid_record", message: `${app.slug} lists version ${version.appVersionId} twice` });
      } else if (globalVersionOwners.has(version.appVersionId)) {
        problems.push({
          slug: app.slug,
          code: "invalid_record",
          message: `${app.slug} reuses version ${version.appVersionId} already recorded under ${globalVersionOwners.get(version.appVersionId)}`,
        });
      } else {
        globalVersionOwners.set(version.appVersionId, app.slug);
      }
      ids.add(version.appVersionId);
      if (!version.label.includes(short(version.digest))) {
        problems.push({ slug: app.slug, code: "invalid_record",
          message: `${app.slug} version ${version.appVersionId}: label "${version.label}" does not carry digest ${short(version.digest)}; the label and the digest were copied from different promotions` });
      }
    }
    const activeVersions = app.versions.filter(version => version.state === "active");
    const stagedVersions = app.versions.filter(version => version.state === "staged");
    if (!ignoreStaged) {
      if (stagedVersions.length > 1) {
        problems.push({ slug: app.slug, code: "multiple_staged_versions",
          message: `${app.slug} has ${stagedVersions.length} versions marked staged; at most one staged successor is allowed per app` });
      }
      if (stagedVersions.length > 0 && activeVersions.length === 0) {
        problems.push({ slug: app.slug, code: "staged_without_active_version",
          message: `${app.slug} has a staged version record but no active approved version` });
      }
      if (stagedVersions.length === 1 && activeVersions.length === 1) {
        if (stagedVersions[0]!.digest === activeVersions[0]!.digest) {
          problems.push({ slug: app.slug, code: "staged_digest_matches_active",
            message: `${app.slug}: staged version ${stagedVersions[0]!.appVersionId} carries the same digest ${short(stagedVersions[0]!.digest)} as active version ${activeVersions[0]!.appVersionId}` });
        }
        if (stagedVersions[0]!.record === activeVersions[0]!.record) {
          problems.push({
            slug: app.slug,
            code: "invalid_record",
            message: `${app.slug}: staged version ${stagedVersions[0]!.appVersionId} reuses active record path "${stagedVersions[0]!.record}"; staged promotions must reference a distinct committed promotion record`,
          });
        }
      }
    }
  }
  const bundledBySlug = new Map<string, BundledRegistrationFingerprint>();
  for (const entry of bundled) {
    bundledBySlug.set(entry.slug, entry);
    const approved = parsed.data.apps.find(app => app.slug === entry.slug);
    if (!approved) {
      problems.push({ slug: entry.slug, code: "no_approval_entry",
        message: `${entry.slug} is bundled in app-registrations.json but has no entry in app-registration-approvals.json (add it with "versions": [] until it is promoted)` });
      continue;
    }
    if (approved.appId !== entry.appId) {
      problems.push({ slug: entry.slug, code: "app_id_mismatch",
        message: `${entry.slug}: registration appId ${entry.appId} differs from the approved appId ${approved.appId}` });
      continue;
    }
    // Never promoted: nothing is served, so there is no fingerprint to protect yet.
    if (approved.versions.length === 0) continue;
    const active = approved.versions.filter(version => version.state === "active");
    if (active.length === 0) {
      problems.push({ slug: entry.slug, code: "no_active_version", message: `${entry.slug} has approved versions but none is marked active` });
      continue;
    }
    if (active.length > 1) {
      problems.push({ slug: entry.slug, code: "multiple_active_versions", message: `${entry.slug} has ${active.length} versions marked active; exactly one can be pinned` });
      continue;
    }
    if (active[0]!.digest !== entry.digest) {
      const superseded = approved.versions.find(version => version.state === "superseded" && version.digest === entry.digest);
      problems.push({ slug: entry.slug, code: "fingerprint_not_approved",
        message: `${entry.slug}: the bundled registration hashes to ${short(entry.digest)} but the active approved version ${active[0]!.appVersionId} carries ${short(active[0]!.digest)}`
          + (superseded ? ` (the bundled registration matches superseded version ${superseded.appVersionId}; that is a rollback, so mark it active again)` : "")
          + `. Promote a successor version for the new digest and record it in app-registration-approvals.json before merging. Until then the Shell stops serving ${entry.slug}. See docs/operations/app-registration.md, "Changing a registration".` });
    }
  }

  if (!ignoreStaged) {
    // Symmetric checks for staged successor entries (Guardrails G2, G3, G4).
    const stagedBySlug = new Map<string, BundledRegistrationFingerprint>();
    for (const entry of staged) {
      if (stagedBySlug.has(entry.slug)) {
        problems.push({ slug: entry.slug, code: "duplicate_staged_entry",
          message: `${entry.slug} appears more than once in app-registrations.staged.json; at most one staged entry per app is allowed` });
        continue;
      }
      stagedBySlug.set(entry.slug, entry);
      const activeBundled = bundledBySlug.get(entry.slug);
      if (!activeBundled) {
        problems.push({ slug: entry.slug, code: "staged_unknown_app",
          message: `${entry.slug} is in app-registrations.staged.json but has no active entry in app-registrations.json` });
        continue;
      }
      if (entry.appId !== activeBundled.appId) {
        problems.push({ slug: entry.slug, code: "staged_app_id_mismatch",
          message: `${entry.slug}: staged appId ${entry.appId} differs from active appId ${activeBundled.appId}` });
        continue;
      }
      if (entry.digest === activeBundled.digest) {
        problems.push({ slug: entry.slug, code: "staged_digest_matches_active",
          message: `${entry.slug}: staged registration hashes to ${short(entry.digest)}, identical to the active bundled registration` });
        continue;
      }
      const approved = parsed.data.apps.find(app => app.slug === entry.slug);
      if (!approved) continue; // Already reported as no_approval_entry above.
      if (approved.appId !== entry.appId) {
        problems.push({ slug: entry.slug, code: "staged_app_id_mismatch",
          message: `${entry.slug}: staged appId ${entry.appId} differs from the approved appId ${approved.appId}` });
        continue;
      }
      const stagedApproved = approved.versions.filter(version => version.state === "staged");
      if (stagedApproved.length === 0) {
        problems.push({ slug: entry.slug, code: "staged_approval_missing",
          message: `${entry.slug}: bundled staged registration hashes to ${short(entry.digest)} but app-registration-approvals.json has no staged version record` });
        continue;
      }
      if (stagedApproved.length > 1) continue; // Already reported as multiple_staged_versions above.
      if (stagedApproved[0]!.digest !== entry.digest) {
        problems.push({ slug: entry.slug, code: "staged_fingerprint_not_approved",
          message: `${entry.slug}: bundled staged registration hashes to ${short(entry.digest)} but the staged approved version ${stagedApproved[0]!.appVersionId} carries ${short(stagedApproved[0]!.digest)}` });
      }
    }
    for (const app of parsed.data.apps) {
      const stagedApproved = app.versions.filter(version => version.state === "staged");
      if (stagedApproved.length > 0 && !stagedBySlug.has(app.slug)) {
        problems.push({ slug: app.slug, code: "staged_entry_missing",
          message: `${app.slug} has a staged approval record (${stagedApproved[0]!.appVersionId}) in app-registration-approvals.json but no matching entry in app-registrations.staged.json` });
      }
    }
  }

  return problems;
}
