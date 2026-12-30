import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";

import { sha256, validateInertEnvironment, verifyAndyRepository, verifyAssembly } from "./verify-i1a-canary-assembly.mjs";

test("the Andy source lock records current authorization and pins local release bytes", () => {
  const { lock, andyVerified, artifactDigest, fixtureDigest, reviewedFileCount } = verifyAssembly();
  assert.equal(lock.gates.s0_b, "REPLACED-BY-CURRENT-ACCEPTANCE-2026-09-09");
  // s0_c carries the 2026-08-17 owner waiver (demo-scoped, founder-only); the exact
  // recorded value is still pinned so any drift from the ruled string fails.
  assert.equal(lock.gates.s0_c, "REPLACED-BY-CURRENT-ACCEPTANCE-2026-09-09");
  assert.equal(lock.waiver.date, "2026-09-09");
  assert.equal(lock.gates.deployed_andy_to_shell_real_byte_seam, "UNPASSED");
  assert.equal(andyVerified, false);
  assert.equal(artifactDigest, lock.components.protocol.artifact_sha256);
  assert.equal(fixtureDigest, lock.components.protocol.fixture_sha256);
  assert.equal(reviewedFileCount, 6);
});

test("the I1A lock rejects lineage, gate, digest, and reviewed-path mutations", () => {
  const root = mkdtempSync(join(tmpdir(), "i1a-lock-"));
  const source = JSON.parse(readFileSync(new URL("../releases/i1a-andy-canary-assembly.lock.json", import.meta.url), "utf8"));
  try {
    for (const [name, mutate, expected] of [
      ["lineage", (lock) => { lock.components.atum.migration_max = "0044"; }, /atum_migration_max/u],
      ["gate", (lock) => { lock.gates.s0_b = "PASS"; }, /gate_s0_b/u],
      ["digest", (lock) => { lock.components.atum.reviewed_files["apps\/shell\/src\/lib\/specialists\/dispatch.ts"] = "0".repeat(64); }, /atum_reviewed_commit_file_apps\/shell\/src\/lib\/specialists\/dispatch.ts/u],
      ["path", (lock) => { delete lock.components.atum.reviewed_files["apps\/shell\/src\/lib\/specialists\/config.ts"]; }, /atum_reviewed_file_set/u],
      ["shared-transport", (lock) => { lock.components.atum.reviewed_files["apps/shell/src/lib/provider-turn.ts"] = "0".repeat(64); }, /atum_reviewed_commit_file_apps\/shell\/src\/lib\/provider-turn.ts/u],
    ]) {
      const lock = structuredClone(source);
      mutate(lock);
      const path = join(root, `${name}.json`);
      writeFileSync(path, `${JSON.stringify(lock, null, 2)}\n`);
      assert.throws(() => verifyAssembly({ assemblyLockPath: path }), expected);
    }
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("inert environment validation accepts disabled matching credentials without revealing them", () => {
  const result = validateInertEnvironment({
    NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED: "false",
    ATUM_ANDY_CANARY_USER_IDS: "",
    ANDY_ATUM_BASE_URL: "https://andy-staging.example",
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ andy: { platform_to_app: ["current", "previous"] } }),
    ANDY_ATUM_PROVIDER_ENABLED: "false",
    ATUM_PLATFORM_TOKEN_CURRENT: "current",
    ATUM_PLATFORM_TOKEN_PREVIOUS: "previous",
  });
  assert.equal(Object.values(result.presence).every(Boolean), true);
});

test("inert environment validation rejects every activation surface", () => {
  const baseline = {
    NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED: "false",
    ATUM_ANDY_CANARY_USER_IDS: "",
    ANDY_ATUM_BASE_URL: "https://andy-staging.example",
    ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ andy: { platform_to_app: ["current"] } }),
    ANDY_ATUM_PROVIDER_ENABLED: "false",
    ATUM_PLATFORM_TOKEN_CURRENT: "current",
  };
  for (const environment of [
    {},
    { ...baseline, NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED: "true" },
    { ...baseline, ATUM_ANDY_CANARY_USER_IDS: "34125847-7f5e-4052-a848-ce40cc43abdd" },
    { ...baseline, ANDY_ATUM_PROVIDER_ENABLED: "true" },
    { ...baseline, ATUM_PLATFORM_TOKEN: "legacy" },
    { ...baseline, ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ Andy: { platform_to_app: ["current"] } }) },
    { ...baseline, ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ andy: { platform_to_app: [] } }), ATUM_PLATFORM_TOKEN_CURRENT: "" },
  ]) assert.throws(() => validateInertEnvironment(environment), /I1A_ASSEMBLY_INVALID/u);
});

