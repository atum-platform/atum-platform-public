import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import {
  AgentGrantProposeResponseSchema, AgentGrantProposeSchema, AgentReceiptBatchSchema,
  AgentSessionAckSchema, AgentSessionRefusalSchema, AgentSessionReportRefusalSchema,
  AgentSessionSettleSchema, GrantRequestSchema, SignedAgentGrantSchema,
  agentGrantSigningInput, canonicalJson, parseCanonicalFrame,
} from "@atum/protocol";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const contractBytes = readFileSync(join(root, "agent-session-contract.json"));
const contract = JSON.parse(contractBytes.toString("utf8")) as Obj;
const domain = Buffer.from("atum.agent-grant.v1\0", "utf8");
const fail = (message: string): never => { throw new Error(message); };
const sha = (value: Uint8Array | string) => createHash("sha256").update(value).digest("hex");
const clone = <T>(value: T): T => structuredClone(value);

const schemas: Record<string, { safeParse(value: unknown): { success: boolean; error?: unknown } }> = {
  propose: AgentGrantProposeSchema, propose_response: AgentGrantProposeResponseSchema,
  report: AgentReceiptBatchSchema, settle: AgentSessionSettleSchema, ack: AgentSessionAckSchema,
  refusal: AgentSessionRefusalSchema, report_refusal: AgentSessionReportRefusalSchema,
  grant_request: GrantRequestSchema, signed_grant: SignedAgentGrantSchema,
};

function positive(name: string): Obj {
  return contract.positive_vectors.find((value: Obj) => value.name === name) ?? fail(`missing vector ${name}`);
}
function baseFor(schema: string): any {
  const names: Record<string, string> = { propose: "propose_shell_web_to_server", report: "report_batch_device_to_server", ack: "ack_ok_replayed", report_refusal: "refusal_receipt_budget_exhausted_carries_sequence", grant_request: "grant_request_signed_payload" };
  return clone(positive(names[schema] ?? "propose_shell_web_to_server").value);
}
function mutate(vector: Obj): unknown {
  if (vector.schema === "raw") return null;
  if (vector.schema === "signed_grant") {
    const request = baseFor("grant_request");
    const value: Obj = { grant_request: request, grant_request_canonical: canonicalJson(request), grant_request_key_id: "fixture-key-1", grant_request_signature: "A".repeat(86) };
    if (vector.mutation === "signature_length") value.grant_request_signature = "A".repeat(vector.count);
    if (vector.mutation === "canonical_bytes") value.grant_request_canonical = "x".repeat(vector.count);
    return value;
  }
  const value: Obj = baseFor(vector.schema);
  if (vector.mutation === "canonical_binding") {
    const signed = clone(positive("ack_ok_with_signed_grant").value);
    signed.grants[0].grant_request.command = "printf 'tampered'";
    return signed;
  }
  if (vector.mutation === "add") value[vector.field] = vector.field.endsWith("_id") ? "23ecef00-3d3b-41ef-9e44-802dca41dc14" : "forbidden";
  if (vector.mutation === "receipt_add") value.receipts[0][vector.field] = "forbidden";
  if (vector.mutation === "remove") delete value[vector.field];
  if (vector.mutation === "empty_effect") value.effect = { items: [], paths: [] };
  if (vector.mutation === "command_bytes") value.command = "x".repeat(vector.count);
  if (vector.mutation === "items") value.effect.items = Array.from({ length: vector.count }, (_, index) => ({ label: "item", value: String(index) }));
  if (vector.mutation === "paths") value.effect.paths = Array.from({ length: vector.count }, (_, index) => `path-${index}`);
  if (vector.mutation === "statement") value.effect.statement = "x".repeat(vector.count);
  if (vector.mutation === "label") value.label = "x".repeat(vector.count);
  if (vector.mutation === "command_medium") value.command_medium = "x".repeat(vector.count);
  if (vector.mutation === "receipts") value.receipts = Array.from({ length: vector.count }, (_, index) => ({ ...value.receipts[0], receipt_key: `receipt-${index}`, sequence: index + 1 }));
  if (vector.mutation === "sequence_gap") value.receipts = [value.receipts[0], { ...value.receipts[0], receipt_key: "receipt-gap", sequence: 3 }];
  if (vector.mutation === "duplicate_receipt_key") value.receipts = [value.receipts[0], { ...value.receipts[0], sequence: 2 }];
  if (vector.mutation === "sequence_zero") value.receipts[0].sequence = 0;
  if (vector.mutation === "partial_signature") value.grants = [{ grant_id: "6de16989-10d8-4d16-94bf-421f2e640553", state: "approved", expires_at: "2026-08-09T10:10:00Z", grant_request_key_id: "key" }];
  if (vector.mutation === "invalid_uuid") value[vector.field] = "not-a-uuid";
  if (vector.mutation === "invalid_timestamp") value[vector.field] = "2026-08-09TNOPE";
  if (vector.mutation === "wrong_boolean") value[vector.field] = "false";
  return value;
}

