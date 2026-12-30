import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import {
  AgentSessionAttachErrorSchema,
  AgentSessionAttachRefusalSchema,
  AgentSessionClaimResultSchema,
  AgentSessionClaimSchema,
  AgentSessionHeartbeatAckSchema,
  AgentSessionHeartbeatSchema,
  canonicalJson,
  parseCanonicalFrame,
} from "@atum/protocol";

type Obj = Record<string, any>;
type Schema = { safeParse(value: unknown): { success: boolean; error?: unknown } };
const root = dirname(fileURLToPath(import.meta.url));
const contractBytes = readFileSync(join(root, "agent-session-attach-contract.json"));
const contract = JSON.parse(contractBytes.toString("utf8")) as Obj;
const fail = (message: string): never => { throw new Error(message); };
const sha = (value: Uint8Array | string) => createHash("sha256").update(value).digest("hex");
const clone = <T>(value: T): T => structuredClone(value);
const releaseAtLeast = (current: string, frozen: string): boolean => {
  const left = current.split(".").map(Number), right = frozen.split(".").map(Number);
  if (left.length !== 3 || right.length !== 3 || [...left, ...right].some((value) => !Number.isInteger(value) || value < 0)) return false;
  return left[0]! > right[0]! || (left[0] === right[0] && (left[1]! > right[1]! || (left[1] === right[1] && left[2]! >= right[2]!)));
};

const schemas: Record<string, Schema> = {
  claim: AgentSessionClaimSchema,
  claim_result: AgentSessionClaimResultSchema,
  heartbeat: AgentSessionHeartbeatSchema,
  heartbeat_ack: AgentSessionHeartbeatAckSchema,
  refusal: AgentSessionAttachRefusalSchema,
  error: AgentSessionAttachErrorSchema,
};

function positive(name: string): Obj {
  return contract.positive_vectors.find((value: Obj) => value.name === name) ?? fail(`missing vector ${name}`);
}

function baseFor(vector: Obj): Obj {
  if (vector.schema === "claim") return clone(positive("claim_process_start").value);
  if (vector.schema === "heartbeat") return clone(positive("heartbeat_acknowledge_and_complete").value);
  if (vector.schema === "heartbeat_ack") return clone(positive("heartbeat_ack_recalled_tombstone").value);
  if (vector.schema === "refusal") return clone(positive("attach_refusal_session_not_live").value);
  if (vector.schema === "error") return clone(positive("attach_error_unauthorized").value);
  if (vector.schema === "claim_result" && ["set", "add"].includes(vector.mutation) && vector.field === "next_poll_seconds") {
    return clone(positive("claim_result_none").value);
  }
  if (vector.schema === "claim_result" && vector.mutation === "add" && vector.field === "session_lease_token") {
    return clone(positive("claim_result_none").value);
  }
  return clone(positive("claim_result_pending_unicode").value);
}

function mutate(vector: Obj): Obj {
  const value = baseFor(vector);
  if (vector.mutation === "add") value[vector.field] = "forbidden";
  if (vector.mutation === "set") value[vector.field] = vector.value;
  if (vector.mutation === "pending_remove_text") delete value.requests[0].text;
  if (vector.mutation === "recalled_add_text") value.requests[0].text = "must not survive recall";
  if (vector.mutation === "pending_text_bytes") value.requests[0].text = "x".repeat(vector.count);
  if (vector.mutation === "pending_locale_scalars") value.requests[0].locale = "x".repeat(vector.count);
  if (vector.mutation === "requests_descending") {
    value.requests = [
      { ...value.requests[0], sequence: 2 },
      { ...value.requests[0], request_id: "ffffffff-ffff-ffff-ffff-ffffffffffff", sequence: 1 },
    ];
  }
  if (vector.mutation === "requests_count") {
    value.requests = Array.from({ length: vector.count }, (_, index) => ({ ...value.requests[0], sequence: index + 1 }));
  }
  if (vector.mutation === "sequence_list") value[vector.field] = vector.value;
  if (vector.mutation === "sequence_count") value[vector.field] = Array.from({ length: vector.count }, (_, index) => index + 1);
  if (vector.mutation === "session_token_ascii_bytes") value.session.session_lease_token = "x".repeat(vector.count);
  if (vector.mutation === "session_token_set") value.session.session_lease_token = vector.value;
  return value;
}

function schemaForMessage(value: Obj): string {
  if ("result" in value) return "claim_result";
  if ("code" in value) return "error";
  if (value.status === "ok") return "heartbeat_ack";
  if ("status" in value) return "refusal";
  if ("sent_at" in value) return "heartbeat";
  return "claim";
}

function parseMessage(bytes: Buffer): void {
  const value = parseCanonicalFrame(bytes) as Obj;
  const schema = schemaForMessage(value);
  const result = schemas[schema]!.safeParse(value);
  if (!result.success) fail(`message failed ${schema}: ${String(result.error)}`);
}

function validate(): void {
  const actual = sha(contractBytes);
  const pinned = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  if (actual !== pinned) fail(`contract hash mismatch ${actual}`);
  const v6 = readFileSync(join(root, "../v6/PINNED-SHA256"), "utf8").trim();
  const v4 = readFileSync(join(root, "../v4/PINNED-SHA256"), "utf8").trim();
  if (contract.predecessor.sha256 !== v6 || contract.reuses.sha256 !== v4) fail("cross-pin drift");
  const packageVersion = JSON.parse(readFileSync(join(root, "../../../packages/protocol/package.json"), "utf8")).version;
  if (contract.profile !== "atum.audience-one.agent-session-attach/1" || contract.wire.profile !== "atum.agent-session-attach/1" || contract.stage !== "S1d" || contract.protocol_release !== "0.7.7" || !releaseAtLeast(packageVersion, contract.protocol_release)) fail("profile or release drift");
  if (contract.positive_vectors.length !== 13 || contract.negative_vectors.length !== 34) fail("fixture counts drifted");
  for (const vector of contract.positive_vectors as Obj[]) {
    const result = schemas[vector.schema]!.safeParse(vector.value);
    if (!result.success) fail(`${vector.name} failed ${String(result.error)}`);
    console.log(`PASS ${vector.name}`);
  }
  for (const vector of contract.negative_vectors as Obj[]) {
    if (schemas[vector.schema]!.safeParse(mutate(vector)).success) fail(`${vector.name} was accepted`);
    console.log(`PASS rejects ${vector.name}`);
  }
  console.log(`AGENT_SESSION_ATTACH_CONTRACT_TS_OK positive=13 negative=34 sha256=${actual}`);
}

export function runValidatorCommand(args: readonly string[], input?: Buffer): Buffer {
  const emit = args.indexOf("--emit-vector");
  if (args.includes("--message-stdin")) {
    const message = input ?? readFileSync(0);
    parseMessage(message);
    return Buffer.from(`PASS message ${sha(message)}\n`, "utf8");
  }
  if (emit >= 0) {
    const vector = positive(args[emit + 1]!);
    return Buffer.from(canonicalJson(vector.value), "utf8");
  }
  return fail(`unsupported validator command: ${args.join(" ")}`);
}

if (resolve(process.argv[1] ?? "") === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  if (args.length === 0) validate();
  else process.stdout.write(runValidatorCommand(args));
}