test("credential validation fails closed on missing, mismatched, or excessive rotation values", () => {
  for (const environment of [
    {
      NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED: "false", ATUM_ANDY_CANARY_USER_IDS: "",
      ANDY_ATUM_BASE_URL: "https://andy-staging.example", ANDY_ATUM_PROVIDER_ENABLED: "false",
      ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ andy: { platform_to_app: ["one"] } }), ATUM_PLATFORM_TOKEN_CURRENT: "two",
    },
    {
      NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED: "false", ATUM_ANDY_CANARY_USER_IDS: "",
      ANDY_ATUM_BASE_URL: "https://andy-staging.example", ANDY_ATUM_PROVIDER_ENABLED: "false",
      ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ andy: { platform_to_app: ["one", "two", "three"] } }),
      ATUM_PLATFORM_TOKEN_CURRENT: "one", ATUM_PLATFORM_TOKEN_PREVIOUS: "two",
    },
    {
      NEXT_PUBLIC_ATUM_ANDY_ACTIONS_ENABLED: "false", ATUM_ANDY_CANARY_USER_IDS: "",
      ANDY_ATUM_BASE_URL: "https://andy-staging.example", ANDY_ATUM_PROVIDER_ENABLED: "false",
      ATUM_APP_SERVICE_CREDENTIALS: JSON.stringify({ moon: { platform_to_app: ["one"] } }),
      ATUM_PLATFORM_TOKEN_CURRENT: "two",
    },
  ]) assert.throws(() => validateInertEnvironment(environment), /I1A_ASSEMBLY_INVALID/u);
});

test("cross-repository verification resolves a real commit and exact bytes", () => {
  const root = mkdtempSync(join(tmpdir(), "i1a-andy-"));
  try {
    execFileSync("git", ["init", "-q"], { cwd: root });
    execFileSync("git", ["config", "user.email", "i1a@example.test"], { cwd: root });
    execFileSync("git", ["config", "user.name", "I1A Fixture"], { cwd: root });
    mkdirSync(join(root, "deploy"), { recursive: true });
    mkdirSync(join(root, "vendor/atum-0.7.6"), { recursive: true });
    const protocolLockBytes = readFileSync(new URL("../releases/atum-protocol-0.7.6.lock.json", import.meta.url));
    const manifest = {
      enabled: false,
      wire_profile: "atum.turn-memory/1",
      protocol_package: { sha256: "artifact" },
      fixture_pack: { sha256: "fixture" },
    };
    const manifestBytes = Buffer.from(`${JSON.stringify(manifest)}\n`);
    writeFileSync(join(root, "deploy/atum-turn-provider.json"), manifestBytes);
    writeFileSync(join(root, "vendor/atum-0.7.6/atum-protocol-0.7.6.lock.json"), protocolLockBytes);
    execFileSync("git", ["add", "deploy/atum-turn-provider.json", "vendor/atum-0.7.6/atum-protocol-0.7.6.lock.json"], { cwd: root });
    execFileSync("git", ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false", "commit", "-qm", "fixture"], { cwd: root });
    const commit = execFileSync("git", ["rev-parse", "HEAD"], { cwd: root, encoding: "utf8" }).trim();
    const lock = {
      components: {
        andy: { commit, provider_manifest: { path: "deploy/atum-turn-provider.json", sha256: sha256(manifestBytes) } },
        protocol: {
          wire_profile: manifest.wire_profile,
          artifact_sha256: manifest.protocol_package.sha256,
          fixture_sha256: manifest.fixture_pack.sha256,
          andy_release_lock_path: "vendor/atum-0.7.6/atum-protocol-0.7.6.lock.json",
        },
      },
    };
    assert.equal(verifyAndyRepository(root, lock, protocolLockBytes), true);
    assert.throws(() => verifyAndyRepository(root, { ...lock, components: { ...lock.components, andy: { ...lock.components.andy, commit: "0".repeat(40) } } }, protocolLockBytes), /andy_commit_unavailable/u);
    assert.throws(() => verifyAndyRepository(root, { ...lock, components: { ...lock.components, andy: { ...lock.components.andy, provider_manifest: { ...lock.components.andy.provider_manifest, sha256: "0".repeat(64) } } } }, protocolLockBytes), /andy_manifest_checksum/u);
    assert.throws(() => verifyAndyRepository(root, lock, Buffer.from("different lock bytes")), /cross_repo_protocol_lock_bytes/u);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("the verifier has no write or network capability", () => {
  const source = readFileSync(new URL("./verify-i1a-canary-assembly.mjs", import.meta.url), "utf8");
  assert.doesNotMatch(source, /from "node:(?:http|https|net|tls|fs\/promises)"/u);
  assert.doesNotMatch(source, /\b(?:fetch|writeFile|appendFile|rm|unlink|rename)\w*\s*\(/u);
});
