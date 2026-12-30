import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import {
  canonicalJson,
  parseAppIframeBridgeMessage,
  parseHostStatusMessage,
  serializeHostStatusMessage,
} from "@atum/protocol";
import { spawnSeamSync } from "../seam-process.mjs";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const repositoryRoot = resolve(root, "../../..");
const contract = JSON.parse(readFileSync(join(root, "host-status-contract.json"), "utf8")) as Obj;
const positives = contract.positive_vectors as Obj[];
assert.equal(positives.length, 4);
const sha = (bytes: Buffer): string => createHash("sha256").update(bytes).digest("hex");

function run(command: string, args: string[], input: Buffer, expected: "success" | "failure" = "success"): Buffer {
  const result = spawnSeamSync(command, args, { cwd: repositoryRoot, input, maxBuffer: 8 * 1024 * 1024 });
  const succeeded = result.status === 0;
  if ((expected === "success") !== succeeded) {
    throw new Error(`${command} ${args.join(" ")} unexpectedly ${succeeded ? "succeeded" : "failed"}\nstdout:\n${result.stdout}\nstderr:\n${result.stderr}`);
  }
  return result.stdout;
}
function args(label: string, ...rest: string[]): string[] {
  return label === "Swift"
    ? ["-module-cache-path", join(repositoryRoot, ".cache/swift-modules"), join(root, "validate.swift"), ...rest]
    : [join(root, "validate.py"), ...rest];
}

function verify(label: "Python" | "Swift", command: string): void {
  if (label === "Swift") mkdirSync(join(repositoryRoot, ".cache/swift-modules"), { recursive: true });
  for (const item of positives) {
    const expected = Buffer.from(serializeHostStatusMessage(item.value), "utf8");
    assert.deepEqual(parseHostStatusMessage(expected), item.value);
    const accepted = run(command, args(label, "--message-stdin"), expected).toString("utf8").trim();
    assert.equal(accepted, `PASS message ${sha(expected)}`);
    const emitted = run(command, args(label, "--emit-vector", item.name), Buffer.alloc(0));
    assert.equal(emitted.toString("utf8"), expected.toString("utf8"), `${label} byte drift for ${item.name}`);
    assert.deepEqual(parseHostStatusMessage(emitted), item.value);
  }

  const query = Buffer.from(serializeHostStatusMessage(positives[0]!.value), "utf8");
  const duplicate = Buffer.from(query.toString("utf8").replace('"payload":{}', '"payload":{},"payload":{}'), "utf8");
  const bom = Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), query]);
  const invalidStateValue = structuredClone(positives[1]!.value);
  invalidStateValue.payload.pairing = "unpaired";
  invalidStateValue.payload.availability = "online";
  const invalidState = Buffer.from(canonicalJson(invalidStateValue), "utf8");
  const status = Buffer.from(serializeHostStatusMessage(positives[1]!.value), "utf8");
  assert.throws(() => parseHostStatusMessage(duplicate));
  assert.throws(() => parseHostStatusMessage(bom));
  run(command, args(label, "--message-stdin"), duplicate, "failure");
  run(command, args(label, "--message-stdin"), bom, "failure");
  run(command, args(label, "--message-stdin"), invalidState, "failure");
  assert.throws(() => parseAppIframeBridgeMessage(status));
  run(command, args(label, "--app-iframe-stdin"), status, "failure");
  console.log(`PASS real-byte seam TypeScript<->${label} vectors=4 adversarial=4`);
}

if (!process.argv.includes("--swift-only")) verify("Python", "python3");
if (!process.argv.includes("--python-only")) verify("Swift", "swift");
