import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

import {
  AgentGrantDeliverySchema,
  AgentGrantProposeResponseSchema,
  canonicalJson,
  parseAgentGrantDelivery,
  parseCanonicalFrame,
} from "@atum/protocol";

type Obj = Record<string, any>;
const root = dirname(fileURLToPath(import.meta.url));
const bytes = readFileSync(join(root, "agent-grant-delivery-contract.json"));
const contract = JSON.parse(bytes.toString("utf8")) as Obj;
const fail = (message: string): never => { throw new Error(message); };
const sha = (value: Uint8Array) => createHash("sha256").update(value).digest("hex");
const clone = <T>(value: T): T => structuredClone(value);
const releaseAtLeast = (current: string, frozen: string): boolean => {
  const left = current.split(".").map(Number), right = frozen.split(".").map(Number);
  if (left.length !== 3 || right.length !== 3 || [...left, ...right].some((value) => !Number.isInteger(value) || value < 0)) return false;
  return left[0]! > right[0]! || (left[0] === right[0] && (left[1]! > right[1]! || (left[1] === right[1] && left[2]! >= right[2]!)));
};
const publicKey = createPublicKey({
  key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(contract.public_key_base64url, "base64url")]),
  format: "der",
  type: "spki",
});
const verifyGrant = (input: Uint8Array, signature: string) => verify(null, input, publicKey, Buffer.from(signature, "base64url"));
const positive = (name: string): Obj => contract.positive_vectors.find((item: Obj) => item.name === name) ?? fail(`missing ${name}`);

function validateValue(schema: string, value: unknown): void {
  if (schema === "delivery") {
    const parsed = parseAgentGrantDelivery(value, verifyGrant);
    if (!parsed.grant_request.command.includes("Cafe\u0301") || parsed.grant_request_canonical.normalize("NFC") === parsed.grant_request_canonical) {
      fail("NFD bytes were not preserved");
    }
    return;
  }
  if (!AgentGrantProposeResponseSchema.safeParse(value).success) fail("proposal response rejected");
}

function mutated(vector: Obj): Obj {
  const source = vector.schema === "delivery" ? positive("delivery_nfd_postgresql_bytes") : positive("proposal_replay_approved");
  const value = clone(source.value);
  if (vector.mutation === "set") value[vector.field] = vector.value;
  if (vector.mutation === "append") value[vector.field] += vector.value;
  if (vector.mutation === "signed_bytes") {
    value.grant_request_canonical_base64url = vector.grant_request_canonical_base64url;
    value.grant_request_signature = vector.grant_request_signature;
  }
  return value;
}

function parseMessage(raw: Buffer): void {
  const value = parseCanonicalFrame(raw) as Obj;
  validateValue(value.profile === "atum.agent-grant-delivery/1" ? "delivery" : "propose_response", value);
}

function validate(): void {
  const actual = sha(bytes);
  const pin = readFileSync(join(root, "PINNED-SHA256"), "utf8").trim();
  const v7 = readFileSync(join(root, "../v7/PINNED-SHA256"), "utf8").trim();
  const v4 = readFileSync(join(root, "../v4/PINNED-SHA256"), "utf8").trim();
  if (actual !== pin || contract.predecessor.sha256 !== v7 || contract.reuses.sha256 !== v4) fail("pin drift");
  if (contract.profile !== "atum.audience-one.agent-grant-delivery/1" || contract.wire.profile !== "atum.agent-grant-delivery/1" || contract.protocol_release !== "0.7.8" || contract.stage !== "S1e") fail("metadata drift");
  const packageVersion = JSON.parse(readFileSync(join(root, "../../../packages/protocol/package.json"), "utf8")).version;
  if (!releaseAtLeast(packageVersion, contract.protocol_release) || contract.positive_vectors.length !== 3 || contract.negative_vectors.length !== 11) fail("release or count drift");
  for (const vector of contract.positive_vectors as Obj[]) {
    validateValue(vector.schema, vector.value);
    console.log(`PASS ${vector.name}`);
  }
  for (const vector of contract.negative_vectors as Obj[]) {
    let rejected = false;
    try { validateValue(vector.schema, mutated(vector)); } catch { rejected = true; }
    if (!rejected) fail(`${vector.name} was accepted`);
    console.log(`PASS rejects ${vector.name}`);
  }
  console.log(`AGENT_GRANT_DELIVERY_CONTRACT_TS_OK positive=3 negative=11 sha256=${actual}`);
}

export function runValidatorCommand(args: readonly string[], input?: Buffer): Buffer {
  const emit = args.indexOf("--emit-vector");
  const decodedSha = args.indexOf("--decoded-sha");
  if (args.includes("--message-stdin")) {
    const raw = input ?? readFileSync(0);
    parseMessage(raw);
    return Buffer.from(`PASS message ${sha(raw)}\n`, "utf8");
  }
  if (emit >= 0) return Buffer.from(canonicalJson(positive(args[emit + 1]!).value), "utf8");
  if (decodedSha >= 0) {
    const parsed = parseAgentGrantDelivery(positive(args[decodedSha + 1]!).value, verifyGrant);
    return Buffer.from(`${sha(Buffer.from(parsed.grant_request_canonical, "utf8"))}\n`, "utf8");
  }
  return fail(`unsupported validator command: ${args.join(" ")}`);
}

if (resolve(process.argv[1] ?? "") === fileURLToPath(import.meta.url)) {
  const args = process.argv.slice(2);
  if (args.length === 0) validate();
  else process.stdout.write(runValidatorCommand(args));
}
