#!/usr/bin/env node
/**
 * Node 24 and Git validator for evidence/atum-id/manifest.json and
 * evidence/atum-id/seam-proof.json (Phase 3 — WS-E).
 *
 * Verifies:
 *  1. JSON schema & exact 40-char Git SHAs across all 3 repositories.
 *  2. Cross-consistency between manifest.json and seam-proof.json
 *     (exact merged Moon SHA, spec manifest SHA-256, 16/16 P2-1..P2-16 PASS,
 *     0 failed, 0 skipped, matching assertion counts).
 *  3. Live SHA-256 verification of spec/atum-id/v1/PINNED-SHA256 and all 3
 *     pinned contract pack files (README.md, contract.json, vectors.json).
 *  4. Zero failed or skipped automated gates in manifest.automated_gates.
 *  5. Complete audit matrix coverage (G1..G6, A1..A5, 42 N-* controls, V1..V5,
 *     P2-1..P2-16) and strict honesty guard on external/owner gates (no
 *     fabricated external or counsel approvals).
 *  6. Existence on disk of every repo-relative platform file referenced in
 *     manifest.json.
 *  7. Redaction & zero-leakage scan across evidence/atum-id data artifacts and
 *     Phase 3 audit/rollout/session-log documentation (no private keys, raw
 *     JWTs, bearer secrets, session cookies, credentials in DSNs, JWK private
 *     scalars, or real PII).
 */

import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, lstatSync, readdirSync, readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const HERE = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(HERE, "..", "..");

const EXPECTED_MOON_SHA = "cc650d3bc8fcd1a5dff4bfdb27866efe590c584d";
const EXPECTED_PLATFORM_P0_SHA = "e4e3546c9bb3248e3c2fe236f8715de0e83559ce";
const EXPECTED_PLATFORM_WSX_SHA = "c4a738576c2363069382ed43a8d18e31cacd4682";
const EXPECTED_SDK_SHA = "0bf0e97d0b9454839098c5139c11a789325360ab";
const EXPECTED_RUNTIME_SHA = "e7849ce7cc5558d358913f8d0fcc7d020ec55e0f";
const EXPECTED_SPEC_MANIFEST_SHA =
  "836c3ecacca518e9325c3becaaeed17a208f9c2661a7378d30f6a537ac22b5dd";

const SHA40_RE = /^[0-9a-f]{40}$/;
const SHA256_RE = /^[0-9a-f]{64}$/;

const errors = [];

function check(cond, msg) {
  if (!cond) errors.push(msg);
}

function sha256File(absPath) {
  return createHash("sha256").update(readFileSync(absPath)).digest("hex");
}

function readJson(relPath) {
  const absPath = resolve(REPO_ROOT, relPath);
  if (!existsSync(absPath)) {
    errors.push(`Missing required file: ${relPath}`);
    return null;
  }
  try {
    return JSON.parse(readFileSync(absPath, "utf8"));
  } catch (err) {
    errors.push(`Invalid JSON in ${relPath}: ${err.message}`);
    return null;
  }
}

const manifest = readJson("evidence/atum-id/manifest.json");
const seam = readJson("evidence/atum-id/seam-proof.json");

