// This file also runs standalone in the permissions:{} runner. No repository dependencies.
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { gunzipSync } from "node:zlib";

export const hash = bytes => createHash("sha256").update(bytes).digest("hex");
export const artifactName = "app-submission-attestation";
const devkit = "@anka-ventures/expert-atum-devkit";

export function unpackTransfer(bytes, directory) {
  const { files } = JSON.parse(gunzipSync(bytes, { maxOutputLength: 13 * 1024 * 1024 }));
  mkdirSync(directory, { mode: 0o700 });
  for (const [path, data] of files) {
    if (!path.split("/").every(part => /^[a-zA-Z0-9_.-]+$/u.test(part) && part !== "." && part !== "..")) {
      throw new Error("invalid_bundle_path");
    }
    const dest = join(directory, path);
    mkdirSync(dirname(dest), { recursive: true });
    writeFileSync(dest, Buffer.from(data, "base64"), { flag: "wx" });
  }
}

export function validateEvidence(record, { manifest, origin, declarations, commit, runId, linking }) {
  const expect = (actual, expected, field) => {
    if (actual !== expected || expected == null) throw new Error(`refused:attestation_mismatch:${field}`);
  };
  const local = record.local_conformance;
  const live = record.live_probes;
  expect(manifest.protocol_installed_tree_sha256, "f525b642c3e387b7c126b81640e85359862efb84a913eadbf4ed1889eb5f2d60", "protocol_tree_sha256");
  expect(record.profile, "atum.app-attestation/1", "profile");
  expect(local?.profile, "atum.app-local-conformance/1", "local_conformance");
  expect(live?.profile, "atum.app-live-probes/1", "live_probes");
  if (!/^[0-9a-f]{40}$/u.test(commit) || !/^[1-9][0-9]*$/u.test(runId)) throw new Error("invalid_run");
  for (const [field, expected] of Object.entries({
    submission_digest: manifest.submission_digest, bundle_id: manifest.bundle_id,
    source_archive_sha256: manifest.source.sha256, deployed_revision: manifest.app_revision,
    target_origin: origin, protocol_tree_sha256: manifest.protocol_installed_tree_sha256,
    devkit_version: "0.4.0", workflow_commit: commit, run_id: runId,
  })) expect(record[field], expected, field);
  for (const phase of [local, live]) {
    expect(phase.ok, true, phase.profile);
    expect(phase.bundle_id, record.bundle_id, "bundle_id");
    expect(phase.submission_digest, record.submission_digest, "submission_digest");
    expect(phase.source_sha256, record.source_archive_sha256, "source_archive_sha256");
    expect(phase.protocol_installed_tree_sha256, record.protocol_tree_sha256, "protocol_tree_sha256");
    expect(phase.devkit?.name, devkit, "devkit");
    expect(phase.devkit.version, record.devkit_version, "devkit_version");
    if (!Array.isArray(phase.checks) || !phase.checks.length) throw new Error("attestation_checks_missing");
  }
  expect(local.app_revision, manifest.app_revision, "local_revision");
  expect(local.accepted_origin, origin, "accepted_origin");
  expect(live.target_origin, origin, "target_origin");
  for (const revision of [live.expected_revision, live.observed_revision]) expect(revision, manifest.app_revision, "revision");
  for (const digest of [local.declarations_sha256, live.expected_declarations_sha256, live.observed_declarations_sha256]) {
    expect(digest, declarations, "declarations_sha256");
  }
  if (!local.checks.some(c => c.status === "pass") ||
      local.checks.some(c => !["pass", "platform_side"].includes(c.status)) || live.checks.some(c => c.passed !== true)) {
    throw new Error("attestation_checks_failed");
  }
  const required = ["health_pre", "health_post", "webhook_wrong_secret"];
  if (linking) required.push("lifecycle_no_bearer", "lifecycle_random_bearer_untrusted_key", "lifecycle_malformed_body");
  for (const name of required) if (!live.checks.some(c => c.name === name)) throw new Error(`missing_check:${name}`);
}

export function assembleEvidence(local, live, expected) {
  const record = {
    profile: "atum.app-attestation/1", bundle_id: local.bundle_id, submission_digest: local.submission_digest,
    source_archive_sha256: local.source_sha256, deployed_revision: live.observed_revision, target_origin: live.target_origin,
    protocol_tree_sha256: local.protocol_installed_tree_sha256, devkit_version: local.devkit.version,
    workflow_commit: expected.commit, run_id: expected.runId, local_conformance: local, live_probes: live,
  };
  validateEvidence(record, expected);
  return { evidence_digest: hash(JSON.stringify(record)), record };
}

if (import.meta.main) {
  const read = name => JSON.parse(readFileSync(name, "utf8"));
  const { BUNDLE_ID, SUBMISSION_DIGEST, ORIGIN, GITHUB_SHA, GITHUB_RUN_ID } = process.env;
  const sdk = await import("./trusted/node_modules/@anka-ventures/expert-atum-devkit/dist/index.js");
  if (process.argv[2] === "prepare") unpackTransfer(readFileSync("transfer.gz"), "bundle");
  const protocol = sdk.resolveTrustedAppProtocol({ appDir: "bundle", trustedProtocolPath: "trusted/node_modules/@atum-platform/app-protocol" });
  const vetted = sdk.verifyVettedV2BundleDir("bundle", protocol, {
    bundleId: BUNDLE_ID, submissionDigest: SUBMISSION_DIGEST, origin: ORIGIN,
  });
  if (process.argv[2] === "finish") {
    const result = assembleEvidence(read("local.json"), read("live.json"), {
      manifest: read("bundle/MANIFEST.json"), origin: ORIGIN, declarations: vetted.declarationsSha256,
      commit: GITHUB_SHA, runId: GITHUB_RUN_ID, linking: !!vetted.submission.endpoints.lifecycle_path,
    });
    writeFileSync("evidence.json", JSON.stringify(result));
    console.log("evidence_digest", result.evidence_digest);
  }
}
