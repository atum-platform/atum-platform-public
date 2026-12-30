import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import {
  parseAppIframeBridgeMessage,
  parseHostFsMessage,
  serializeAppIframeBridgeMessage,
  serializeHostFsMessage,
} from "../../../packages/protocol/src/host-fs.ts";
import { spawnSeamSync } from "../seam-process.mjs";

type JsonObject = Record<string, unknown>;
type PositiveVector = {
  name: string;
  channel: "host_fs" | "app_iframe";
  value: JsonObject;
};

const root = dirname(fileURLToPath(import.meta.url));
const repositoryRoot = resolve(root, "../../..");
const contract = JSON.parse(readFileSync(join(root, "host-fs-contract.json"), "utf8")) as JsonObject;
const positives = contract.positive_vectors as PositiveVector[];
assert(positives.length > 0, "positive seam vectors must exist");

function sha256(bytes: Buffer): string {
  return createHash("sha256").update(bytes).digest("hex");
}

function typescriptBytes(vector: PositiveVector): Buffer {
  const serialized = vector.channel === "host_fs"
    ? serializeHostFsMessage(vector.value as never)
    : serializeAppIframeBridgeMessage(vector.value as never);
  return Buffer.from(serialized, "utf8");
}

function parseOnTypescriptSide(vector: PositiveVector, bytes: Buffer): unknown {
  if (vector.channel === "host_fs") return parseHostFsMessage(bytes);
  return parseAppIframeBridgeMessage(bytes);
}

function run(
  command: string,
  args: string[],
  input: Buffer,
  expectedStatus: "success" | "failure" = "success",
): Buffer {
  const result = spawnSeamSync(command, args, {
    cwd: repositoryRoot,
    input,
    maxBuffer: 8 * 1024 * 1024,
  });
  const succeeded = result.status === 0;
  if ((expectedStatus === "success") !== succeeded) {
    throw new Error(
      `${command} ${args.join(" ")} unexpectedly ${succeeded ? "succeeded" : "failed"}`
      + `\nstdout:\n${result.stdout.toString("utf8")}\nstderr:\n${result.stderr.toString("utf8")}`,
    );
  }
  return result.stdout;
}

function validatorArgs(label: string, script: string, ...args: string[]): string[] {
  return label === "Swift"
    ? ["-module-cache-path", join(repositoryRoot, ".cache/swift-modules"), script, ...args]
    : [script, ...args];
}

function verifyOtherSide(label: string, command: string, script: string): void {
  if (label === "Swift") mkdirSync(join(repositoryRoot, ".cache/swift-modules"), { recursive: true });
  for (const vector of positives) {
    const expectedBytes = typescriptBytes(vector);
    const expectedParsed = parseOnTypescriptSide(vector, expectedBytes);
    assert.equal(
      expectedBytes.toString("utf8").normalize("NFC"),
      expectedBytes.toString("utf8"),
      `${vector.name} TypeScript bytes must be NFC`,
    );

    const accepted = run(
      command,
      validatorArgs(label, script, "--message-stdin"),
      expectedBytes,
    ).toString("utf8");
    assert.equal(
      accepted.trim(),
      `PASS message ${sha256(expectedBytes)}`,
      `${label} must report the digest of the exact TypeScript bytes for ${vector.name}`,
    );

    const nativeBytes = run(
      command,
      validatorArgs(label, script, "--emit-vector", vector.name),
      Buffer.alloc(0),
    );
    const parsed = parseOnTypescriptSide(vector, nativeBytes);
    assert.deepEqual(parsed, expectedParsed, `${label} emitted the wrong value for ${vector.name}`);
    assert.equal(
      nativeBytes.toString("utf8"),
      expectedBytes.toString("utf8"),
      `${label} canonical bytes differ from TypeScript for ${vector.name}`,
    );
  }

  const canonical = typescriptBytes(positives.find((vector) => vector.channel === "host_fs")!);
  const duplicate = Buffer.from(
    canonical.toString("utf8").replace('"profile":"atum.host-fs/1"', '"profile":"atum.host-fs/1","profile":"atum.host-fs/1"'),
    "utf8",
  );
  assert.notDeepEqual(duplicate, canonical, "duplicate-key test must mutate the frame");
  assert.throws(() => parseHostFsMessage(duplicate), undefined, "TypeScript must reject duplicate JSON keys");
  run(command, validatorArgs(label, script, "--message-stdin"), duplicate, "failure");

  const bom = Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), canonical]);
  assert.throws(() => parseHostFsMessage(bom), undefined, "TypeScript must reject a UTF-8 BOM");
  run(command, validatorArgs(label, script, "--message-stdin"), bom, "failure");

  const nonAsciiCount = positives.filter((vector) => /[^\x00-\x7f]/u.test(typescriptBytes(vector).toString("utf8"))).length;
  assert(nonAsciiCount > 0, "the real-byte seam must exercise non-ASCII UTF-8");
  console.log(`PASS real-byte seam TypeScript<->${label} vectors=${positives.length} non_ascii=${nonAsciiCount}`);
}

const pythonOnly = process.argv.includes("--python-only");
const swiftOnly = process.argv.includes("--swift-only");
if (!swiftOnly) verifyOtherSide("Python", "python3", join(root, "validate.py"));
if (!pythonOnly) verifyOtherSide("Swift", "swift", join(root, "validate.swift"));