if (manifest && seam) {
  // Bind the retained run to the harness bytes, independently of the commit
  // that packages its output. Rebuilding the evidence changes that commit.
  const git = (...args) => execFileSync("git", args, { cwd: REPO_ROOT, encoding: "utf8", stdio: "pipe" }).trim();
  check(seam.harnessTree === git("write-tree", "--prefix=tests/atum-id-seam/") &&
    seam.harnessTree === manifest.repositories?.platform?.harness_tree &&
    !git("diff", "--name-only", "--", "tests/atum-id-seam") &&
    !git("ls-files", "--others", "--exclude-standard", "tests/atum-id-seam"), "Harness tree mismatch");
  check(seam.platformMigrationsApplied === 616 && seam.moonMigrationsApplied === 9 &&
    /^v24\./.test(seam.nodeVersion) && /PostgreSQL\) 17\./.test(seam.pg17Version) &&
    Date.parse(seam.completedAt) >= Date.parse(seam.startedAt) &&
    manifest.generated_at === seam.completedAt, "Seam environment or timestamps differ");
  // 1. Schemas & SHAs
  check(
    manifest.schema === "atum.id.evidence-manifest/1",
    `Unexpected manifest schema: ${manifest.schema}`,
  );
  check(
    seam.schema === "atum.id.seam-proof/1",
    `Unexpected seam-proof schema: ${seam.schema}`,
  );

  const repos = manifest.repositories ?? {};
  check(
    repos.platform?.phase0_merged_main_sha === EXPECTED_PLATFORM_P0_SHA &&
      SHA40_RE.test(repos.platform.phase0_merged_main_sha),
    `Platform Phase 0 merged main SHA mismatch: ${repos.platform?.phase0_merged_main_sha}`,
  );
  check(
    repos.platform?.phase2_ws_x_commit_sha === EXPECTED_PLATFORM_WSX_SHA &&
      SHA40_RE.test(repos.platform.phase2_ws_x_commit_sha),
    `Platform WS-X commit SHA mismatch: ${repos.platform?.phase2_ws_x_commit_sha}`,
  );
  check(
    repos.moon?.phase1_merged_main_sha === EXPECTED_MOON_SHA &&
      SHA40_RE.test(repos.moon.phase1_merged_main_sha),
    `Moon merged main SHA mismatch: ${repos.moon?.phase1_merged_main_sha}`,
  );
  check(
    repos.sdk?.phase3a_merged_main_sha === EXPECTED_SDK_SHA &&
      SHA40_RE.test(repos.sdk.phase3a_merged_main_sha),
    `SDK merged main SHA mismatch: ${repos.sdk?.phase3a_merged_main_sha}`,
  );

  check(repos.platform.phase0_pr_url === "https://github.com/atum-platform/atum-platform/pull/1479" &&
    repos.platform.phase0_reviewed_head_sha === "7830629131af02e7036c87a92d5ef51f5b31b25d" &&
    repos.moon.phase1_pr_url === "https://github.com/moon-ai-vn/moon2-app/pull/614" &&
    repos.moon.phase1_pr_head_sha === "a73e733f9e05ddad41031e744f4089da236f8223" &&
    repos.sdk.phase3a_pr_url === "https://github.com/anka-ventures-labs/expert-app-sdk/pull/20" &&
    repos.sdk.phase3a_reviewed_head_sha === "55c39d8743927a043b2e59a96da243b319d63b00",
    "PR provenance differs");

  // 2. Cross-consistency between manifest.json and seam-proof.json
  check(
    seam.moonSha === repos.moon?.phase1_merged_main_sha,
    `seam-proof.json moonSha (${seam.moonSha}) !== manifest moon SHA (${repos.moon?.phase1_merged_main_sha})`,
  );
  check(
    seam.platformSha === EXPECTED_RUNTIME_SHA && repos.platform?.runtime_source_sha === seam.platformSha,
    "Runtime source mismatch",
  );
  check(
    seam.specManifestSha256 === manifest.frozen_contract?.manifest_sha256 &&
      seam.specManifestSha256 === EXPECTED_SPEC_MANIFEST_SHA,
    `Spec manifest SHA-256 mismatch between seam-proof (${seam.specManifestSha256}) and manifest (${manifest.frozen_contract?.manifest_sha256})`,
  );
  check(
    seam.summary?.verdict === "PASS" &&
      seam.summary?.total === 16 &&
      seam.summary?.passed === 16 &&
      seam.summary?.failed === 0 &&
      seam.summary?.skipped === 0 &&
      typeof seam.summary?.totalAssertions === "number" &&
      seam.summary.totalAssertions > 0,
    `seam-proof.json summary must be 16/16 PASS, 0 failed, 0 skipped: ${JSON.stringify(seam.summary)}`,
  );

  const expectedSeamIds = Array.from({ length: 16 }, (_, i) => `P2-${i + 1}`);
  const seamById = new Map((seam.cases ?? []).map((c) => [c.id, c]));
  check(
    seamById.size === 16 && seam.cases.length === 16 &&
      seam.cases.reduce((sum, c) => sum + c.assertions, 0) === seam.summary.totalAssertions,
    `Expected 16 unique cases in seam-proof.json, got ${seamById.size}`,
  );
  for (const id of expectedSeamIds) {
    const c = seamById.get(id);
    check(
      c && c.status === "passed" && Number.isSafeInteger(c.assertions) && c.assertions > 0 && !("error" in c),
      `seam-proof.json case ${id} missing, not passed, or has 0 assertions`,
    );
  }

  // 3. Live spec/atum-id/v1/PINNED-SHA256 verification
  const pinRel = manifest.frozen_contract?.pinned_sha256_path;
  const pinAbs = resolve(REPO_ROOT, "spec/atum-id/v1/PINNED-SHA256");
  check(pinRel === "spec/atum-id/v1/PINNED-SHA256" &&
    seam.specFileDigests?.["PINNED-SHA256"] === EXPECTED_SPEC_MANIFEST_SHA, "Bad pin path or digest");
  const vectors = readJson("spec/atum-id/v1/vectors.json").vectors;
  const kinds = Object.groupBy(vectors, v => v.kind);
  check(vectors.length === manifest.frozen_contract.vectors_total &&
    Object.entries(kinds).every(([k,v]) => manifest.frozen_contract.vector_breakdown[k] === v.length), "Vector counts differ");
  check(existsSync(pinAbs), `Missing PINNED-SHA256 at ${pinRel}`);
  if (existsSync(pinAbs)) {
    const livePinHash = sha256File(pinAbs);
    check(
      livePinHash === manifest.frozen_contract.manifest_sha256,
      `Live PINNED-SHA256 digest (${livePinHash}) !== manifest (${manifest.frozen_contract.manifest_sha256})`,
    );
    const lines = readFileSync(pinAbs, "utf8")
      .split(/\r?\n/)
      .map((l) => l.trim())
      .filter(Boolean);
    check(lines.length === 3, `Expected 3 entries in PINNED-SHA256, found ${lines.length}`);
    for (const line of lines) {
      const m = line.match(/^([0-9a-f]{64})\s{2}(.+)$/);
      check(Boolean(m), `Malformed PINNED-SHA256 line: ${line}`);
      if (!m || !["README.md","contract.json","vectors.json"].includes(m[2])) {
        errors.push("Unexpected pin entry");
        continue;
      }
      const [, expectedDigest, filename] = m;
      const fileAbs = resolve(dirname(pinAbs), filename);
      check(existsSync(fileAbs), `Pinned spec file missing: spec/atum-id/v1/${filename}`);
      if (existsSync(fileAbs)) {
        const actualDigest = sha256File(fileAbs);
        check(
          actualDigest === expectedDigest,
          `Live digest mismatch for spec/atum-id/v1/${filename}: ${actualDigest} !== ${expectedDigest}`,
        );
        const manifestFile = manifest.frozen_contract?.files?.[filename];
        check(
          manifestFile?.sha256 === expectedDigest && SHA256_RE.test(manifestFile.sha256),
          `Manifest digest mismatch for spec/atum-id/v1/${filename}: ${manifestFile?.sha256} !== ${expectedDigest}`,
        );
        check(
          seam.specFileDigests?.[filename] === expectedDigest,
          `seam-proof.json digest mismatch for ${filename}: ${seam.specFileDigests?.[filename]} !== ${expectedDigest}`,
        );
      }
    }
  }

  // 4. Automated gates — zero failures, zero skips
  const gates = manifest.automated_gates;
  const expectedGates = [
    ["GATE-SPEC-01", EXPECTED_PLATFORM_WSX_SHA, 315],
    ...Object.entries({"GATE-PLAT-LINEAGE":1724, "GATE-TIER-A-G1":5, "GATE-TIER-A-CONF":41,
      "GATE-TIER-A-E2E":1, "GATE-PLAT-PG17-DB":173}).map(([id,n]) => [id, repos.platform.phase0_reviewed_head_sha, n]),
    ["GATE-DEPLOY-CHAT", EXPECTED_RUNTIME_SHA, 118],
    ["GATE-MOON-PHASE1", repos.moon.phase1_pr_head_sha, 188],
    ["GATE-SDK-PHASE3A", repos.sdk.phase3a_reviewed_head_sha, 269],
    ["GATE-PHASE2-SEAM", EXPECTED_RUNTIME_SHA, 16],
  ];
  check(gates.length === expectedGates.length && expectedGates.every(([id, sha, total]) =>
    gates.some(g => g.id === id && g.repo_sha === sha && g.cases_total === total)), "Automated gate roster, revision or count differs");
  const seenGateIds = new Set();
  for (const g of gates ?? []) {
    check(!seenGateIds.has(g.id), `Duplicate automated_gate id: ${g.id}`);
    seenGateIds.add(g.id);
    check(g.status === "PASS", `Automated gate ${g.id} status is not PASS: ${g.status}`);
    check(g.failed === 0, `Automated gate ${g.id} has non-zero failed count: ${g.failed}`);
    check(g.skipped === 0, `Automated gate ${g.id} has non-zero skipped count: ${g.skipped}`);
    check(
      typeof g.passed === "number" && g.passed > 0 && g.passed === g.cases_total,
      `Automated gate ${g.id} passed/cases_total invalid: ${g.passed}/${g.cases_total}`,
    );
  }
  const seamGate = (gates ?? []).find((g) => g.id === "GATE-PHASE2-SEAM");
  check(
    seamGate &&
      seamGate.passed === 16 &&
      seamGate.assertions_total === seam.summary.totalAssertions &&
      seamGate.moon_sha === EXPECTED_MOON_SHA && seamGate.harness_tree === seam.harnessTree,
    "GATE-PHASE2-SEAM in manifest.json does not match seam-proof.json",
  );

  // 5. Audit matrices completeness & honesty guard
  const matrices = manifest.audit_matrices ?? {};
  const assertIds = (arr, expectedIds, label) => {
    const actualIds = (arr ?? []).map((x) => x.id);
    check(
      actualIds.length === expectedIds.length &&
        expectedIds.every((id, idx) => actualIds[idx] === id),
      `Matrix ${label} IDs mismatch. Expected [${expectedIds.join(",")}], got [${actualIds.join(",")}]`,
    );
  };

  assertIds(matrices.google_casa, ["G1", "G2", "G3", "G4", "G5", "G6"], "google_casa");
  assertIds(matrices.apple, ["A1", "A2", "A3", "A4", "A5"], "apple");
  const expectedSecurityIds = [
    "N-A1", "N-A2", "N-A3", "N-A4", "N-A5", "N-A6", "N-A7", "N-A8",
    "N-T1", "N-T2", "N-T3", "N-T4", "N-T5", "N-T6", "N-T7",
    "N-E1", "N-E2",
    "N-C1", "N-C2", "N-C3", "N-C4", "N-C5",
    "N-K1", "N-K2",
    "N-U1", "N-U2", "N-U3", "N-U4", "N-U5", "N-U6",
    "N-L1", "N-L2", "N-L3", "N-L4", "N-L5",
    "N-S1", "N-S2", "N-S3",
    "N-R1",
    "N-H1", "N-H2",
    "N-O1",
  ];
  assertIds(matrices.security_rfc9700_db, expectedSecurityIds, "security_rfc9700_db");
  assertIds(matrices.vietnam_pdpl, ["V1", "V2", "V3", "V4", "V5"], "vietnam_pdpl");
  assertIds(matrices.phase2_seam, expectedSeamIds, "phase2_seam");

  for (const item of matrices.security_rfc9700_db ?? []) {
    check(
      item.status === (item.id === "N-R1" ? "PARTIAL_LOCAL" : "PASS_AUTOMATED"),
      `Security control ${item.id} has unexpected status ${item.status}`,
    );
  }
  for (const item of matrices.phase2_seam ?? []) {
    const seamCase = seamById.get(item.id);
    check(
      item.status === "PASS_AUTOMATED" && seamCase && item.assertions === seamCase.assertions && item.title === seamCase.title,
      `phase2_seam ${item.id} does not match seam-proof.json assertions`,
    );
  }

  // Honesty guard: external/human/counsel gates must NOT fabricate approvals
  const byId = new Map(
    [
      ...(matrices.google_casa ?? []),
      ...(matrices.apple ?? []),
      ...(matrices.vietnam_pdpl ?? []),
    ].map((x) => [x.id, x]),
  );
  for (const externalId of ["G1", "G2", "G5", "G6", "A1", "A2", "A3", "A4", "A5", "V3", "V4", "V5"]) {
    check(
      byId.get(externalId)?.status === "PENDING_OWNER_GATE",
      `External/human/counsel gate ${externalId} must be PENDING_OWNER_GATE (never fabricated), got ${byId.get(externalId)?.status}`,
    );
  }

  check(
    manifest.program_status?.external_provider_approvals === "PENDING_OWNER_GATE" &&
      manifest.program_status?.counsel_sign_off === "PENDING_OWNER_GATE" &&
      repos.platform?.hosted_ci_status === "BLOCKED_BLACKSMITH_PAUSED" &&
      repos.moon?.hosted_ci_checks_passed === 4 && repos.moon?.hosted_ci_checks_skipped === 1 &&
      manifest.program_status?.live_production_exposure === false &&
      manifest.program_status?.public_rollout_authorized === false &&
      manifest.program_status?.default_login_changed === false,
    "program_status must honestly report dark/unactivated state",
  );

  // Owner gates O1..O7
  assertIds(manifest.owner_gates, ["O1", "O2", "O3", "O4", "O5", "O6", "O7"], "owner_gates");
  for (const og of manifest.owner_gates ?? []) {
    check(og.status === "OPEN", `Owner gate ${og.id} must be OPEN, got ${og.status}`);
  }

  assertIds(manifest.pre_activation_residuals, Array.from({length:11}, (_,i) =>
    "RES-" + String(i+1).padStart(2, "0")), "pre_activation_residuals");
  assertIds(manifest.pending_ci_and_staging_gates, ["PENDING-CI-PLAT", "PENDING-TIER-B-MAS",
    "PENDING-STAGING-SOAK"], "pending_ci_and_staging_gates");
  check(manifest.pending_ci_and_staging_gates.every(g => g.status === "PENDING_EXECUTION"), "External proof still pending");

  // 6. Verify every repo-relative platform file path referenced in manifest.json exists
  const referencedPlatformPaths = new Set();
  const addPath = (p) => {
    if (typeof p === "string" && p.length > 0) referencedPlatformPaths.add(p);
  };

  for (const p of Object.values(manifest.dossiers ?? {})) addPath(p);
  addPath(repos.platform?.migration_file);
  addPath(repos.platform?.rollback_file);
  addPath(repos.platform?.pgtap_file);
  addPath(repos.platform?.i1a_assembly_lock);
  addPath(repos.platform?.session_log);
  addPath(manifest.frozen_contract?.pinned_sha256_path);
  addPath(manifest.frozen_contract?.verifier_path);
  for (const f of Object.values(manifest.frozen_contract?.files ?? {})) addPath(f?.path);
  for (const p of manifest.frozen_contract?.related_contracts_preserved ?? []) addPath(p);

  const collectPlatformFiles = (list) => {
    for (const item of list ?? []) {
      addPath(item.artifact_path);
      for (const p of item.platform_files ?? []) addPath(p);
    }
  };
  collectPlatformFiles(manifest.automated_gates);
  collectPlatformFiles(matrices.google_casa);
  collectPlatformFiles(matrices.apple);
  collectPlatformFiles(matrices.security_rfc9700_db);
  collectPlatformFiles(matrices.vietnam_pdpl);
  collectPlatformFiles(matrices.phase2_seam);
  collectPlatformFiles(manifest.pre_activation_residuals);

  for (const relPath of referencedPlatformPaths) {
    const absPath = resolve(REPO_ROOT, relPath);
    check(absPath.startsWith(REPO_ROOT + "/") && existsSync(absPath) && lstatSync(absPath).isFile(),
      "Referenced platform file missing or outside repository");
  }

  // 7. Redaction & secret-leakage scan across Phase 3 artifacts & docs
  const scanTargets = [
    "evidence/atum-id/manifest.json",
    "evidence/atum-id/seam-proof.json",
    "docs/operations/atum-id-verification-and-security-audit.md",
    "docs/operations/atum-id-rollout.md",
    "docs/session-logs/2026-12-31-atum-id-seam-and-audit.md",
  ];

  // Reject unreviewed attachments, including nested files. Pins protect
  // free-form prose and opaque values that pattern checks cannot recognize.
  check(readdirSync(HERE).sort().join(",") === "manifest.json,seam-proof.json,verify-manifest.mjs",
    "Unexpected evidence attachment");
  const reviewed = [
    "015b1548e6785242861d1d0620447d8b128605e4169a2f1fac4c63975548ea65", // evidence/atum-id/manifest.json
    "ae59f6f2b71266c49b4f7e2328fe6dbcb0429613219962d00693838d4e5e2a90", // evidence/atum-id/seam-proof.json
    "9860116b8cd530f2e29afc235c020335084343ccee42d9f0765aee43adf9ecd6", // docs/operations/atum-id-verification-and-security-audit.md
    "008479a0e281a021416c18e17f7a8c19d43744f329b2fcf6de9cb6b78d45430b", // docs/operations/atum-id-rollout.md
    "51275a7d770d833d768860cd6a0a785bba47aa22f726fbd5d732cdd2447dfa4c", // docs/session-logs/2026-12-31-atum-id-seam-and-audit.md
  ];
  const redactionRules = [
    { name: "Credential field", re: /["']?(?:access_token|id_token|refresh_token|client_secret|client_assertion|claim_token|password|session_cookie|api_key|recovery_code)["']?\s*[:=]\s*["']?[^\s"'`<]{6,}/i },
    { name: "Session cookie", re: /(?:sb-[\w.-]+-auth-token(?:\.\d+)?|__Host-[\w.-]+)=[^;\s]+/i },
    { name: "PEM private key", re: /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/ },
    {
      name: "Raw compact JWT",
      re: /\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b/,
    },
    {
      name: "Raw Authorization Bearer token",
      re: /Bearer\s+[A-Za-z0-9._~+/-]{16,}/i,
    },
    {
      name: "Raw session/auth cookie value",
      re: /(?:Set-Cookie|Cookie):\s*[^;\r\n=]+=[^;\s]+/i,
    },
    {
      name: "Database password in DSN",
      re: /postgres(?:ql)?:\/\/[^:\s/]+:(?!<)[A-Za-z0-9._~+%-]{6,}@/i,
    },
    {
      name: "JWK private scalar d",
      re: /"d"\s*:\s*"[A-Za-z0-9_-]{20,}"/,
    },
    {
      name: "Provider API/PAT secret prefix",
      re: /\b(?:ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|sbp_[A-Za-z0-9]{20,}|sk_live_[A-Za-z0-9]{16,})\b/,
    },
    {
      name: "Personal email PII",
      re: /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[a-z]{2,}\b/i,
    },
    {
      name: "Phone PII",
      re: /\+[1-9]\d{8,14}\b/,
    },
  ];

  let scannedCount = 0;
  for (const relPath of scanTargets) {
    const absPath = resolve(REPO_ROOT, relPath);
    if (!existsSync(absPath)) {
      errors.push(`Redaction scan target missing: ${relPath}`);
      continue;
    }
    check(lstatSync(absPath).isFile() && sha256File(absPath) === reviewed[scannedCount], "Unreviewed content in " + relPath);
    scannedCount += 1;
    const text = readFileSync(absPath, "utf8");
    for (const rule of redactionRules) {
      if (rule.re.test(text)) {
        errors.push(`Redaction violation (${rule.name}) detected in ${relPath}`);
      }
    }
  }

  if (errors.length === 0) {
    console.log(
      `ATUM_ID_MANIFEST_OK schema=${manifest.schema} moon_sha=${EXPECTED_MOON_SHA.slice(0, 9)} seam=16/16 assertions=${seam.summary.totalAssertions} spec_pins=3/3 automated_gates=${gates.length} security_controls=${expectedSecurityIds.length} paths_verified=${referencedPlatformPaths.size} redacted_files=${scannedCount}`,
    );
    process.exit(0);
  }
}

console.error(`ATUM_ID_MANIFEST_FAILED (${errors.length} error${errors.length === 1 ? "" : "s"}):`);
// Never echo untrusted contents, even on malformed or leaked evidence.
for (const err of errors) {
  if (/^(Redaction violation|Unreviewed content)/.test(err)) console.error("  - " + err);
}
process.exit(1);
