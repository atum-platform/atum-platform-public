import "server-only";

import {
  AppIntakeBeginRequestSchema,
  AppIntakeVerifyDomainRequestSchema,
  appIntakeDomainProofPath,
  appSubmissionBundleV2ManifestText,
  appSubmissionV2Digest,
  lookPackCanonicalJson,
  type AppIntakeFile,
} from "@atum-platform/app-protocol";
import { fetchDomainProofDigest } from "./guarded-fetch";
import {
  IntakeHttpError,
  SHA256_PATTERN,
  UUID_PATTERN,
  intakeClientIp,
  intakeJson,
  readCappedJson,
  readEmptyObject,
  respondToFailure,
  zodIssues,
} from "./http";
import {
  QuarantineUnavailable,
  UploadRefused,
  quarantineKey,
  storeVerifiedObject,
  supabaseQuarantineStore,
  type QuarantineStorageClient,
  type QuarantineStore,
} from "./quarantine";
import { intakeRpc, withoutReplayed, type IntakeRpcClient } from "./rpc";
import { bearerToken, generateChallengeToken, parseDeveloperToken } from "./tokens";

/** §2.14 budgets the route enforces before the database does. */
export const APP_INTAKE_JSON_MAX_BYTES = 2 * 1024 * 1024;
const VERIFY_BODY_MAX_BYTES = 1024;

export interface DeveloperIntakeDependencies {
  service: (IntakeRpcClient & QuarantineStorageClient) | null;
  store?: QuarantineStore;
  fetchProofDigest?: typeof fetchDomainProofDigest;
}

interface Developer { principal: string; keyId: string }
type Submission = Record<string, unknown> & {
  id: string;
  state: string;
  origin: string;
  files: AppIntakeFile[];
  domain_proof?: { attempts_remaining: number; expires_at: string | null; proven_at: string | null } | null;
};

/**
 * Token authentication with the 0315-form failed-auth limits: 60 failed or unauthenticated
 * requests per source address per hour (then `budget_exceeded`), and 20 failures per key id
 * per hour (then that key id is refused for the rest of the window). Every authentication
 * failure is one `unauthorized` body.
 */
async function authenticate(request: Request, client: IntakeRpcClient): Promise<Developer> {
  const ip = intakeClientIp(request);
  const ipWindow = await intakeRpc<{ allowed: boolean; retry_after_seconds: number }>(client, "app_intake_failure_check",
    { p_bucket: "failed_auth_ip", p_subject: ip, p_cost: 0 });
  if (!ipWindow.allowed) throw new IntakeHttpError("budget_exceeded", { retry_after_seconds: ipWindow.retry_after_seconds });
  const fail = async (keyId: string | null): Promise<never> => {
    await intakeRpc(client, "app_intake_failure_check", { p_bucket: "failed_auth_ip", p_subject: ip, p_cost: 1 });
    if (keyId) await intakeRpc(client, "app_intake_failure_check", { p_bucket: "failed_auth_key", p_subject: keyId, p_cost: 1 });
    throw new IntakeHttpError("unauthorized");
  };
  const token = bearerToken(request);
  const parsed = token ? parseDeveloperToken(token) : null;
  if (!parsed) return fail(null);
  const keyWindow = await intakeRpc<{ allowed: boolean }>(client, "app_intake_failure_check",
    { p_bucket: "failed_auth_key", p_subject: parsed.keyId, p_cost: 0 });
  if (!keyWindow.allowed) return fail(null);
  try {
    const result = await intakeRpc<{ principal: string; key_id: string }>(client, "app_developer_token_authenticate",
      { p_key_id: parsed.keyId, p_digest: parsed.digest });
    return { principal: result.principal, keyId: result.key_id };
  } catch (error) {
    if (error instanceof IntakeHttpError && error.code === "unauthorized") return fail(parsed.keyId);
    throw error;
  }
}

async function withDeveloper(
  request: Request,
  dependencies: DeveloperIntakeDependencies,
  handler: (developer: Developer, client: IntakeRpcClient & QuarantineStorageClient) => Promise<Response>,
): Promise<Response> {
  try {
    const client = dependencies.service;
    if (!client) throw new IntakeHttpError("temporarily_unavailable");
    const developer = await authenticate(request, client);
    return await handler(developer, client);
  } catch (error) {
    return respondToFailure(error);
  }
}

function submissionId(value: string): string {
  if (!UUID_PATTERN.test(value)) throw new IntakeHttpError("not_found");
  return value;
}

