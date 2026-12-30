#!/usr/bin/env node
// Author or --check the additive spec/work-route/v1.9 pack (the owner's saved Mac order)
// after building @atum/protocol. Every base file except the README, contract and schemas is carried byte for byte.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import * as priority from "../../packages/protocol/dist/esm/work-relay-priority.js";

const Ajv2020 = createRequire(new URL("../../package.json", import.meta.url))("ajv/dist/2020");
const base = new URL("v1.8/", import.meta.url);
const target = new URL("v1.9/", import.meta.url);
const read = (dir, name) => readFileSync(new URL(name, dir));
const json = (value) => Buffer.from(JSON.stringify(value, null, 2) + "\n", "utf8");
const byBytes = (a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b));

const digestOf = (files, body) => {
  const digest = createHash("sha256");
  for (const name of files) {
    const path = Buffer.from(name, "utf8"), bytes = body(name);
    const pathLen = Buffer.alloc(4), bodyLen = Buffer.alloc(8);
    pathLen.writeUInt32BE(path.length);
    bodyLen.writeBigUInt64BE(BigInt(bytes.length));
    digest.update(pathLen).update(path).update(bodyLen).update(bytes);
  }
  return digest.digest("hex");
};

const contract = JSON.parse(read(base, "contract.json").toString("utf8"));
const basePin = read(base, "PINNED-SHA256").toString("utf8").trim();
assert.equal(digestOf(contract.pack_files, (name) => read(base, name)), basePin, "work-route/v1.8 drifted from its pin");

const rewritten = new Set(["README.md", "contract.json", "schemas.json"]);
const outputs = new Map(contract.pack_files.filter((name) => !rewritten.has(name)).map((name) => [name, read(base, name)]));

contract.version = "1.9";
contract.base = {
  contract: "atum.work-route/1.8", path: "spec/work-route/v1.8", sha256: basePin,
  rule: "additive; all /1 through /1.8 shapes and fixtures byte-identical; adds the owner's saved Mac order (read and compare-and-set)",
};
contract.row += ". Amendment 1.9: REQ-MULTIMAC-T3-FAILOVER-01 the owner's saved Mac order";
contract.parameters.relay_priority_max_devices = priority.WORK_RELAY_PRIORITY_MAX;

// The client never names the owner or a server-written field.
contract.directions.owner_to_platform_priority = { forbidden_fields: [
  "owner", "ownerPrincipal", "p_owner", "accountId", "principal", "revision", "updatedAt", "createdAt", "companyId",
  "*secret*", "*token*", "*authorization*", "*cookie*",
] };
contract.directions.platform_to_owner_priority = { forbidden_fields: [
  "owner", "ownerPrincipal", "displayName", "endpoint", "companyId", "reason",
  "*secret*", "*token*", "*authorization*", "*cookie*",
] };

const SAFE_MAX = Number.MAX_SAFE_INTEGER;
const max = priority.WORK_RELAY_PRIORITY_MAX;
const obj = (required) => ({ type: "object", required, optional: {}, additional: false });
Object.assign(contract.types, {
  relay_priority_order: { type: "array", items: { ref: "uuid" }, min: 0, max, unique: true },
  relay_priority_read_request: obj({ operation: { const: "work_relay_priority_read" } }),
  relay_priority_set_request: obj({
    operation: { const: "work_relay_priority_set" },
    expectedRevision: { type: "integer", min: 0, max: SAFE_MAX },
    deviceOrder: { ref: "relay_priority_order" },
  }),
  relay_priority: { anyOf: [
    obj({ revision: { const: 0 }, deviceOrder: { type: "array", items: { ref: "uuid" }, min: 0, max: 0 } }),
    obj({ revision: { type: "integer", min: 1, max: SAFE_MAX }, deviceOrder: { ref: "relay_priority_order" } }),
  ] },
});
const messages = {
  "relay_priority_read.request": ["owner_to_platform_priority", "relay_priority_read_request", priority.WorkRelayPriorityReadRequestSchema],
  "relay_priority_read.response": ["platform_to_owner_priority", "relay_priority", priority.WorkRelayPrioritySchema],
  "relay_priority_set.request": ["owner_to_platform_priority", "relay_priority_set_request", priority.WorkRelayPrioritySetRequestSchema],
  "relay_priority_set.response": ["platform_to_owner_priority", "relay_priority", priority.WorkRelayPrioritySchema],
};
for (const [name, [direction, ref]] of Object.entries(messages)) contract.messages[`work.1.9.${name}`] = { direction, schema: { ref } };