function rejectRaw(vector: Obj): boolean {
  const bytes = vector.raw_base64 ? Buffer.from(vector.raw_base64, "base64") : Buffer.from(vector.raw_utf8, "utf8");
  try { parseCanonicalFrame(bytes); return false; } catch { return true; }
}

function parseMessage(bytes: Buffer): void {
  const value = parseCanonicalFrame(bytes) as Obj;
  const schema = value.protocol === 0 ? "grant_request" : value.outcome && value.sent_at ? "settle" : value.receipts ? "report" : value.status === "ok" ? "ack" : value.status ? ("accepted_through_sequence" in value ? "report_refusal" : "refusal") : value.state === "proposed" && value.grant_id ? "propose_response" : "propose";
  const result = schemas[schema]!.safeParse(value);
  if (!result.success) fail(`message failed ${schema}`);
}

function validate(): void {
  const actual = sha(contractBytes);
  const pinned = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  if (actual !== pinned) fail(`contract hash mismatch ${actual}`);
  if (contract.profile !== "atum.audience-one.agent-session/1" || contract.stage !== "S1b" || contract.protocol_release !== "0.7.5") fail("profile or release drift");
  const v3Canonical = JSON.parse(readFileSync(join(root, "../v3/host-fs-contract.json"), "utf8")).canonical_json;
  if (JSON.stringify(contract.canonical_json) !== JSON.stringify(v3Canonical)) fail("canonical_json must equal v3 verbatim");
  if (contract.positive_vectors.length !== 16 || contract.signing_vectors.length !== 4 || contract.negative_vectors.length !== 38) fail("fixture counts drifted");
  for (const vector of contract.positive_vectors as Obj[]) {
    const result = schemas[vector.schema]!.safeParse(vector.value);
    if (!result.success) fail(`${vector.name} failed ${String(result.error)}`);
    console.log(`PASS ${vector.name}`);
  }
  for (const vector of contract.signing_vectors as Obj[]) {
    const actualDigest = sha(Buffer.concat([domain, Buffer.from(vector.canonical, "utf8")]));
    if (actualDigest !== vector.signing_input_sha256) fail(`${vector.name} signing digest drifted: ${actualDigest}`);
    console.log(`PASS signing_input ${actualDigest}`);
  }
  for (const vector of contract.negative_vectors as Obj[]) {
    const rejected = vector.schema === "raw" ? rejectRaw(vector) : !schemas[vector.schema]!.safeParse(mutate(vector)).success;
    if (!rejected) fail(`${vector.name} was accepted`);
    console.log(`PASS rejects ${vector.name}`);
  }
  console.log(`AGENT_SESSION_CONTRACT_TS_OK positive=16 signing=4 negative=38 sha256=${actual}`);
}

export function runValidatorCommand(args: readonly string[], input?: Buffer): Buffer {
  const emit = args.indexOf("--emit-vector");
  const emitSigning = args.indexOf("--emit-signing-input");
  const verifyGrant = args.indexOf("--verify-grant");
  if (args.includes("--message-stdin")) {
    const message = input ?? readFileSync(0);
    parseMessage(message);
    return Buffer.from(`PASS message ${sha(message)}\n`, "utf8");
  }
  if (emit >= 0) {
    const vector = positive(args[emit + 1]!);
    return Buffer.from(canonicalJson(vector.value), "utf8");
  }
  if (emitSigning >= 0) {
    const vector = contract.signing_vectors.find((value: Obj) => value.name === args[emitSigning + 1]) ?? fail("signing vector missing");
    return Buffer.from(`PASS signing_input ${sha(Buffer.concat([domain, Buffer.from(vector.canonical, "utf8")]))}\n`, "utf8");
  }
  if (verifyGrant >= 0) {
    const vector = contract.signing_vectors.find((value: Obj) => value.name === args[verifyGrant + 1]) ?? fail("signing vector missing");
    const verificationDomain = vector.name === "domain_swapped" ? Buffer.from("atum.execution-request.v1\0") : domain;
    const key = createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x: vector.public_key_base64url }, format: "jwk" });
    const result = verify(null, Buffer.concat([verificationDomain, Buffer.from(vector.canonical, "utf8")]), key, Buffer.from(vector.signature, "base64url"));
    return Buffer.from(`PASS verify ${vector.name} ${result}\n`, "utf8");
  }
  return fail(`unsupported validator command: ${args.join(" ")}`);
}

if (resolve(process.argv[1] ?? "") === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  if (args.length === 0) validate();
  else process.stdout.write(runValidatorCommand(args));
}
