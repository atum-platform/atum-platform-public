import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "../../..");
const lock = JSON.parse(readFileSync(join(root, "releases/atum-protocol-0.7.12.lock.json"), "utf8"));
const fail = (message: string): never => { throw new Error(message); };
const digest = (value: Uint8Array | string) => createHash("sha256").update(value).digest("hex");
const command = (program: string, args: string[]) => {
  const result = spawnSync(program, args, { cwd: root, encoding: null });
  if (result.status !== 0) fail(`${program} failed: ${Buffer.from(result.stderr).toString("utf8")}`);
  return Buffer.from(result.stdout);
};

if (lock.schema !== "atum.app-lifecycle-release-lock/1") fail("unsupported release-lock schema");
if (!/^[0-9a-f]{40}$/u.test(lock.source_commit)) fail("source_commit must be exact");
if (lock.package.name !== "@atum/protocol" || lock.package.version !== "0.7.12") fail("package identity drift");
if (lock.contract_pack.profile !== "atum.app-lifecycle/2") fail("contract identity drift");

const artifactPath = join(root, "releases", lock.package.artifact);
const artifactDigest = digest(readFileSync(artifactPath));
if (artifactDigest !== lock.package.sha256) fail("artifact checksum mismatch");

const contractPath = join(root, "spec/lifecycle/v2/lifecycle-contract.json");
const contractDigest = digest(readFileSync(contractPath));
const contractPin = readFileSync(join(root, "spec/lifecycle/v2/PINNED-SHA256"), "utf8").trim();
if (contractPin !== contractDigest || lock.contract_pack.sha256 !== contractDigest) fail("contract pin drift");

const predecessorLock = readFileSync(join(root, "releases/atum-protocol-0.7.11.lock.json"));
if (digest(predecessorLock) !== lock.cross_pins.predecessor_release_lock_sha256) fail("predecessor lock drift");

command("git", ["cat-file", "-e", `${lock.source_commit}^{commit}`]);
const sourceManifest = JSON.parse(command("git", ["show", `${lock.source_commit}:packages/protocol/package.json`]).toString("utf8"));
if (sourceManifest.name !== lock.package.name || sourceManifest.version !== lock.package.version) fail("source identity drift");
if (digest(command("git", ["show", `${lock.source_commit}:spec/lifecycle/v2/lifecycle-contract.json`])) !== contractDigest) fail("source contract drift");

const sourceMembers = command("git", [
  "ls-tree", "-r", "--name-only", lock.source_commit, "--",
  "packages/protocol/README.md", "packages/protocol/conformance", "packages/protocol/dist",
]).toString("utf8").split("\n").filter(Boolean).map((path) => `package/${path.slice("packages/protocol/".length)}`);
const expectedMembers = [...sourceMembers, "package/package.json"].sort();
const listing = command("tar", ["-tzf", artifactPath]).toString("utf8").split("\n").filter(Boolean).sort();
if (JSON.stringify(listing) !== JSON.stringify(expectedMembers)) fail("artifact member-set drift");

const packedManifest = JSON.parse(command("tar", ["-xOzf", artifactPath, "package/package.json"]).toString("utf8"));
if (packedManifest.name !== lock.package.name || packedManifest.version !== lock.package.version) fail("packaged identity mismatch");
for (const member of sourceMembers) {
  const relative = member.slice("package/".length);
  const packed = command("tar", ["-xOzf", artifactPath, member]);
  const source = command("git", ["show", `${lock.source_commit}:packages/protocol/${relative}`]);
  if (!packed.equals(source)) fail(`artifact/source mismatch ${relative}`);
}

console.log(`LIFECYCLE_RELEASE_OK version=${lock.package.version} source=${lock.source_commit} artifact_sha256=${artifactDigest} contract_sha256=${contractDigest}`);
