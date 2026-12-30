import test from "node:test";
import assert from "node:assert/strict";
import { readFileSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { gzipSync } from "node:zlib";
import { createServer } from "node:https";
import { randomUUID } from "node:crypto";
import { assembleEvidence, validateEvidence, hash, unpackTransfer, artifactName } from "./app-submission-attestation.mjs";
import { domainRecheck, githubEvidence, withApplyRecheck } from "./app-promote-submission.mjs";
import { guardedGet } from "../apps/shell/src/lib/app-submissions/guarded-fetch.ts";

const origin = "https://moon.example";
const bundle_id = hash("bundle");
const submission_digest = hash("submission");
const source_sha256 = hash("archive");
const protocol_installed_tree_sha256 = "f525b642c3e387b7c126b81640e85359862efb84a913eadbf4ed1889eb5f2d60";
const devkit = { name: "@anka-ventures/expert-atum-devkit", version: "0.4.0" };
const app_revision = "1".repeat(40);
const declarations = hash("inputs");
const manifest = { bundle_id, submission_digest, source: { sha256: source_sha256 }, protocol_installed_tree_sha256, app_revision };
const expected = { manifest, declarations, origin, linking: true, runId: "712", commit: "2".repeat(40) };
const common = { ok: true, devkit, bundle_id, submission_digest, source_sha256, protocol_installed_tree_sha256 };
const local = { ...common, profile: "atum.app-local-conformance/1", app_revision, accepted_origin: origin,
  declarations_sha256: declarations, checks: [{ id: "S7", status: "pass" }] };
const live = { ...common, profile: "atum.app-live-probes/1", target_origin: origin,
  expected_revision: app_revision, observed_revision: app_revision, expected_declarations_sha256: declarations,
  observed_declarations_sha256: declarations, checks: ["health_pre", "health_post", "webhook_wrong_secret",
    "lifecycle_no_bearer", "lifecycle_random_bearer_untrusted_key", "lifecycle_malformed_body"]
    .map(name => ({ name, passed: true })) };

test("C4 evidence binds all nine fields independently and hashes exact retained bytes", () => {
  const { record, evidence_digest } = assembleEvidence(local, live, expected);
  assert.equal(evidence_digest, hash(JSON.stringify(record)));
  for (const key of ["submission_digest", "bundle_id", "source_archive_sha256", "deployed_revision",
    "target_origin", "protocol_tree_sha256", "devkit_version", "workflow_commit", "run_id"]) {
    assert.throws(() => validateEvidence({ ...record, [key]: "other" }, expected), new RegExp(key));
  }
  for (const key of ["observed_revision", "observed_declarations_sha256", "expected_declarations_sha256",
    "source_sha256", "target_origin", "ok"]) {
    assert.throws(() => assembleEvidence(local, { ...live, [key]: "other" }, expected), /attestation_mismatch/u);
  }
  for (const { name } of live.checks) {
    assert.throws(() => assembleEvidence(local, { ...live, checks: live.checks.filter(c => c.name !== name) }, expected), /missing_check/u);
    assert.throws(() => assembleEvidence(local, { ...live, checks: live.checks.map(c =>
      c.name === name ? { name, passed: false, detail: "unexpected HTTP 200" } : c) }, expected), /checks_failed/u);
  }
  assert.throws(() => assembleEvidence({ ...local, checks: [{ status: "fail" }] }, live, expected), /checks_failed/u);
});

test("C4 workflow provenance rejects failed, unrelated, non-default or expired artifacts", () => {
  const run = { id: 712, path: ".github/workflows/app-submission-attestation.yml", event: "workflow_dispatch",
    status: "completed", conclusion: "success", head_branch: "main", head_sha: expected.commit,
    head_repository: { full_name: "atum-platform/atum-platform" } };
  const artifact = { id: 77, name: artifactName, workflow_run: run };
  const api = (changes, status = "ahead", item = artifact) => path => {
    if (!path) return { default_branch: "main" };
    if (path.startsWith("/compare/")) return { status };
    if (path.includes("/artifacts?")) return { artifacts: [item] };
    if (path.endsWith("/zip")) return Buffer.from("wrong archive");
    return { ...run, ...changes };
  };
  for (const changes of [{ id: 1 }, { path: "other" }, { event: "push" }, { conclusion: "failure" },
    { head_branch: "feature" }, { head_repository: null }, { status: "queued" }]) {
    assert.throws(() => githubEvidence("712", api(changes)), /attestation_run/u);
  }
  assert.throws(() => githubEvidence("712", api({}, "diverged")), /attestation_commit/u);
  for (const changes of [{ expired: true }, { name: "other" }, { workflow_run: { ...run, id: 1 } }]) {
    assert.throws(() => githubEvidence("712", api({}, "ahead", { ...artifact, ...changes })), /attestation_artifact/u);
  }
  assert.throws(() => githubEvidence("712", api({})), /attestation_artifact_digest/u);
});

test("C4 transfer accepts only regular portable paths, and cannot overwrite", t => {
  const dir = mkdtempSync(join(tmpdir(), "c4-transfer-"));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const unpack = paths => unpackTransfer(gzipSync(JSON.stringify({ files: paths.map(path => [path, "AQID"]) })), join(dir, randomUUID()));
  unpack(["atum/app.json", "MANIFEST.json", "source.tar"]);
  for (const paths of [["../outside"], ["x/../../other"], ["/outside"], ["x\\y"], ["x", "x"]]) assert.throws(() => unpack(paths));
});

test("C4 workflow runs isolated before guarded live phase and authenticates the standalone helper", () => {
  const workflow = readFileSync(".github/workflows/app-submission-attestation.yml", "utf8");
  assert.ok(workflow.includes(hash(readFileSync("scripts/app-submission-attestation.mjs")) + "  runner.mjs"));
  for (const value of ["workflow_dispatch:", "permissions: {}", "ubuntu-latest", "--network none", "--read-only",
    "--user", "--memory", "--cpus", "timeout -k 5s 600s", "--ignore-scripts", "retention-days: 7", "--bundle /bundle",
    "sha256sum -c -", "runner.mjs prepare", "runner.mjs finish"]) assert.ok(workflow.includes(value), value);
  assert.ok(workflow.indexOf("--attest-local") < workflow.indexOf("--live-probe"));
  assert.doesNotMatch(workflow, /secrets\.|DATABASE_URL|SERVICE_ROLE|SIGNING_KEY|actions\/checkout/u);
});

test("C4 uses fresh proof for apply, refuses mismatch and keeps legacy executions unchanged", async () => {
  const record = { normalized_origin: origin, submission_id: randomUUID(), domain_proof: { token_digest: hash("token") } };
  let calls = 0;
  const fetchProof = async (target, id) => {
    assert.equal(target, origin);
    assert.equal(id, record.submission_id);
    calls++;
    return { digest: hash("token") };
  };
  const sign = await domainRecheck(record, fetchProof);
  const registry = { reviewRecord: JSON.stringify(record), signRecheck: sign };
  const checked = await withApplyRecheck(registry, fetchProof);
  assert.equal(calls, 2);
  assert.deepEqual(checked.rechecks.sign, sign);
  assert.equal(checked.rechecks.apply.outcome, "passed");
  assert.equal(await withApplyRecheck(null, fetchProof), null);
  await assert.rejects(withApplyRecheck(registry, async () => ({ digest: hash("different") })), /domain_recheck_failed/u);
});

test("C4 guarded HTTP denies origin escape, mixed DNS, redirects, excess bytes and slow drip", async t => {
  await assert.rejects(guardedGet(origin, "//other.example"), /target_denied/u);
  await assert.rejects(guardedGet(origin, "/x", { lookupImpl: async () => [{ address: "8.8.8.8" },
    { address: "169.254.169.254" }] }), /address_denied/u);
  const fixture = name => readFileSync(`apps/shell/src/lib/actions/fixtures/moon-lifecycle-test-${name}.pem`);
  const ca = fixture("cert");
  const server = createServer({ cert: ca, key: fixture("key") }, (req, res) => {
    if (req.url === "/oversize") return res.end("x".repeat(70_000));
    if (req.url === "/slow") {
      const timer = setInterval(() => res.write("a"), 10);
      res.once("close", () => clearInterval(timer));
      return;
    }
    res.writeHead(302, { location: req.url === "/private" ? "https://127.0.0.1/" : "https://other.example/" }).end();
  });
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());
  const target = origin + ":" + server.address().port;
  for (const [path, reason] of [["/private", "redirect"], ["/public", "redirect"], ["/oversize", "too_large"], ["/slow", "timeout"]]) {
    let calls = 0;
    await assert.rejects(guardedGet(target, path, { ca, maxBytes: 65536, timeoutMilliseconds: 300,
      lookupImpl: async () => [{ address: ++calls === 1 ? "127.0.0.1" : "10.0.0.1" }],
      isAllowedAddress: addr => addr === "127.0.0.1" }), new RegExp(reason));
    assert.equal(calls, 1);
  }
});
