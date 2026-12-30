import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import {
  LocalApprovalRequestV2Schema,
  OwnerMemorySelectionSchema,
  canonicalJson,
  parseCanonicalFrame,
} from "@atum/protocol";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const bytes = readFileSync(join(root, "memory-origin-contract.json"));
const contract = JSON.parse(bytes.toString("utf8")) as Obj;
const sha = (value: Uint8Array | string) => createHash("sha256").update(value).digest("hex");
const fail = (message: string): never => { throw new Error(message); };
const vector = (name: string): Obj => contract.positive_vectors.find((item: Obj) => item.name === name)
  ?? fail(`missing ${name}`);
const releaseAtLeast = (current: string, frozen: string): boolean => {
  const left = current.split(".").map(Number), right = frozen.split(".").map(Number);
  if (left.length !== 3 || right.length !== 3 || [...left, ...right].some((value) => !Number.isInteger(value) || value < 0)) return false;
  return left[0]! > right[0]! || (left[0] === right[0] && (left[1]! > right[1]! || (left[1] === right[1] && left[2]! >= right[2]!)));
};

function valid(schema: string, value: unknown): boolean {
  if (schema === "owner_memory_selection") return OwnerMemorySelectionSchema.safeParse(value).success;
  if (schema === "local_approval_request") return LocalApprovalRequestV2Schema.safeParse(value).success;
  return false;
}

function validateCopy(copy: unknown): boolean {
  if (!Array.isArray(copy) || copy.length !== 4) return false;
  const expected = new Map<string, string[]>([
    ["approval.origin_owner", []],
    ["approval.origin_named", ["app", "recorded_at"]],
    ["approval.origin_unknown", ["recorded_at"]],
    ["approval.origin_scope_note", []],
  ]);
  return copy.every((raw) => {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) return false;
    const item = raw as Obj;
    if (Object.keys(item).sort().join(",") !== "en,key,parameters,vi") return false;
    const parameters = expected.get(item.key);
    if (!parameters || !expected.delete(item.key) || typeof item.vi !== "string" || item.vi.length === 0
      || typeof item.en !== "string" || item.en.length === 0 || !Array.isArray(item.parameters)) return false;
    if (item.parameters.length !== parameters.length || item.parameters.some((parameter: unknown, index: number) => parameter !== parameters[index])) return false;
    const placeholders = (text: string) => [...text.matchAll(/{([^{}]+)}/g)].map((match) => match[1]).sort().join(",");
    return placeholders(item.vi) === [...parameters].sort().join(",") && placeholders(item.en) === [...parameters].sort().join(",");
  }) && expected.size === 0;
}

function mutate(fixture: Obj): { kind: string; value: unknown } {
  const name = fixture.schema === "owner_memory_selection" ? "owner_memory_named_origin" : "approval_named_origin";
  const value = structuredClone(vector(name).value) as Obj;
  if (fixture.mutation === "fractional_version") {
    return { kind: "raw", value: Buffer.from(canonicalJson(value).replace('"version":1', '"version":1.0'), "utf8") };
  }
  if (fixture.schema === "owner_memory_selection") {
    const provenance = value.provenance as Obj;
    if (fixture.mutation === "delete_origin") delete provenance[fixture.field];
    else if (fixture.mutation === "add_source_date") provenance.source_date = "2026-08-09";
    else if (fixture.mutation === "set_origin") provenance[fixture.field] = fixture.value;
    else if (fixture.mutation === "name_scalars") provenance.source_app_name = "🌙".repeat(fixture.count);
  } else {
    const source = value.context_sources[0] as Obj;
    if (fixture.mutation === "set_approval_name") source.source_app_name = fixture.value;
    else if (fixture.mutation === "approval_name_scalars") source.source_app_name = "🌙".repeat(fixture.count);
    else if (fixture.mutation === "set_approval_id") source.source_app_id = fixture.value;
    else if (fixture.mutation === "add_approval_source_date") source.source_date = "2026-08-09";
    else if (fixture.mutation === "set_profile") value.profile = fixture.value;
  }
  return { kind: fixture.schema, value };
}

function validate(): void {
  const actual = sha(bytes);
  const pin = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  const predecessor = readFileSync(join(root, "../v8/PINNED-SHA256"), "utf8").trim();
  const device = readFileSync(join(root, "../v2/PINNED-SHA256"), "utf8").trim();
  const approval = readFileSync(join(root, "../v5/PINNED-SHA256"), "utf8").trim();
  const packageVersion = JSON.parse(readFileSync(join(root, "../../../packages/protocol/package.json"), "utf8")).version;
  if (actual !== pin) fail("hash mismatch");
  if (contract.predecessor.sha256 !== predecessor
    || contract.reuses.device_claim.sha256 !== device
    || contract.reuses.approval_surface.sha256 !== approval) fail("cross-pin drift");
  if (contract.profile !== "atum.audience-one.memory-origin/1" || contract.stage !== "S1f"
    || contract.protocol_release !== "0.7.9" || !releaseAtLeast(packageVersion, contract.protocol_release)
    || JSON.stringify(contract.wire.profiles) !== JSON.stringify(["atum.audience-one/1", "atum.approval-surface/2"])
    || contract.supersedes.approval_surface.profile !== "atum.approval-surface/1") fail("metadata drift");
  if (contract.positive_vectors.length !== 4 || contract.negative_vectors.length !== 18) fail("count drift");
  if (!validateCopy(contract.copy)) fail("copy drift");
  for (const item of contract.positive_vectors) {
    if (!valid(item.schema, item.value)) fail(item.name);
    console.log(`PASS ${item.name}`);
  }
  for (const item of contract.negative_vectors) {
    const mutation = mutate(item);
    let rejected: boolean;
    if (mutation.kind === "raw") {
      try { parseCanonicalFrame(mutation.value as Buffer); rejected = false; } catch { rejected = true; }
    } else rejected = !valid(mutation.kind, mutation.value);
    if (!rejected) fail(`${item.name} accepted`);
    console.log(`PASS rejects ${item.name}`);
  }
  console.log(`PASS copy vi=4 en=4 shared=4`);
  console.log(`MEMORY_ORIGIN_CONTRACT_TS_OK positive=4 negative=18 sha256=${actual}`);
}

export function runValidatorCommand(args: readonly string[], input?: Buffer): Buffer {
  if (args.includes("--message-stdin")) {
    const message = input ?? readFileSync(0);
    const value = parseCanonicalFrame(message) as Obj;
    const schema = "content" in value ? "owner_memory_selection" : "local_approval_request";
    if (!valid(schema, value)) fail("message schema");
    return Buffer.from(`PASS message ${sha(message)}\n`, "utf8");
  }
  if (args.includes("--emit-vector")) {
    const index = args.indexOf("--emit-vector");
    return Buffer.from(canonicalJson(vector(args[index + 1]!).value), "utf8");
  }
  return fail(`unsupported validator command: ${args.join(" ")}`);
}

if (resolve(process.argv[1] ?? "") === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  if (args.length === 0) validate();
  else process.stdout.write(runValidatorCommand(args));
}
