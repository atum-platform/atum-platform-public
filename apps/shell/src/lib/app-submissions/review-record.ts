import { createHash } from "node:crypto";
import { lookPackCanonicalJson } from "@atum-platform/app-protocol";

/**
 * `atum.app-review-record/1` (§2.12): the frozen record a signer reviews and the apply lock
 * (`atum_private.app_submission_lock_for_apply`) compares member by member with the locked
 * rows. Every member is a stored, immutable value, so rebuilding it later gives the same
 * canonical bytes and the same `review_digest = sha256(canonicalJson(record))`.
 *
 * C2 ships the builder and its digest so the Shell, the tests and the C4 operator tool share
 * one construction. `operator_fields_sha256` and `grants` are shape-checked by 0653; C4
 * binds them to the operator fields it stores.
 */
export const APP_REVIEW_RECORD_PROFILE = "atum.app-review-record/1" as const;

export interface AppReviewRecordFile { path: string; role: string; sha256: string; bytes: number }
export interface AppReviewRecordInput {
  submission_id: string;
  submission_digest: string;
  bundle_id: string;
  manifest_sha256: string;
  files: ReadonlyArray<AppReviewRecordFile>;
  normalized_origin: string;
  developer: string;
  app_id: string;
  app_revision: string;
  supersedes_submission_id: string | null;
  predecessor_version_id: string | null;
  operator_fields_sha256: string;
  grants: {
    capabilities: ReadonlyArray<string>;
    memory_categories: ReadonlyArray<string>;
    tier: string;
    roster: string;
    open: Record<string, unknown> | null;
  };
  attestation: {
    evidence_digest: string;
    deployed_revision: string;
    target_origin: string;
    protocol_tree_sha256: string;
    run_id: string;
  };
  domain_proof: { token_digest: string; proven_at: string };
  reviewed_by: string;
  reviewed_at: string;
}

const byPath = (left: { path: string }, right: { path: string }) => (left.path < right.path ? -1 : left.path > right.path ? 1 : 0);

export function buildAppReviewRecord(input: AppReviewRecordInput) {
  const record = {
    profile: APP_REVIEW_RECORD_PROFILE,
    submission_id: input.submission_id,
    submission_digest: input.submission_digest,
    bundle_id: input.bundle_id,
    manifest_sha256: input.manifest_sha256,
    files: [...input.files].sort(byPath).map(({ path, role, sha256, bytes }) => ({ path, role, sha256, bytes })),
    normalized_origin: input.normalized_origin,
    developer: input.developer,
    app_id: input.app_id,
    app_revision: input.app_revision,
    supersedes_submission_id: input.supersedes_submission_id,
    predecessor_version_id: input.predecessor_version_id,
    operator_fields_sha256: input.operator_fields_sha256,
    grants: {
      capabilities: [...input.grants.capabilities],
      memory_categories: [...input.grants.memory_categories],
      tier: input.grants.tier,
      roster: input.grants.roster,
      open: input.grants.open,
    },
    attestation: { ...input.attestation },
    domain_proof: { token_digest: input.domain_proof.token_digest, proven_at: input.domain_proof.proven_at },
    reviewed_by: input.reviewed_by,
    reviewed_at: input.reviewed_at,
  };
  const text = lookPackCanonicalJson(record);
  return { record, text, reviewDigest: createHash("sha256").update(text, "utf8").digest("hex") };
}
