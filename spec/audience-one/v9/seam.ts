import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSeamSync } from "../seam-process.mjs";
import { runValidatorCommand as runV5ValidatorCommand } from "../v5/validate.ts";
import { runValidatorCommand } from "./validate.ts";

const root = dirname(fileURLToPath(import.meta.url));
const contract = JSON.parse(readFileSync(join(root, "memory-origin-contract.json"), "utf8"));
const ts = [process.execPath, "--experimental-strip-types", join(root, "validate.ts")];
const python = ["python3", join(root, "validate.py")];
const swift = ["swift", "-module-cache-path", join(root, "../../../.cache/swift-modules"), join(root, "validate.swift")];
const v5ts = [process.execPath, "--experimental-strip-types", join(root, "../v5/validate.ts")];
const v5python = ["python3", join(root, "../v5/validate.py")];
const v5swift = ["swift", "-module-cache-path", join(root, "../../../.cache/swift-modules"), join(root, "../v5/validate.swift")];
const fail = (message: string): never => { throw new Error(message); };
function run(command: string[], args: string[], input?: Buffer): Buffer {
  // Load the TypeScript schema graphs once; the far-side bytes still cross a process boundary.
  if (command === ts) return runValidatorCommand(args, input);
  if (command === v5ts) return runV5ValidatorCommand(args, input);
  const result = spawnSeamSync(command[0]!, [...command.slice(1), ...args], { input });
  if (result.status !== 0) fail(`${command[0]} ${args.join(" ")} failed\n${result.stderr?.toString()}`);
  return result.stdout;
}
function rejected(command: string[], input: Buffer): boolean {
  if (command === ts || command === v5ts) {
    try {
      (command === ts ? runValidatorCommand : runV5ValidatorCommand)(["--message-stdin"], input);
      return false;
    } catch { return true; }
  }
  return spawnSeamSync(command[0]!, [...command.slice(1), "--message-stdin"], { input }).status !== 0;
}
const farSides: Array<[string, string[], string[]]> = [];
if (!process.argv.includes("--swift-only")) farSides.push(["Python", python, v5python]);
if (!process.argv.includes("--python-only")) farSides.push(["Swift", swift, v5swift]);
for (const [label, far, v5far] of farSides) {
  let nonAscii = 0;
  for (const vector of contract.positive_vectors) {
    const left = run(ts, ["--emit-vector", vector.name]);
    const right = run(far, ["--emit-vector", vector.name]);
    if (!left.equals(right)) fail(`${label} canonical byte drift for ${vector.name}`);
    if ([...left].some((byte) => byte >= 0x80)) nonAscii += 1;
    run(far, ["--message-stdin"], left);
    run(ts, ["--message-stdin"], right);
  }
  const named = run(ts, ["--emit-vector", "approval_named_origin"]);
  const unknown = run(ts, ["--emit-vector", "approval_unknown_origin"]);
  for (const frame of [named, unknown]) {
    if (!rejected(v5ts, frame) || !rejected(v5far, frame)) fail(`${label} v5 accepted v2 approval frame`);
  }
  const duplicate = Buffer.from(named.toString().replace("{", '{"profile":"atum.approval-surface/1",'), "utf8");
  const bom = Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), named]);
  const fractional = Buffer.from(named.toString().replace('"version":1', '"version":1.0'), "utf8");
  for (const [name, frame] of [["duplicate key", duplicate], ["BOM", bom], ["fractional", fractional]] as const) {
    if (!rejected(ts, frame) || !rejected(far, frame)) fail(`${label} accepted ${name}`);
  }
  console.log(`PASS real-byte seam TypeScript<->${label} vectors=4 adversarial=3 non_ascii=${nonAscii} legacy_profile_rejections=2`);
}
