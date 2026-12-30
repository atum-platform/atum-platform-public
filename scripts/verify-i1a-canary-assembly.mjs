import { createHash, timingSafeEqual } from "node:crypto";
import { execFileSync } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const repositoryRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const lockPath = join(repositoryRoot, "releases/i1a-andy-canary-assembly.lock.json");
const priorReviewedAtumCommit = "c5d360698724c8841bdadba0f3c2f2909b39c985";
// The shell half of the Andy canary render authority was extracted out of
// `components/shell-layout.tsx` into `lib/specialists/andy-canary-render.ts` on 2026-08-17. The
// reviewed bytes are unchanged; only their file moved. Pinning the narrow module instead of the
// ~1,700-line shell component keeps this control aimed at the Andy render authority without
// freezing unrelated shell chrome. See `docs/operations/i1a-andy-canary-assembly.md`.
const expectedReviewedFiles = [
  "apps/shell/src/lib/provider-turn.ts",
  "apps/shell/src/lib/specialists/andy-canary-render.ts",
  "apps/shell/src/lib/specialists/config.ts",
  "apps/shell/src/lib/specialists/dispatch.ts",
  "supabase/migrations/0042_andy_canary_authority.sql",
  "supabase/migrations/0043_andy_canary_render_authority.sql",
];

export function sha256(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

function fail(code) {
  throw new Error(`I1A_ASSEMBLY_INVALID ${code}`);
}

function requireExact(value, expected, code) {
  if (value !== expected) fail(code);
}

function readBytes(path, code) {
  try {
    return readFileSync(path);
  } catch {
    fail(code);
  }
}

function parseJson(bytes, code) {
  try {
    return JSON.parse(bytes.toString("utf8"));
  } catch {
    fail(code);
  }
}

function secretEqual(left, right) {
  return timingSafeEqual(createHash("sha256").update(left).digest(), createHash("sha256").update(right).digest());
}

function directionalAndyTokens(raw) {
  if (!raw?.trim()) fail("directional_credentials_missing");
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    fail("directional_credentials_json");
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) fail("directional_credentials_shape");
  if (!("andy" in parsed)) fail("directional_credentials_andy_missing");
  const tokens = parsed?.andy?.platform_to_app;
  if (!Array.isArray(tokens) || tokens.some((token) => typeof token !== "string" || !token.trim())) {
    fail("directional_credentials_andy_shape");
  }
  if (tokens.length === 0) fail("directional_credentials_andy_empty");
  return tokens.map((token) => token.trim());
}

export function validateInertEnvironment(environment) {
  const required = [
    "NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED",
    "ATUM_ANDY_CANARY_USER_IDS",
    "ANDY_ATUM_BASE_URL",
    "ATUM_APP_SERVICE_CREDENTIALS",
    "ANDY_ATUM_PROVIDER_ENABLED",
    "ATUM_PLATFORM_TOKEN_CURRENT",
  ];
  const presence = Object.fromEntries(required.map((name) => [name, Object.hasOwn(environment, name)]));
  if (required.some((name) => !presence[name])) fail("deployment_environment_not_loaded");

  const atumEnabled = environment.NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED?.trim() ?? "";
  const andyEnabled = environment.ANDY_ATUM_PROVIDER_ENABLED?.trim() ?? "";
  if (atumEnabled !== "false") fail("atum_enable_flag_not_inert");
  if (andyEnabled !== "false") fail("andy_enable_flag_not_inert");
  if (environment.ATUM_ANDY_CANARY_USER_IDS?.trim()) fail("cohort_not_empty");
  if (environment.ATUM_PLATFORM_TOKEN?.trim()) fail("legacy_credential_present");

  const baseUrl = environment.ANDY_ATUM_BASE_URL?.trim();
  let parsed;
  try {
    parsed = new URL(baseUrl);
  } catch {
    fail("provider_base_url_invalid");
  }
  if (parsed.protocol !== "https:") fail("provider_base_url_not_https");

  const outbound = directionalAndyTokens(environment.ATUM_APP_SERVICE_CREDENTIALS);
  const current = environment.ATUM_PLATFORM_TOKEN_CURRENT?.trim() ?? "";
  const previous = environment.ATUM_PLATFORM_TOKEN_PREVIOUS?.trim() ?? "";
  if (!current) fail("current_credential_missing");
  if ((outbound.length > 0 || current) && (!outbound[0] || !current || !secretEqual(outbound[0], current))) {
    fail("current_credential_mismatch");
  }
  if ((outbound.length > 1 || previous) && (!outbound[1] || !previous || !secretEqual(outbound[1], previous))) {
    fail("previous_credential_mismatch");
  }
  if (outbound.length > 2) fail("too_many_rotation_credentials");
  return { presence };
}