contract.semantic_rules.push(
  { id: "relay_priority_orders_only", rule: "The saved order ranks Macs that are already eligible for a turn. It never makes a Mac eligible, chooses a payer, or reaches company Work." },
  { id: "relay_priority_absent_is_automatic", rule: "Revision 0 with an empty order means the owner never saved one. A cleared order keeps its positive revision. Both rank automatically." },
  { id: "relay_priority_exclusive_choice_wins", rule: "A Mac chosen on the assistant's own Work selection (deviceServiceId, 1.5) stays exclusive. The saved order applies only when no Mac is chosen there." },
  { id: "relay_priority_compare_and_set", rule: "A set applies only when expectedRevision is the stored revision, else 409 matrix_conflict and nothing changes. Success answers the stored order with the next revision, or the same revision when the order did not change." },
  { id: "relay_priority_refusals", rule: "400 invalid, 403 for any device the owner may not order (without naming it or saying why), 503 when the order cannot be read or the stored value is malformed. A refusal is never answered as revision 0." },
);

const mac = (n) => `06730000-0000-4000-8000-${String(n).padStart(12, "0")}`;
const macs = (n) => Array.from({ length: n }, (_, i) => mac(i + 1));
const readReq = { operation: "work_relay_priority_read" };
const setReq = { operation: "work_relay_priority_set", expectedRevision: 3, deviceOrder: [mac(2), mac(1)] };
const fixtures = {
  "relay-priority-read-request": ["relay_priority_read.request", readReq],
  "relay-priority-read-request-names-owner": ["relay_priority_read.request", { ...readReq, owner: mac(9) }, "forbidden_field"],
  "relay-priority-read-request-extra-key": ["relay_priority_read.request", { ...readReq, agentPrincipal: mac(9) }, "unknown_field"],
  "relay-priority-read-never-saved": ["relay_priority_read.response", { revision: 0, deviceOrder: [] }],
  "relay-priority-read-saved": ["relay_priority_read.response", { revision: 3, deviceOrder: [mac(2), mac(1)] }],
  "relay-priority-read-cleared": ["relay_priority_read.response", { revision: 4, deviceOrder: [] }],
  "relay-priority-read-order-without-revision": ["relay_priority_read.response", { revision: 0, deviceOrder: [mac(1)] }, "variant"],
  "relay-priority-set-request": ["relay_priority_set.request", setReq],
  "relay-priority-set-request-first-save": ["relay_priority_set.request", { ...setReq, expectedRevision: 0 }],
  "relay-priority-set-request-clear": ["relay_priority_set.request", { ...setReq, deviceOrder: [] }],
  "relay-priority-set-request-sixteen": ["relay_priority_set.request", { ...setReq, deviceOrder: macs(max) }],
  "relay-priority-set-request-seventeen": ["relay_priority_set.request", { ...setReq, deviceOrder: macs(max + 1) }, "bound"],
  "relay-priority-set-request-duplicate": ["relay_priority_set.request", { ...setReq, deviceOrder: [mac(1), mac(1)] }, "unique"],
  "relay-priority-set-request-uppercase-id": ["relay_priority_set.request", { ...setReq, deviceOrder: ["ABCDEF00-0000-4000-8000-000000000001"] }, "pattern"],
  "relay-priority-set-request-negative-revision": ["relay_priority_set.request", { ...setReq, expectedRevision: -1 }, "bound"],
  "relay-priority-set-request-no-revision": ["relay_priority_set.request", { operation: setReq.operation, deviceOrder: [] }, "missing"],
  "relay-priority-set-request-names-owner": ["relay_priority_set.request", { ...setReq, ownerPrincipal: mac(9) }, "forbidden_field"],
  "relay-priority-set-response": ["relay_priority_set.response", { revision: 4, deviceOrder: [mac(2), mac(1)] }],
  "relay-priority-set-response-malformed": ["relay_priority_set.response", { revision: 4 }, "variant"],
};