/** `POST /api/apps/v1/submissions`: 201 for a new submission, 200 for an idempotent retry. */
export function beginSubmission(request: Request, dependencies: DeveloperIntakeDependencies) {
  return withDeveloper(request, dependencies, async (developer, client) => {
    const body = await readCappedJson(request, APP_INTAKE_JSON_MAX_BYTES);
    if (!body.ok) throw body.error;
    const parsed = AppIntakeBeginRequestSchema.safeParse(body.value);
    if (!parsed.success) throw new IntakeHttpError("invalid_request", { issues: zodIssues(parsed.error) });
    const { submission, manifest } = parsed.data;
    // The schema already recomputed bundle_id and compared the digests; the database stores
    // the canonical bytes the server derived, never the client's text.
    if (appSubmissionV2Digest(submission) !== manifest.submission_digest) {
      throw new IntakeHttpError("invalid_request", { issues: [{ path: "manifest.submission_digest", message: "does not match the submission" }] });
    }
    const result = await intakeRpc<Submission & { replayed?: boolean }>(client, "app_submission_begin", {
      p_principal: developer.principal,
      p_submission: lookPackCanonicalJson(submission),
      p_manifest: appSubmissionBundleV2ManifestText(manifest),
      p_predecessor_version_id: parsed.data.predecessor_version_id ?? null,
      p_supersedes_submission_id: parsed.data.supersedes_submission_id ?? null,
    });
    const { body: view, replayed } = withoutReplayed(result);
    return intakeJson({ submission: view }, replayed ? 200 : 201);
  });
}

export function listSubmissions(request: Request, dependencies: DeveloperIntakeDependencies) {
  return withDeveloper(request, dependencies, async (developer, client) => {
    if (new URL(request.url).search) throw new IntakeHttpError("invalid_request", { issues: [{ path: "query", message: "no query parameters" }] });
    const submissions = await intakeRpc<unknown[]>(client, "app_submission_list", { p_principal: developer.principal });
    return intakeJson({ submissions });
  });
}

export function readSubmission(request: Request, id: string, dependencies: DeveloperIntakeDependencies) {
  return withDeveloper(request, dependencies, async (developer, client) => {
    const submission = await intakeRpc(client, "app_submission_status",
      { p_principal: developer.principal, p_submission: submissionId(id) });
    return intakeJson({ submission });
  });
}

function secondsToUtcMidnight(now = Date.now()) {
  const next = new Date(now);
  next.setUTCHours(24, 0, 0, 0);
  return Math.max(1, Math.ceil((next.getTime() - now) / 1000));
}

/**
 * `PUT …/{id}/files/{sha256}`. The body is streamed into the quarantine object
 * `<id>/<sha256>`, counted and hashed as it arrives, and cut at the expected size or the
 * day's remaining byte budget, whichever is lower. Receipts are written only after the store
 * confirms the object. One object satisfies every expected path with that hash.
 */
export function uploadSubmissionFile(request: Request, id: string, sha256: string, dependencies: DeveloperIntakeDependencies) {
  return withDeveloper(request, dependencies, async (developer, client) => {
    const submission = await intakeRpc<Submission>(client, "app_submission_status",
      { p_principal: developer.principal, p_submission: submissionId(id) });
    if (submission.state !== "uploading") throw new IntakeHttpError("invalid_state");
    const matches = SHA256_PATTERN.test(sha256) ? submission.files.filter((file) => file.sha256 === sha256) : [];
    if (matches.length === 0) {
      throw new IntakeHttpError("file_not_expected", { issues: [{ path: "sha256", message: "no expected file has this hash" }] });
    }
    const bytes = matches[0]!.bytes;
    const declared = Number(request.headers.get("content-length"));
    if (Number.isFinite(declared) && declared > bytes) throw new IntakeHttpError("payload_too_large");
    const alreadyCounted = matches.some((file) => file.storage_state === "stored");
    let limit = bytes;
    if (!alreadyCounted) {
      const budget = await intakeRpc<{ remaining_bytes: number }>(client, "app_developer_budget", { p_principal: developer.principal });
      if (budget.remaining_bytes < bytes) {
        throw new IntakeHttpError("budget_exceeded", { retry_after_seconds: secondsToUtcMidnight() });
      }
      limit = Math.min(bytes, budget.remaining_bytes);
    }
    const store = dependencies.store ?? supabaseQuarantineStore(client);
    const body = request.body ?? new ReadableStream<Uint8Array>({ start(controller) { controller.close(); } });
    try {
      await storeVerifiedObject(store, quarantineKey(submission.id, sha256), body, { sha256, bytes, limit });
    } catch (error) {
      if (error instanceof UploadRefused) {
        throw error.reason === "too_large"
          ? new IntakeHttpError("payload_too_large")
          : new IntakeHttpError("file_mismatch", { issues: [{ path: "body", message: "the bytes do not match the expected hash and size" }] });
      }
      if (error instanceof QuarantineUnavailable) throw new IntakeHttpError("temporarily_unavailable");
      throw error;
    }
    let latest: Submission = submission;
    const paths: string[] = [];
    for (const file of matches) {
      const receipt = await intakeRpc<{ path: string; submission: Submission }>(client, "app_submission_file_stored", {
        p_principal: developer.principal, p_submission: submission.id, p_path: file.path, p_sha256: sha256, p_bytes: bytes,
      });
      paths.push(receipt.path);
      latest = receipt.submission;
    }
    return intakeJson({ stored: { sha256, bytes, paths }, submission: latest });
  });
}