function git(repo, args, code) {
  try {
    return execFileSync("git", ["-C", repo, ...args], { encoding: null, stdio: ["ignore", "pipe", "pipe"] });
  } catch {
    fail(code);
  }
}

function bytesAtCommit(repo, commit, path, code = "andy_source_unavailable") {
  return git(repo, ["show", `${commit}:${path}`], code);
}

function currentMigrationMax() {
  const versions = readdirSync(join(repositoryRoot, "supabase/migrations"))
    .map((name) => /^(\d{4})_.+\.sql$/u.exec(name)?.[1] ?? null)
    .filter(Boolean)
    .sort();
  if (versions.length === 0) fail("atum_migrations_unavailable");
  return versions.at(-1);
}

export function verifyAndyRepository(andyRepo, assemblyLock, protocolLockBytes) {
  const resolvedAndyRepo = resolve(andyRepo);
  const commit = git(resolvedAndyRepo, ["rev-parse", "--verify", `${assemblyLock.components.andy.commit}^{commit}`], "andy_commit_unavailable")
    .toString("utf8").trim();
  requireExact(commit, assemblyLock.components.andy.commit, "andy_commit_unavailable");
  const manifestBytes = bytesAtCommit(resolvedAndyRepo, commit, assemblyLock.components.andy.provider_manifest.path);
  requireExact(sha256(manifestBytes), assemblyLock.components.andy.provider_manifest.sha256, "andy_manifest_checksum");
  const manifest = parseJson(manifestBytes, "andy_manifest_json");
  requireExact(manifest.enabled, false, "andy_manifest_not_inert");
  requireExact(manifest.wire_profile, assemblyLock.components.protocol.wire_profile, "andy_manifest_profile");
  requireExact(manifest.protocol_package.sha256, assemblyLock.components.protocol.artifact_sha256, "andy_artifact_checksum");
  requireExact(manifest.fixture_pack.sha256, assemblyLock.components.protocol.fixture_sha256, "andy_fixture_checksum");
  const andyProtocolLock = bytesAtCommit(resolvedAndyRepo, commit, assemblyLock.components.protocol.andy_release_lock_path);
  if (!andyProtocolLock.equals(protocolLockBytes)) fail("cross_repo_protocol_lock_bytes");
  return true;
}

