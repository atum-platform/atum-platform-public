import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSeamSync } from "../seam-process.mjs";
import { runValidatorCommand } from "./validate.ts";

const root = dirname(fileURLToPath(import.meta.url));
const contract = JSON.parse(readFileSync(join(root, "turn-memory-contract.json"), "utf8"));
const ts = [process.execPath, "--experimental-strip-types", join(root, "validate.ts")];
const py = ["python3", join(root, "validate.py")];
const swift = ["swift", "-module-cache-path", join(root, "../../../.cache/swift-modules"), join(root, "validate.swift")];
const fail = (message: string): never => { throw new Error(message); };
function run(command: string[], args: string[], input?: Buffer): Buffer {
  // Load the TypeScript schema graph once; the far-side bytes still cross a process boundary.
  if (command === ts) return runValidatorCommand(args, input);
  const result = spawnSeamSync(command[0]!, [...command.slice(1), ...args], { input });
  if (result.status !== 0) fail(`${command[0]} failed ${result.stderr}`);
  return result.stdout;
}
function rejected(command: string[], input: Buffer): boolean {
  if (command === ts) {
    try { runValidatorCommand(["--message-stdin"], input); return false; } catch { return true; }
  }
  return spawnSeamSync(command[0]!, [...command.slice(1), "--message-stdin"], { input }).status !== 0;
}
const sides: Array<[string, string[]]> = [];
if (!process.argv.includes("--swift-only")) sides.push(["Python", py]);
if (!process.argv.includes("--python-only")) sides.push(["Swift", swift]);
const names = [...contract.seam.provider_vectors, ...contract.seam.host_vectors];
for (const [label, far] of sides) {
  let nonAscii = 0;
  for (const name of names) {
    const nearBytes = run(ts, ["--emit-vector", name]);
    const farBytes = run(far, ["--emit-vector", name]);
    if (!nearBytes.equals(farBytes)) fail(`${label} byte drift ${name}`);
    if ([...nearBytes].some((byte) => byte >= 128)) nonAscii += 1;
    run(far, ["--message-stdin"], nearBytes);
    run(ts, ["--message-stdin"], farBytes);
  }
  const validRequest = run(ts, ["--emit-vector", "turn_supplied_health"]);
  const rawUuid = Buffer.from(validRequest.toString("utf8").replace("ps_andy_01J4M2X7Q9", "34125847-7f5e-4052-a848-ce40cc43abdd"), "utf8");
  const oracle = Buffer.from(validRequest.toString("utf8").replace('"state":"supplied"', '"reason":"revoked","state":"supplied"'), "utf8");
  if (!rejected(ts, rawUuid) || !rejected(far, rawUuid) || !rejected(ts, oracle) || !rejected(far, oracle)) {
    fail(`${label} accepted adversarial Turn frame`);
  }
  console.log(`PASS turn-memory real-byte seam TypeScript<->${label} vectors=${names.length} adversarial=2 non_ascii=${nonAscii}`);
}
