import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

import { canonicalJson } from "@atum/protocol";
import { spawnSeamSync } from "../seam-process.mjs";
import { runValidatorCommand } from "./validate.ts";

const root = dirname(fileURLToPath(import.meta.url));
const contract = JSON.parse(readFileSync(join(root, "agent-session-attach-contract.json"), "utf8"));
const ts = [process.execPath, "--experimental-strip-types", join(root, "validate.ts")];
const python = ["python3", join(root, "validate.py")];
const swift = ["swift", "-module-cache-path", join(root, "../../../.cache/swift-modules"), join(root, "validate.swift")];
const fail = (message: string): never => { throw new Error(message); };

function run(command: string[], args: string[], input?: Buffer): Buffer {
  // Load the TypeScript schema graph once; the far-side bytes still cross a process boundary.
  if (command === ts) return runValidatorCommand(args, input);
  const result = spawnSeamSync(command[0]!, [...command.slice(1), ...args], { input });
  if (result.status !== 0) fail(`${command[0]} ${args.join(" ")} failed\n${result.stderr?.toString()}`);
  return result.stdout;
}
function rejected(command: string[], input: Buffer): boolean {
  if (command === ts) {
    try { runValidatorCommand(["--message-stdin"], input); return false; } catch { return true; }
  }
  return spawnSeamSync(command[0]!, [...command.slice(1), "--message-stdin"], { input }).status !== 0;
}

const farSides: Array<[string, string[]]> = [];
if (!process.argv.includes("--swift-only")) farSides.push(["Python", python]);
if (!process.argv.includes("--python-only")) farSides.push(["Swift", swift]);

for (const [label, far] of farSides) {
  let nonAscii = 0;
  for (const vector of contract.positive_vectors) {
    const left = run(ts, ["--emit-vector", vector.name]);
    const right = run(far, ["--emit-vector", vector.name]);
    if (!left.equals(right)) fail(`${label} byte drift for ${vector.name}`);
    if ([...left].some((byte) => byte >= 0x80)) nonAscii += 1;
    run(far, ["--message-stdin"], left);
    run(ts, ["--message-stdin"], right);
  }

  const claim = run(ts, ["--emit-vector", "claim_process_start"]);
  const heartbeat = run(ts, ["--emit-vector", "heartbeat_acknowledge_and_complete"]);
  const duplicate = Buffer.from(claim.toString().replace(
    '"profile":"atum.agent-session-attach/1"}',
    '"profile":"atum.agent-session-attach/1","profile":"atum.agent-session-attach/1"}',
  ), "utf8");
  const bom = Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), claim]);
  const fractional = Buffer.from(heartbeat.toString().replace('"session_lease_fence":1', '"session_lease_fence":1.0'), "utf8");
  const wrongProfileValue = JSON.parse(claim.toString());
  wrongProfileValue.profile = "atum.agent-session/1";
  const wrongProfile = Buffer.from(canonicalJson(wrongProfileValue), "utf8");
  for (const [name, frame] of [["duplicate key", duplicate], ["BOM", bom], ["fractional integer", fractional], ["wrong profile", wrongProfile]] as const) {
    if (!rejected(ts, frame) || !rejected(far, frame)) fail(`${label} accepted ${name}`);
  }

  console.log(`PASS real-byte seam TypeScript<->${label} vectors=${contract.positive_vectors.length} adversarial=4 non_ascii=${nonAscii}`);
}
