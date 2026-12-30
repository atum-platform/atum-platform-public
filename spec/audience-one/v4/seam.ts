import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { canonicalJson } from "@atum/protocol";
import { spawnSeamSync } from "../seam-process.mjs";
import { runValidatorCommand } from "./validate.ts";

const root = dirname(fileURLToPath(import.meta.url));
const contract = JSON.parse(readFileSync(join(root, "agent-session-contract.json"), "utf8"));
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
  for (const vector of contract.signing_vectors) {
    const left = run(ts, ["--emit-signing-input", vector.name]).toString().trim();
    const right = run(far, ["--emit-signing-input", vector.name]).toString().trim();
    if (left !== right) fail(`${label} signing digest drift for ${vector.name}`);
  }
  const grant = run(ts, ["--verify-grant", "known_good_unicode"]).toString();
  const swapped = run(ts, ["--verify-grant", "domain_swapped"]).toString();
  if (!grant.endsWith("true\n") || !swapped.endsWith("false\n")) fail("TypeScript signature verification drift");
  if (label === "Swift") {
    if (!run(far, ["--verify-grant", "known_good_unicode"]).toString().endsWith("true\n")) fail("Swift known signature failed");
    if (!run(far, ["--verify-grant", "domain_swapped"]).toString().endsWith("false\n")) fail("Swift accepted swapped domain");
  }
  const canonical = run(ts, ["--emit-vector", "propose_shell_web_to_server"]);
  const duplicate = Buffer.from(canonical.toString().replace("{", '{"profile":"atum.agent-session/1",'), "utf8");
  const bom = Buffer.concat([Buffer.from([0xef, 0xbb, 0xbf]), canonical]);
  if (!rejected(ts, duplicate) || !rejected(far, duplicate) || !rejected(ts, bom) || !rejected(far, bom)) fail(`${label} accepted adversarial frame`);
  const adversarial = [
    ["invalid UUID", "grant_request_signed_payload", (value: any) => { value.grant_id = "not-a-uuid"; }],
    ["invalid timestamp", "report_batch_device_to_server", (value: any) => { value.sent_at = "2026-08-09TNOPE"; }],
    ["wrong boolean", "propose_shell_web_to_server", (value: any) => { value.reversible = "false"; }],
    ["signed canonical disagreement", "ack_ok_with_signed_grant", (value: any) => { value.grants[0].grant_request.command = "printf 'tampered'"; }],
  ] as const;
  for (const [name, vectorName, mutate] of adversarial) {
    const value = JSON.parse(run(ts, ["--emit-vector", vectorName]).toString());
    mutate(value);
    const frame = Buffer.from(canonicalJson(value), "utf8");
    if (!rejected(ts, frame) || !rejected(far, frame)) fail(`${label} accepted ${name}`);
  }
  console.log(`PASS real-byte seam TypeScript<->${label} vectors=${contract.positive_vectors.length} signing=${contract.signing_vectors.length} adversarial=${adversarial.length + 2} non_ascii=${nonAscii}`);
}