export function completeSubmission(request: Request, id: string, dependencies: DeveloperIntakeDependencies) {
  return withDeveloper(request, dependencies, async (developer, client) => {
    const refusal = await readEmptyObject(request);
    if (refusal) throw refusal;
    const result = await intakeRpc<{ complete: boolean; missing?: AppIntakeFile[]; submission: Submission }>(client,
      "app_submission_complete", { p_principal: developer.principal, p_submission: submissionId(id) });
    if (!result.complete) throw new IntakeHttpError("files_incomplete", { missing: result.missing ?? [] });
    return intakeJson({ submission: result.submission });
  });
}

/**
 * `POST …/{id}/verify-domain`. From `received` (or with `reissue`) it issues a token, shown
 * once. While awaiting proof it fetches the proof path through the guarded fetch and sends
 * only the body's digest to the database, which counts the attempt and claims the origin
 * atomically. A proof that loses the origin race is `origin_owned`.
 */
export function verifySubmissionDomain(request: Request, id: string, dependencies: DeveloperIntakeDependencies) {
  return withDeveloper(request, dependencies, async (developer, client) => {
    let input: { reissue?: boolean | undefined } = {};
    const hasBody = request.headers.has("content-type") || Number(request.headers.get("content-length") ?? "0") > 0;
    if (hasBody) {
      const body = await readCappedJson(request, VERIFY_BODY_MAX_BYTES);
      if (!body.ok) throw body.error;
      const parsed = AppIntakeVerifyDomainRequestSchema.safeParse(body.value);
      if (!parsed.success) throw new IntakeHttpError("invalid_request", { issues: zodIssues(parsed.error) });
      input = parsed.data;
    }
    const target = submissionId(id);
    const submission = await intakeRpc<Submission>(client, "app_submission_status",
      { p_principal: developer.principal, p_submission: target });
    if (submission.state === "pending_review") return intakeJson({ submission, challenge: null });
    if (submission.state === "received" || (submission.state === "awaiting_domain_proof" && input.reissue === true)) {
      const challenge = generateChallengeToken();
      const issued = await intakeRpc<{ issued: boolean; expires_at?: string; submission: Submission }>(client,
        "app_submission_challenge_issue", {
          p_principal: developer.principal, p_submission: target, p_token_digest: challenge.digest, p_reissue: input.reissue === true,
        });
      return intakeJson({
        submission: issued.submission,
        challenge: issued.issued
          ? { path: appIntakeDomainProofPath(target), token: challenge.token, expires_at: issued.expires_at }
          : null,
      });
    }
    if (submission.state !== "awaiting_domain_proof") throw new IntakeHttpError("invalid_state");
    if (submission.domain_proof && submission.domain_proof.attempts_remaining <= 0) {
      throw new IntakeHttpError("invalid_state");
    }
    const proof = await (dependencies.fetchProofDigest ?? fetchDomainProofDigest)(submission.origin, target);
    const verified = await intakeRpc<{ outcome: string; submission: Submission }>(client, "app_submission_domain_verified", {
      p_principal: developer.principal, p_submission: target, p_token_digest: proof.digest,
    });
    if (verified.outcome === "origin_owned") throw new IntakeHttpError("origin_owned");
    return intakeJson({ submission: verified.submission, challenge: null });
  });
}

export function withdrawSubmission(request: Request, id: string, dependencies: DeveloperIntakeDependencies) {
  return withDeveloper(request, dependencies, async (developer, client) => {
    const refusal = await readEmptyObject(request);
    if (refusal) throw refusal;
    const result = await intakeRpc<Submission & { replayed?: boolean }>(client, "app_submission_withdraw",
      { p_principal: developer.principal, p_submission: submissionId(id) });
    return intakeJson({ submission: withoutReplayed(result).body });
  });
}
