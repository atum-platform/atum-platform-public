import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import {
  HostMemoryDecisionSchema,
  ProviderMemoryEnvelopeSchema,
  TurnMemoryRequestSchema,
  canonicalJson,
  parseCanonicalFrame,
} from "@atum/protocol";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const bytes = readFileSync(join(root, "turn-memory-contract.json"));
const contract = JSON.parse(bytes.toString("utf8")) as Obj;
const sha = (value: Uint8Array | string) => createHash("sha256").update(value).digest("hex");
const fail = (message: string): never => { throw new Error(message); };
const releaseAtLeast = (current: string, frozen: string): boolean => {
  const parse = (value: string) => value.split(".").map((part) => Number(part));
  const [currentMajor, currentMinor, currentPatch] = parse(current);
  const [frozenMajor, frozenMinor, frozenPatch] = parse(frozen);
  if ([currentMajor, currentMinor, currentPatch, frozenMajor, frozenMinor, frozenPatch]
    .some((part) => !Number.isSafeInteger(part) || part! < 0)) return false;
  return currentMajor! > frozenMajor!
    || (currentMajor === frozenMajor && (currentMinor! > frozenMinor!
      || (currentMinor === frozenMinor && currentPatch! >= frozenPatch!)));
};
const vector = (name: string): Obj => contract.positive_vectors.find((item: Obj) => item.name === name)
  ?? fail(`missing ${name}`);
const valid = (channel: string, value: unknown): boolean => channel === "turn_request"
  ? TurnMemoryRequestSchema.safeParse(value).success
  : channel === "host_decision" && HostMemoryDecisionSchema.safeParse(value).success;

function mutated(fixture: Obj): { channel: string; value: unknown; raw?: Buffer } {
  const original = vector(fixture.base);
  const value = structuredClone(original.value) as Obj;
  const memory = value.context?.memory as Obj | undefined;
  const entries = memory?.entries as Obj[] | undefined;
  switch (fixture.mutation) {
    case "subject_id": value.subject.subject_id = fixture.value; break;
    case "category": entries![0]!.category = fixture.value; break;
    case "sensitivity": entries![0]!.sensitivity = fixture.value; break;
    case "memory_add": memory![fixture.field] = fixture.value; break;
    case "copy_entry": memory!.entries = [structuredClone(vector("turn_supplied_health").value.context.memory.entries[0])]; break;
    case "entries_empty": memory!.entries = []; break;
    case "entries_repeat": memory!.entries = Array(fixture.count).fill(entries![0]); break;
    case "entries_distinct": memory!.entries = Array.from({ length: fixture.count }, (_, index) => ({
      ...entries![0], entry_id: `00000000-0000-4000-8000-${String(index).padStart(12, "0")}`,
    })); break;
    case "large_entries": memory!.entries = Array.from({ length: 8 }, (_, index) => ({
      ...entries![0], entry_id: `00000000-0000-4000-8000-${String(index).padStart(12, "0")}`, content: "x".repeat(2_000),
    })); break;
    case "profile": value.profile = fixture.value; break;
    case "grant_versions_empty": value.grant_versions = []; break;
    case "recorded_at": value.recorded_at = fixture.value; break;
    case "context_add": value.context[fixture.field] = { outcome: "revoked" }; break;
    case "raw_fractional": return {
      channel: original.channel,
      value,
      raw: Buffer.from(canonicalJson(value).replace('"grant_version":3', '"grant_version":3.0'), "utf8"),
    };
    default: fail(`unknown mutation ${fixture.mutation}`);
  }
  return { channel: original.channel, value };
}

function validate(): void {
  const actual = sha(bytes);
  const pin = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  if (actual !== pin) fail("hash mismatch");
  const packageVersion = JSON.parse(readFileSync(join(root, "../../../packages/protocol/package.json"), "utf8")).version;
  if (contract.protocol_release !== "0.7.6" || !releaseAtLeast(packageVersion, contract.protocol_release)) fail("version drift");
  if (contract.positive_vectors.length !== 4 || contract.privacy_vectors.length !== 6 || contract.negative_vectors.length !== 16) fail("counts");
  for (const item of contract.positive_vectors) {
    if (!valid(item.channel, item.value)) fail(item.name);
    console.log(`PASS ${item.name}`);
  }
  const privacyBytes = contract.privacy_vectors.map((item: Obj) => {
    const parsed = ProviderMemoryEnvelopeSchema.parse(item.value);
    return canonicalJson(parsed);
  });
  if (new Set(privacyBytes).size !== 1) fail("privacy vectors differ");
  console.log(`PASS privacy_equivalence causes=${privacyBytes.length} bytes=${Buffer.byteLength(privacyBytes[0]!, "utf8")}`);
  for (const fixture of contract.negative_vectors) {
    const candidate = mutated(fixture);
    let rejected: boolean;
    if (candidate.raw) {
      try { parseCanonicalFrame(candidate.raw); rejected = false; } catch { rejected = true; }
    } else rejected = !valid(candidate.channel, candidate.value);
    if (!rejected) fail(`${fixture.name} accepted`);
    console.log(`PASS rejects ${fixture.name}`);
  }
  console.log(`TURN_MEMORY_CONTRACT_TS_OK positive=4 privacy=6 negative=16 sha256=${actual}`);
}

export function runValidatorCommand(args: readonly string[], input?: Buffer): Buffer {
  const emit = args.indexOf("--emit-vector");
  if (args.includes("--message-stdin")) {
    const message = input ?? readFileSync(0);
    const value = parseCanonicalFrame(message) as Obj;
    const channel = value.profile === "atum.turn-memory/1" ? "turn_request" : "host_decision";
    if (!valid(channel, value)) fail("message schema");
    return Buffer.from(`PASS message ${sha(message)}\n`, "utf8");
  }
  if (emit >= 0) return Buffer.from(canonicalJson(vector(args[emit + 1]!).value), "utf8");
  return fail(`unsupported validator command: ${args.join(" ")}`);
}

if (resolve(process.argv[1] ?? "") === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  if (args.length === 0) validate();
  else process.stdout.write(runValidatorCommand(args));
}