export function verifyAssembly({ andyRepo = null, checkEnvironment = false, environment = process.env, assemblyLockPath = lockPath } = {}) {
  const lockBytes = readBytes(assemblyLockPath, "assembly_lock_unavailable");
  const lock = parseJson(lockBytes, "assembly_lock_json");
  requireExact(lock.schema, "atum.i1a-canary-assembly/1", "schema");
  requireExact(lock.state, "public-rollout-authorized", "state");
  if (!/^[0-9a-f]{40}$/u.test(lock.components?.atum?.commit ?? "")) fail("atum_commit");
  if (!/^[0-9a-f]{40}$/u.test(lock.components?.andy?.commit ?? "")) fail("andy_commit");
  const atumCommit = git(repositoryRoot, ["rev-parse", "--verify", `${lock.components.atum.commit}^{commit}`], "atum_commit_unavailable")
    .toString("utf8").trim();
  requireExact(atumCommit, lock.components.atum.commit, "atum_commit_unavailable");
  git(repositoryRoot, ["merge-base", "--is-ancestor", priorReviewedAtumCommit, atumCommit], "atum_commit_not_successor");
  git(repositoryRoot, ["merge-base", "--is-ancestor", atumCommit, "HEAD"], "atum_commit_not_in_checkout");
  requireExact(lock.components.atum.migration_max, currentMigrationMax(), "atum_migration_max");
  requireExact(lock.components.andy.provider_migration, "020", "andy_provider_migration");
  requireExact(lock.components.protocol.package, "@atum/protocol@0.7.6", "protocol_package");
  requireExact(lock.components.protocol.wire_profile, "atum.turn-memory/1", "wire_profile");

  // Current owner authorization replaces historical cohort/exposure gates;
  // source byte pins and acceptance evidence remain independent requirements.
  for (const [gate, expected] of Object.entries({
    "s0_b": "REPLACED-BY-CURRENT-ACCEPTANCE-2026-09-09",
    "s0_c": "REPLACED-BY-CURRENT-ACCEPTANCE-2026-09-09",
    "deployed_db_to_shell_real_byte_seam": "UNPASSED",
    "deployed_andy_to_shell_real_byte_seam": "UNPASSED",
    "production_migration": "OWNER-AUTHORIZED-2026-09-09-REVIEWED-GROUP-DELTA",
    "production_configuration": "OWNER-AUTHORIZED-2026-09-09-ANDY-GROUP-ROLLOUT",
    "production_deployment": "OWNER-AUTHORIZED-2026-09-09-AFTER-REQUIRED-CHECKS",
    "nonempty_cohort": "RETIRED-2026-09-09-GLOBAL-AVAILABILITY",
    "human_exposure": "OWNER-AUTHORIZED-2026-09-09-VERIFIED-ANDY-GROUPS"
})) requireExact(lock.gates?.[gate], expected, `gate_${gate}`);
  if (lock.waiver?.ruled_by !== "Minh" || lock.waiver?.date !== "2026-09-09"
      || lock.waiver?.authority_document !== "docs/operations/2026-09-09-andy-group-rollout.md") fail("waiver_record_missing");

  const reviewedFiles = Object.entries(lock.components.atum.reviewed_files ?? {});
  const reviewedPaths = reviewedFiles.map(([path]) => path).sort();
  requireExact(JSON.stringify(reviewedPaths), JSON.stringify(expectedReviewedFiles), "atum_reviewed_file_set");
  for (const [path, expected] of reviewedFiles) {
    requireExact(sha256(bytesAtCommit(repositoryRoot, atumCommit, path, "atum_reviewed_commit_file_unavailable")), expected, `atum_reviewed_commit_file_${path}`);
    requireExact(sha256(readBytes(join(repositoryRoot, path), "atum_reviewed_file_unavailable")), expected, `atum_reviewed_file_${path}`);
  }

  const protocolLockBytes = readBytes(join(repositoryRoot, lock.components.protocol.release_lock_path), "protocol_lock_unavailable");
  requireExact(sha256(protocolLockBytes), lock.components.protocol.release_lock_sha256, "protocol_lock_checksum");
  const protocolLock = parseJson(protocolLockBytes, "protocol_lock_json");
  requireExact(protocolLock.package.sha256, lock.components.protocol.artifact_sha256, "artifact_checksum_pin");
  requireExact(protocolLock.fixture_pack.sha256, lock.components.protocol.fixture_sha256, "fixture_checksum_pin");
  requireExact(protocolLock.fixture_pack.wire_profile, lock.components.protocol.wire_profile, "protocol_lock_profile");
  const artifactDigest = sha256(readBytes(join(repositoryRoot, lock.components.protocol.artifact_path), "artifact_unavailable"));
  const fixtureDigest = sha256(readBytes(join(repositoryRoot, lock.components.protocol.fixture_path), "fixture_unavailable"));
  requireExact(artifactDigest, lock.components.protocol.artifact_sha256, "artifact_bytes");
  requireExact(fixtureDigest, lock.components.protocol.fixture_sha256, "fixture_bytes");

  if (andyRepo) verifyAndyRepository(andyRepo, lock, protocolLockBytes);

  const environmentResult = checkEnvironment ? validateInertEnvironment(environment) : null;
  return { lock, environmentResult, andyVerified: Boolean(andyRepo), artifactDigest, fixtureDigest, reviewedFileCount: reviewedFiles.length };
}

function optionValue(name) {
  const index = process.argv.indexOf(name);
  if (index === -1) return null;
  const value = process.argv[index + 1];
  if (!value || value.startsWith("--")) fail(`${name.slice(2).replaceAll("-", "_")}_missing`);
  return value;
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const andyRepo = optionValue("--andy-repo");
  const checkEnvironment = process.argv.includes("--check-inert-env");
  const result = verifyAssembly({ andyRepo, checkEnvironment });
  const andy = result.andyVerified ? result.lock.components.andy.commit : `${result.lock.components.andy.commit}:ASSERTED_NOT_VERIFIED`;
  const loaded = result.environmentResult
    ? Object.values(result.environmentResult.presence).every(Boolean)
    : false;
  console.log(`I1A_ASSEMBLY_OK atum_reviewed_files=${result.reviewedFileCount} andy=${andy} cross_repo=${result.andyVerified} artifact_sha256=${result.artifactDigest} fixture_sha256=${result.fixtureDigest} inert_env=${checkEnvironment} environment_loaded=${loaded} deployed_seams=UNPASSED`);
}
