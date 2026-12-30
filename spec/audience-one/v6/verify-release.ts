import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "../../..");
const lockPath = join(root, "releases/atum-protocol-0.7.6.lock.json");
const lock = JSON.parse(readFileSync(lockPath, "utf8"));
const fail = (message: string): never => { throw new Error(message); };
const digest = (path: string) => createHash("sha256").update(readFileSync(path)).digest("hex");

if (lock.schema !== "atum.s1c-release-lock/1") fail("unsupported release-lock schema");
if (!/^[0-9a-f]{40}$/u.test(lock.source_commit)) fail("source_commit must be exact");
if (lock.package.name !== "@atum/protocol" || lock.package.version !== "0.7.6") fail("package identity drift");
if (lock.fixture_pack.version !== "v6" || lock.fixture_pack.wire_profile !== "atum.turn-memory/1") fail("fixture identity drift");
for (const field of [lock.responsibility.app_domain_and_crisis_owner, lock.responsibility.platform_owner,
  lock.responsibility.platform_duties, lock.retention.external_memory, lock.retention.host_decision]) {
  if (typeof field !== "string" || field.trim() === "") fail("responsibility/retention metadata must be nonblank");
}
const artifactPath = join(root, "releases", lock.package.artifact);
const artifactDigest = digest(artifactPath);
if (artifactDigest !== lock.package.sha256) fail(`artifact checksum mismatch expected=${lock.package.sha256} actual=${artifactDigest}`);
const fixtureDigest = digest(join(root, "spec/audience-one/v6/turn-memory-contract.json"));
if (fixtureDigest !== lock.fixture_pack.sha256) fail(`fixture checksum mismatch expected=${lock.fixture_pack.sha256} actual=${fixtureDigest}`);
const pin = readFileSync(join(root, "spec/audience-one/v6/PINNED-SHA256"), "utf8").trim();
if (pin !== fixtureDigest) fail("fixture pin drift");
const listing = spawnSync("tar", ["-tzf", artifactPath], { encoding: "utf8" });
if (listing.status !== 0) fail(`cannot inspect artifact: ${listing.stderr}`);
for (const required of ["package/package.json", "package/dist/esm/index.js", "package/dist/esm/index.d.ts",
  "package/dist/cjs/index.js", "package/dist/cjs/adapter.js", "package/conformance/verify.py"]) {
  if (!listing.stdout.split("\n").includes(required)) fail(`artifact missing ${required}`);
}
const packedManifest = spawnSync("tar", ["-xOzf", artifactPath, "package/package.json"], { encoding: "utf8" });
if (packedManifest.status !== 0) fail(`cannot read packaged manifest: ${packedManifest.stderr}`);
const manifest = JSON.parse(packedManifest.stdout);
if (manifest.name !== lock.package.name || manifest.version !== lock.package.version) {
  fail(`packaged identity mismatch expected=${lock.package.name}@${lock.package.version} actual=${manifest.name}@${manifest.version}`);
}
console.log(`S1C_RELEASE_OK version=${lock.package.version} source=${lock.source_commit} artifact_sha256=${artifactDigest} fixture_sha256=${fixtureDigest}`);