const jsonObj = (properties) => ({ type: "object", additionalProperties: false, required: Object.keys(properties), properties });
const jsonOrder = { type: "array", items: { type: "string", pattern: "^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$" }, maxItems: max, uniqueItems: true };
const schemas = JSON.parse(read(base, "schemas.json").toString("utf8"));
Object.assign(schemas, {
  WorkRelayPriorityReadRequestSchema: jsonObj({ operation: { const: "work_relay_priority_read" } }),
  WorkRelayPrioritySetRequestSchema: jsonObj({
    operation: { const: "work_relay_priority_set" },
    expectedRevision: { type: "integer", minimum: 0, maximum: SAFE_MAX }, deviceOrder: jsonOrder,
  }),
  WorkRelayPrioritySchema: { anyOf: [
    jsonObj({ revision: { const: 0 }, deviceOrder: { type: "array", maxItems: 0 } }),
    jsonObj({ revision: { type: "integer", minimum: 1, maximum: SAFE_MAX }, deviceOrder: jsonOrder }),
  ] },
});
const ajv = new Ajv2020({ strict: true });
const published = {
  "relay_priority_read.request": ajv.compile(schemas.WorkRelayPriorityReadRequestSchema),
  "relay_priority_set.request": ajv.compile(schemas.WorkRelayPrioritySetRequestSchema),
  "relay_priority_read.response": ajv.compile(schemas.WorkRelayPrioritySchema),
};
published["relay_priority_set.response"] = published["relay_priority_read.response"];

for (const [name, [message, value, violation]] of Object.entries(fixtures)) {
  const file = `fixtures/1.9/${name}.${violation ? "reject" : "accept"}.json`;
  assert.equal(messages[message][2].safeParse(value).success, !violation, `Zod disagrees with ${file}`);
  assert.equal(published[message](value), !violation, `JSON Schema disagrees with ${file}`);
  outputs.set(file, json(value));
  contract.fixtures.push({ file, message: `work.1.9.${message}`, expect: violation ? "reject" : "accept", ...(violation ? { violation } : {}) });
}
contract.fixtures.sort((a, b) => byBytes(a.file, b.file));

outputs.set("README.md", Buffer.from(read(new URL("./", import.meta.url), "readme-1.9.md").toString("utf8").replace("{{BASE_PIN}}", basePin), "utf8"));
outputs.set("schemas.json", json(schemas));
contract.pack_files = ["contract.json", ...outputs.keys()].sort(byBytes);
outputs.set("contract.json", json(contract));
const pin = digestOf(contract.pack_files, (name) => outputs.get(name));
outputs.set("PINNED-SHA256", Buffer.from(`${pin}\n`, "utf8"));

const checking = process.argv.includes("--check");
for (const [name, body] of outputs) {
  if (checking) assert.deepEqual(read(target, name), body, `drift in spec/work-route/v1.9/${name}`);
  else {
    const file = new URL(name, target);
    mkdirSync(new URL("./", file), { recursive: true });
    writeFileSync(file, body);
  }
}
console.log(`OK work-route 1.9 pack ${checking ? "matches" : "written"} sha256=${pin} added_fixtures=${Object.keys(fixtures).length} total_fixtures=${contract.fixtures.length}`);
