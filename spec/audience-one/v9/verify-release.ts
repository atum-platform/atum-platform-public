import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "../../..");
const lock = JSON.parse(readFileSync(join(root, "releases/atum-protocol-0.7.9.lock.json"), "utf8"));
const fail = (message: string): never => { throw new Error(message); };
const digest = (value: Uint8Array | string) => createHash("sha256").update(value).digest("hex");
const command = (program: string, args: string[]) => {
  const result = spawnSync(program, args, { cwd: root, encoding: null });
  if (result.status !== 0) fail(`${program} failed: ${Buffer.from(result.stderr).toString("utf8")}`);
  return Buffer.from(result.stdout);
};

if (lock.schema !== "atum.s1f-release-lock/1") fail("unsupported release-lock schema");
if (!/^[0-9a-f]{40}$/u.test(lock.source_commit)) fail("source_commit must be exact");
if (lock.package.name !== "@atum/protocol" || lock.package.version !== "0.7.9") fail("package identity drift");
if (lock.fixture_pack.version !== "v9"
  || lock.fixture_pack.profile !== "atum.audience-one.memory-origin/1"
  || JSON.stringify(lock.fixture_pack.wire_profiles) !== JSON.stringify(["atum.audience-one/1", "atum.approval-surface/2"])) fail("fixture identity drift");

const artifactPath = join(root, "releases", lock.package.artifact);
const artifactDigest = digest(readFileSync(artifactPath));
if (artifactDigest !== lock.package.sha256) fail("artifact checksum mismatch");
const fixturePath = join(root, "spec/audience-one/v9/memory-origin-contract.json");
const fixtureDigest = digest(readFileSync(fixturePath));
const pin = readFileSync(join(root, "spec/audience-one/v9/PINNED-SHA256"), "utf8").trim();
const predecessor = readFileSync(join(root, "spec/audience-one/v8/PINNED-SHA256"), "utf8").trim();
const device = readFileSync(join(root, "spec/audience-one/v2/PINNED-SHA256"), "utf8").trim();
const approval = readFileSync(join(root, "spec/audience-one/v5/PINNED-SHA256"), "utf8").trim();
if (pin !== fixtureDigest || lock.fixture_pack.sha256 !== fixtureDigest
  || lock.cross_pins.predecessor_v8 !== predecessor || lock.cross_pins.reused_v2 !== device
  || lock.cross_pins.reused_v5 !== approval) fail("fixture or cross-pin drift");

command("git", ["cat-file", "-e", `${lock.source_commit}^{commit}`]);
const sourceManifest = JSON.parse(command("git", ["show", `${lock.source_commit}:packages/protocol/package.json`]).toString("utf8"));
if (sourceManifest.name !== lock.package.name || sourceManifest.version !== lock.package.version) fail("source identity drift");
if (digest(command("git", ["show", `${lock.source_commit}:spec/audience-one/v9/memory-origin-contract.json`])) !== fixtureDigest) fail("source fixture drift");

const expectedMembers = [
  "package/README.md",
  "package/conformance/action-canonicalization.json", "package/conformance/verify.py",
  "package/dist/cjs/adapter.js", "package/dist/cjs/agent-session-attach.js", "package/dist/cjs/agent-session.js",
  "package/dist/cjs/approval-surface.js", "package/dist/cjs/conformance/action-vectors.js",
  "package/dist/cjs/conformance/cli.js", "package/dist/cjs/conformance/index.js", "package/dist/cjs/device-shared.js",
  "package/dist/cjs/host-fs.js", "package/dist/cjs/index.js", "package/dist/cjs/internal-schemas.js",
  "package/dist/cjs/package.json",
  "package/dist/esm/adapter.d.ts", "package/dist/esm/adapter.d.ts.map", "package/dist/esm/adapter.js",
  "package/dist/esm/agent-session-attach.d.ts", "package/dist/esm/agent-session-attach.d.ts.map",
  "package/dist/esm/agent-session-attach.js", "package/dist/esm/agent-session.d.ts",
  "package/dist/esm/agent-session.d.ts.map", "package/dist/esm/agent-session.js",
  "package/dist/esm/approval-surface.d.ts", "package/dist/esm/approval-surface.d.ts.map",
  "package/dist/esm/approval-surface.js", "package/dist/esm/conformance/action-vectors.d.ts",
  "package/dist/esm/conformance/action-vectors.d.ts.map", "package/dist/esm/conformance/action-vectors.js",
  "package/dist/esm/conformance/cli.d.ts", "package/dist/esm/conformance/cli.d.ts.map",
  "package/dist/esm/conformance/cli.js", "package/dist/esm/conformance/index.d.ts",
  "package/dist/esm/conformance/index.d.ts.map", "package/dist/esm/conformance/index.js",
  "package/dist/esm/device-shared.d.ts", "package/dist/esm/device-shared.d.ts.map",
  "package/dist/esm/device-shared.js", "package/dist/esm/host-fs.d.ts", "package/dist/esm/host-fs.d.ts.map",
  "package/dist/esm/host-fs.js", "package/dist/esm/index.d.ts", "package/dist/esm/index.d.ts.map",
  "package/dist/esm/index.js", "package/dist/esm/internal-schemas.d.ts",
  "package/dist/esm/internal-schemas.d.ts.map", "package/dist/esm/internal-schemas.js", "package/package.json",
].sort();
const listing = command("tar", ["-tzf", artifactPath]).toString("utf8").split("\n").filter(Boolean).sort();
if (JSON.stringify(listing) !== JSON.stringify(expectedMembers)) fail("artifact member-set drift");

const packedManifest = JSON.parse(command("tar", ["-xOzf", artifactPath, "package/package.json"]).toString("utf8"));
if (packedManifest.name !== lock.package.name || packedManifest.version !== lock.package.version) fail("packaged identity mismatch");
for (const member of expectedMembers.filter((value) => value !== "package/package.json")) {
  const relative = member.slice("package/".length);
  const packed = command("tar", ["-xOzf", artifactPath, member]);
  const source = command("git", ["show", `${lock.source_commit}:packages/protocol/${relative}`]);
  if (!packed.equals(source)) fail(`artifact/source mismatch ${relative}`);
}

console.log(`S1F_RELEASE_OK version=${lock.package.version} source=${lock.source_commit} artifact_sha256=${artifactDigest} fixture_sha256=${fixtureDigest}`);
