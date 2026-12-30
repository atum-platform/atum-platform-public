import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const contract = JSON.parse(readFileSync(join(root, "tool-adapter-contract.json"), "utf8")) as Obj;
const ts = [process.execPath, "--experimental-strip-types", join(root, "validate.ts")];
const py = ["python3", join(root, "validate.py")];

function run(command: string[], args: string[], input?: Buffer): Buffer {
  const result = spawnSync(command[0]!, [...command.slice(1), ...args], { input, encoding: null });
  if (result.status !== 0) throw new Error(`${command[0]} ${args.join(" ")} failed\n${result.stderr?.toString()}`);
  return result.stdout;
}

for (const item of contract.positive_vectors as Obj[]) {
  const tsBytes = run(ts, ["--emit-vector", item.name]);
  const pyBytes = run(py, ["--emit-vector", item.name]);
  if (!tsBytes.equals(pyBytes)) throw new Error(`canonical byte drift: ${item.name}`);
  run(ts, ["--message-stdin"], pyBytes);
  run(py, ["--message-stdin"], tsBytes);
}

for (const item of contract.negative_vectors as Obj[]) {
  const tsBytes = run(ts, ["--emit-negative", item.name]);
  const pyBytes = run(py, ["--emit-negative", item.name]);
  if (!tsBytes.equals(pyBytes)) throw new Error(`negative byte drift: ${item.name}`);
  for (const validator of [ts, py]) {
    const result = spawnSync(validator[0]!, [...validator.slice(1), "--message-stdin"], { input: tsBytes, encoding: null });
    if (result.status === 0) throw new Error(`${validator[0]} accepted negative vector: ${item.name}`);
  }
}

console.log(`TOOL_ADAPTER_V1_SEAM_OK TypeScript<->Python positive=${contract.positive_vectors.length} negative=${contract.negative_vectors.length}`);
