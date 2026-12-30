import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "../../..");
const lockPath = join(root, "releases/atum-protocol-0.7.7.lock.json");
const lock = JSON.parse(readFileSync(lockPath, "utf8"));
const fail = (message: string): never => { throw new Error(message); };
const digest = (path: string) => createHash("sha256").update(readFileSync(path)).digest("hex");

if (lock.schema !== "atum.s1d-release-lock/1") fail("unsupported release-lock schema");
if (!/^[0-9a-f]{40}$/u.test(lock.source_commit)) fail("source_commit must be exact");
if (lock.package.name !== "@atum/protocol" || lock.package.version !== "0.7.7") fail("package identity drift");
if (lock.fixture_pack.version !== "v7"
  || lock.fixture_pack.profile !== "atum.audience-one.agent-session-attach/1"
  || lock.fixture_pack.wire_profile !== "atum.agent-session-attach/1") fail("fixture identity drift");
const artifactPath = join(root, "releases", lock.package.artifact);
const artifactDigest = digest(artifactPath);
if (artifactDigest !== lock.package.sha256) fail(`artifact checksum mismatch expected=${lock.package.sha256} actual=${artifactDigest}`);
const fixtureDigest = digest(join(root, "spec/audience-one/v7/agent-session-attach-contract.json"));
if (fixtureDigest !== lock.fixture_pack.sha256) fail(`fixture checksum mismatch expected=${lock.fixture_pack.sha256} actual=${fixtureDigest}`);
const pin = readFileSync(join(root, "spec/audience-one/v7/PINNED-SHA256"), "utf8").trim();
const predecessorPin = readFileSync(join(root, "spec/audience-one/v6/PINNED-SHA256"), "utf8").trim();
const reusedPin = readFileSync(join(root, "spec/audience-one/v4/PINNED-SHA256"), "utf8").trim();
if (pin !== fixtureDigest || lock.cross_pins.predecessor_v6 !== predecessorPin
  || lock.cross_pins.reused_v4 !== reusedPin) fail("fixture or cross-pin drift");
const source = spawnSync("git", ["cat-file", "-e", `${lock.source_commit}^{commit}`], { cwd: root, encoding: "utf8" });
if (source.status !== 0) fail("source commit is unavailable");
const listing = spawnSync("tar", ["-tzf", artifactPath], { encoding: "utf8" });
if (listing.status !== 0) fail(`cannot inspect artifact: ${listing.stderr}`);
for (const required of [
  "package/package.json", "package/dist/esm/index.js", "package/dist/esm/index.d.ts",
  "package/dist/esm/agent-session-attach.js", "package/dist/esm/agent-session-attach.d.ts",
  "package/dist/cjs/index.js", "package/dist/cjs/agent-session-attach.js", "package/conformance/verify.py",
]) {
  if (!listing.stdout.split("\n").includes(required)) fail(`artifact missing ${required}`);
}
const packedManifest = spawnSync("tar", ["-xOzf", artifactPath, "package/package.json"], { encoding: "utf8" });
if (packedManifest.status !== 0) fail(`cannot read packaged manifest: ${packedManifest.stderr}`);
const manifest = JSON.parse(packedManifest.stdout);
if (manifest.name !== lock.package.name || manifest.version !== lock.package.version) {
  fail(`packaged identity mismatch expected=${lock.package.name}@${lock.package.version} actual=${manifest.name}@${manifest.version}`);
}
console.log(`S1D_RELEASE_OK version=${lock.package.version} source=${lock.source_commit} artifact_sha256=${artifactDigest} fixture_sha256=${fixtureDigest}`);
