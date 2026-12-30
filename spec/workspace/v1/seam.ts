import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const contract = JSON.parse(readFileSync(join(root, "workspace-contract.json"), "utf8")) as Obj;
const ts = [process.execPath, "--experimental-strip-types", join(root, "validate.ts")];
const python = ["python3", join(root, "validate.py")];
const fail = (message: string): never => { throw new Error(message); };

function run(command: string[], args: string[], input?: Buffer, expectSuccess = true): Buffer {
  const result = spawnSync(command[0]!, [...command.slice(1), ...args], { input, encoding: null, maxBuffer: 8 * 1024 * 1024 });
  const succeeded = result.status === 0;
  if (succeeded !== expectSuccess) {
    fail(`${command[0]} ${args.join(" ")} unexpectedly ${succeeded ? "succeeded" : "failed"}\nstdout:\n${result.stdout?.toString()}\nstderr:\n${result.stderr?.toString()}`);
  }
  return result.stdout;
}

function canonical(value: any): Buffer {
  const sort = (child: any): any => Array.isArray(child)
    ? child.map(sort)
    : child !== null && typeof child === "object"
      ? Object.fromEntries(Object.keys(child).sort().map((key) => [key.normalize("NFC"), sort(child[key])]))
      : typeof child === "string" ? child.normalize("NFC") : child;
  return Buffer.from(JSON.stringify(sort(value)), "utf8");
}

for (const item of contract.positive_vectors as Obj[]) {
  const tsBytes = run(ts, ["--emit-vector", item.name]);
  const pythonBytes = run(python, ["--emit-vector", item.name]);
  if (!tsBytes.equals(pythonBytes)) fail(`canonical byte drift for ${item.name}`);
  run(python, ["--message-stdin"], tsBytes);
  run(ts, ["--message-stdin"], pythonBytes);
}

const vector = (name: string): Obj => structuredClone((contract.positive_vectors as Obj[]).find((item) => item.name === name)!.value);
const hostile: Array<[string, Buffer]> = [];

const forgedConversation = vector("app_present_resource");
forgedConversation.payload.conversation_id = "23232323-2323-4323-8323-232323232323";
hostile.push(["forged conversation authority", canonical(forgedConversation)]);

const nestedGrant = vector("app_present_resource");
nestedGrant.payload.parameters.grant_id = "grant_foreign";
hostile.push(["nested grant authority", canonical(nestedGrant)]);

const browserTarget = vector("browser_tab_snapshot");
browserTarget.payload.tab.browser_target_id = "target_private";
hostile.push(["browser target disclosure", canonical(browserTarget)]);

const unsafeUrl = vector("app_open_browser");
unsafeUrl.payload.parameters.url = "https://127.0.0.1/admin";
hostile.push(["loopback app URL", canonical(unsafeUrl)]);

for (const [name, url] of [
  ["hexadecimal app URL", "https://0x7f.0.0.1/admin"],
  ["mixed-radix app URL", "https://0x7f.1/admin"],
  ["hex-final-octet app URL", "https://0x7f.0.0.0x1/admin"],
  ["decimal-prefix hex-final app URL", "https://127.0.0.0xff/admin"],
  ["percent-encoded app URL", "https://%31%32%37.0.0.1/admin"],
  ["percent-encoded DNS app URL", "https://%65xample.com/research"],
  ["empty-userinfo app URL", "https://@example.com/"],
  ["missing-authority-slashes app URL", "https:example.com/research"],
  ["out-of-range-port app URL", "https://example.com:99999/research"],
]) {
  const candidate = vector("app_open_browser");
  candidate.payload.parameters.url = url;
  hostile.push([name!, canonical(candidate)]);
}

const malformedRendererPort = vector("renderer_open_browser");
malformedRendererPort.payload.arguments.url = "https://example.com:80a/research";
hostile.push(["malformed-port renderer URL", canonical(malformedRendererPort)]);

const barePath = vector("app_present_resource");
barePath.payload.parameters.path = "/Users/person/secret.docx";
hostile.push(["bare path authority", canonical(barePath)]);

const executableAdapter = vector("tool_adapter_manifest");
executableAdapter.payload.command = "/bin/sh";
hostile.push(["adapter executable field", canonical(executableAdapter)]);

for (const name of ["duplicate_key", "bom", "fractional_integer", "unsafe_integer", "escaped_surrogate", "oversized_frame", "invalid_utf8"]) {
  const item = (contract.negative_vectors as Obj[]).find((candidate) => candidate.name === name)!;
  const bytes = typeof item.raw_utf8 === "string"
    ? Buffer.from(item.raw_utf8, "utf8")
    : typeof item.raw_base64 === "string"
      ? Buffer.from(item.raw_base64, "base64")
      : Buffer.from(item.raw_repeat.ascii.repeat(item.raw_repeat.count), "ascii");
  hostile.push([name, bytes]);
}

for (const [name, bytes] of hostile) {
  run(ts, ["--message-stdin"], bytes, false);
  run(python, ["--message-stdin"], bytes, false);
  console.log(`PASS both reject ${name}`);
}

console.log(`WORKSPACE_V1_SEAM_OK TypeScript<->Python vectors=${contract.positive_vectors.length} adversarial=${hostile.length}`);
