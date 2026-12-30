#!/usr/bin/env node
// Author or --check the frozen spec/mobile-native-api/v1.7 (atum.mobile-native-api/1.7)
// contract pack admitting Phase 2 Company Work teammate routes and Atum-Company-Work: 1
// capability profile cleanly atop v1.6 (leaving v1.6 byte-identical).
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import * as cw from "../../packages/protocol/dist/esm/company-work.js";

const base = new URL("v1.6/", import.meta.url);
const companyWork = new URL("../company-work/v1/", import.meta.url);
const target = new URL("v1.7/", import.meta.url);
const readText = (url) => readFileSync(url, "utf8");
const jsonBuf = (value) => Buffer.from(JSON.stringify(value, null, 2) + "\n", "utf8");
const sha256Hex = (input) => createHash("sha256").update(input, "utf8").digest("hex");

const basePin = readText(new URL("PINNED-SHA256", base)).trim();
const companyWorkPin = readText(new URL("PINNED-SHA256", companyWork)).trim();

const COMPANY_A = "c1111111-1111-4111-8111-111111111111";
const COMPANY_B = "c1111111-1111-4111-8111-111111111112";

const MEMBERSHIPS_BOTH_OK = {
  [COMPANY_A]: { entitled: true, enabled: true },
  [COMPANY_B]: { entitled: false, enabled: false },
};
const MEMBERSHIPS_ONE_FAILED = {
  [COMPANY_A]: { entitled: true, enabled: true },
  [COMPANY_B]: { entitled: true, enabled: true, lookupFailed: true },
};

// Fixed outputs captured from matrixCompanyWorkspace at 3ee6d0458. The comparison
// script replays the inputs through the handler independently of this generator.
const legacy = [
  ["F-1-invites-1-wire-1.3", "1.3", "1", 200, {"schemaVersion":1,"directoryInvite":"ready","emailInvite":"delivery_unavailable","emailCreation":"ready","emailDelivery":"not_implemented","inviteLink":"ready","emailAutoClaim":"verification_required"}],
  ["F-1-wire-1.10", "1.10", null, 200, {"schemaVersion":11,"wireVersion":"1.10","supportedWireVersions":["1","1.1","1.2","1.3","1.4","1.5","1.6","1.7","1.8","1.9","1.10"],"features":{"directoryInvitations":true}}],
  ["F-1-wire-1.3", "1.3", null, 200, {"schemaVersion":4,"wireVersion":"1.3","supportedWireVersions":["1","1.1","1.2","1.3","1.4","1.5"],"features":{"ownership":true,"invitationLifecycle":true,"capabilityDiscovery":true,"channelAdmission":true,"companyConversations":true},"activation":{"teamAdmin":"active","channelAdmission":"active","companyConversations":"inactive"},"controller":{"roomReconciliation":"ready"}}],
  ["F-2-wire-1.9", "1.9", null, 200, {"schemaVersion":10,"wireVersion":"1.9","supportedWireVersions":["1","1.1","1.2","1.3","1.4","1.5","1.6","1.7","1.8","1.9"],"features":{"emailInvitations":true,"emailAutoClaim":"verification_required"}}],
  ["F-2-invites-3", "1.3", "3", 200, {"schemaVersion":3,"directoryInvite":"ready","emailInvite":"verification_required","emailCreation":"ready","emailDelivery":"ready","inviteLink":"ready","emailAutoClaim":"verification_required","directAdd":"ready"}],
  ["F-2-invites-2", "1.3", "2", 200, {"schemaVersion":2,"directoryInvite":"ready","emailInvite":"verification_required","emailCreation":"ready","emailDelivery":"ready","inviteLink":"ready","emailAutoClaim":"verification_required"}],
  ["F-2-no-wire", null, null, 200, {"schemaVersion":4,"wireVersion":"1.3","supportedWireVersions":["1","1.1","1.2","1.3","1.4","1.5"],"features":{"ownership":true,"invitationLifecycle":true,"capabilityDiscovery":true,"channelAdmission":true,"companyConversations":true},"activation":{"teamAdmin":"active","channelAdmission":"active","companyConversations":"inactive"},"controller":{"roomReconciliation":"ready"}}],
  ["F-2-invalid-invites", "1.3", "4", 400, {"error":"matrix_400"}],
].map(([id, wireHeader, companyInvitesHeader, status, body]) => ({
  id, companyWorkHeader: null, companyInvitesHeader, wireHeader, flagEnabled: true,
  memberships: MEMBERSHIPS_BOTH_OK, outcome: "legacy_unchanged", status, body,
  compactJsonSha256: sha256Hex(JSON.stringify(body)),
  byteIdenticalTo: id === "F-2-no-wire" ? "F-1-wire-1.3" : null,
}));
const f3WorkAlone = cw.evaluateCompanyCapabilitiesProfile({
  companyWorkHeader: "1",
  companyInvitesHeader: null,
  wireHeader: null,
  flagEnabled: true,
  memberships: MEMBERSHIPS_BOTH_OK,
});
const f3WorkWithWire110 = cw.evaluateCompanyCapabilitiesProfile({
  companyWorkHeader: "1",
  companyInvitesHeader: null,
  wireHeader: "1.10",
  flagEnabled: true,
  memberships: MEMBERSHIPS_BOTH_OK,
});
const f3FlagOff = cw.evaluateCompanyCapabilitiesProfile({
  companyWorkHeader: "1",
  companyInvitesHeader: null,
  wireHeader: null,
  flagEnabled: false,
  memberships: MEMBERSHIPS_BOTH_OK,
});
const f3PartialFailure = cw.evaluateCompanyCapabilitiesProfile({
  companyWorkHeader: "1",
  companyInvitesHeader: null,
  wireHeader: null,
  flagEnabled: true,
  memberships: MEMBERSHIPS_ONE_FAILED,
});
const f4ConflictInvites1 = cw.evaluateCompanyCapabilitiesProfile({
  companyWorkHeader: "1",
  companyInvitesHeader: "1",
  wireHeader: "1.3",
  flagEnabled: true,
  memberships: MEMBERSHIPS_BOTH_OK,
});
const f4ConflictInvites3 = cw.evaluateCompanyCapabilitiesProfile({
  companyWorkHeader: "1",
  companyInvitesHeader: "3",
  wireHeader: null,
  flagEnabled: false,
  memberships: MEMBERSHIPS_BOTH_OK,
});

for (const c of legacy) assert.equal(cw.evaluateCompanyCapabilitiesProfile(c).kind, c.outcome);
assert.equal(f3WorkAlone.kind, "company_work");
assert.equal(f3WorkWithWire110.kind, "company_work");
assert.equal(JSON.stringify(f3WorkAlone.body), JSON.stringify(f3WorkWithWire110.body), "F-3 wire header must not alter Company Work capability response");
assert.equal(f3FlagOff.kind, "company_work");
assert.deepEqual(f3FlagOff.body, { schemaVersion: 1, companies: {} });
assert.equal(f3PartialFailure.kind, "company_work");
assert.deepEqual(Object.keys(f3PartialFailure.body.companies), [COMPANY_A]);
assert.equal(f4ConflictInvites1.kind, "conflict_400");
assert.equal(f4ConflictInvites3.kind, "conflict_400");

const f1F4Vector = {
  profile: "atum.mobile-native-api.company-capabilities-f1-f4/1.7",
  cases: [
    ...legacy,
    { id: "F-3-missing-entitlement", companyWorkHeader: "1", companyInvitesHeader: null, wireHeader: null, flagEnabled: true, memberships: { [COMPANY_A]: null }, outcome: "company_work", status: 200, body: f3FlagOff.body, compactJsonSha256: sha256Hex(JSON.stringify(f3FlagOff.body)), byteIdenticalTo: "F-3-flag-off" },
    { id: "F-3-work-alone", companyWorkHeader: "1", companyInvitesHeader: null, wireHeader: null, flagEnabled: true, memberships: MEMBERSHIPS_BOTH_OK, outcome: "company_work", status: 200, body: f3WorkAlone.body, compactJsonSha256: sha256Hex(JSON.stringify(f3WorkAlone.body)), byteIdenticalTo: "F-3-work-with-wire-1.10" },
    { id: "F-3-work-with-wire-1.10", companyWorkHeader: "1", companyInvitesHeader: null, wireHeader: "1.10", flagEnabled: true, memberships: MEMBERSHIPS_BOTH_OK, outcome: "company_work", status: 200, body: f3WorkWithWire110.body, compactJsonSha256: sha256Hex(JSON.stringify(f3WorkWithWire110.body)), byteIdenticalTo: "F-3-work-alone" },
    { id: "F-3-flag-off", companyWorkHeader: "1", companyInvitesHeader: null, wireHeader: null, flagEnabled: false, memberships: MEMBERSHIPS_BOTH_OK, outcome: "company_work", status: 200, body: f3FlagOff.body, compactJsonSha256: sha256Hex(JSON.stringify(f3FlagOff.body)), byteIdenticalTo: null },
    { id: "F-3-partial-entitlement-lookup-failure", companyWorkHeader: "1", companyInvitesHeader: null, wireHeader: null, flagEnabled: true, memberships: MEMBERSHIPS_ONE_FAILED, outcome: "company_work", status: 200, body: f3PartialFailure.body, compactJsonSha256: sha256Hex(JSON.stringify(f3PartialFailure.body)), byteIdenticalTo: null },
    { id: "F-4-conflict-invites-1", companyWorkHeader: "1", companyInvitesHeader: "1", wireHeader: "1.3", flagEnabled: true, memberships: MEMBERSHIPS_BOTH_OK, outcome: "conflict_400", status: 400, body: { error: "company_work_invites_header_conflict" }, compactJsonSha256: sha256Hex(JSON.stringify({ error: "company_work_invites_header_conflict" })), byteIdenticalTo: "F-4-conflict-invites-3" },
    { id: "F-4-conflict-invites-3", companyWorkHeader: "1", companyInvitesHeader: "3", wireHeader: null, flagEnabled: false, memberships: MEMBERSHIPS_BOTH_OK, outcome: "conflict_400", status: 400, body: { error: "company_work_invites_header_conflict" }, compactJsonSha256: sha256Hex(JSON.stringify({ error: "company_work_invites_header_conflict" })), byteIdenticalTo: "F-4-conflict-invites-1" },
  ],
};

const ref = (name) => ({ ref: name });
const lit = (value) => ({ const: value });
const obj = (required, optional = {}) => ({ type: "object", required, optional, additional: false });

const types = {
  uuid: { type: "string", min: 36, max: 36, pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" },
  sha256: { type: "string", min: 64, max: 64, pattern: "[0-9a-f]{64}" },
  company_work_capability_entry: obj({
    contract: lit("atum.company-work/1"),
    entitled: { type: "boolean" },
    enabled: { type: "boolean" },
    allowOnce: lit(false),
  }),
};

const directions = {
  platform_to_native_company_work: {
    from: "platform",
    to: "native_client",
    forbidden_fields: ["work_relay", "principal", "actorPrincipal", "pairwise_subject", "installation_id"],
  },
  conformance_vector: {
    from: "contract_pack",
    to: "all_homes",
    forbidden_fields: ["work_relay", "privateKey"],
  },
};

const messages = {
  "company_capabilities.work.response": {
    direction: "platform_to_native_company_work",
    schema: obj({
      schemaVersion: lit(1),
      companies: {
        type: "object",
        required: {},
        optional: {},
        additional: ref("company_work_capability_entry"),
        additionalKeys: ref("uuid"),
      },
    }),
  },
  "company_capabilities.conflict.response": {
    direction: "platform_to_native_company_work",
    schema: obj({ error: lit("company_work_invites_header_conflict") }),
  },
  "vector.company_capabilities_f1_f4": {
    direction: "conformance_vector",
    schema: obj({
      profile: lit("atum.mobile-native-api.company-capabilities-f1-f4/1.7"),
      cases: {
        type: "array",
        min: 8,
        max: 32,
        items: obj({
          id: { type: "string", min: 1, max: 64, pattern: "[A-Za-z0-9._-]{1,64}" },
          companyWorkHeader: { anyOf: [{ type: "string", min: 1, max: 16 }, { type: "null" }] },
          companyInvitesHeader: { anyOf: [{ type: "string", min: 1, max: 16 }, { type: "null" }] },
          wireHeader: { anyOf: [{ type: "string", min: 1, max: 16 }, { type: "null" }] },
          flagEnabled: { type: "boolean" },
          memberships: { type: "object", required: {}, optional: {}, additional: true },
          outcome: { enum: ["legacy_unchanged", "company_work", "conflict_400"] },
          status: { type: "integer", min: 200, max: 599 },
          body: { anyOf: [{ type: "object", required: {}, optional: {}, additional: true }, { type: "null" }] },
          compactJsonSha256: { anyOf: [ref("sha256"), { type: "null" }] },
          byteIdenticalTo: { anyOf: [{ type: "string", min: 1, max: 64 }, { type: "null" }] },
        }),
      },
    }),
  },
};

const fixtureTable = {
  "fixtures/company-capabilities/f3-enabled-multi.accept.json": ["company_capabilities.work.response", f3WorkAlone.body],
  "fixtures/company-capabilities/f3-flag-off-empty.accept.json": ["company_capabilities.work.response", f3FlagOff.body],
  "fixtures/company-capabilities/f3-partial-lookup-failure.accept.json": ["company_capabilities.work.response", f3PartialFailure.body],
  "fixtures/company-capabilities/f3-allow-once-true.reject.json": [
    "company_capabilities.work.response",
    { schemaVersion: 1, companies: { [COMPANY_A]: { contract: "atum.company-work/1", entitled: true, enabled: true, allowOnce: true } } },
    "const",
  ],
  "fixtures/company-capabilities/f3-wrong-contract-version.reject.json": [
    "company_capabilities.work.response",
    { schemaVersion: 1, companies: { [COMPANY_A]: { contract: "atum.company-work/2", entitled: true, enabled: true, allowOnce: false } } },
    "const",
  ],
  "fixtures/company-capabilities/f3-leaked-work-relay.reject.json": [
    "company_capabilities.work.response",
    { schemaVersion: 1, companies: { [COMPANY_A]: { contract: "atum.company-work/1", entitled: true, enabled: true, allowOnce: false } }, work_relay: { contract: "atum.work-phone/1", entitled: true } },
    "forbidden_field",
  ],
  "fixtures/company-capabilities/f3-wrong-schema-version.reject.json": [
    "company_capabilities.work.response",
    { schemaVersion: 2, companies: {} },
    "const",
  ],
  "fixtures/company-capabilities/f4-header-conflict.accept.json": ["company_capabilities.conflict.response", { error: "company_work_invites_header_conflict" }],
  "fixtures/vectors/company-capabilities-f1-f4.vectors.json": ["vector.company_capabilities_f1_f4", f1F4Vector],
};

const outputs = new Map();
const fixtures = [];
for (const file of Object.keys(fixtureTable).sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)))) {
  const [message, body, violation] = fixtureTable[file];
  outputs.set(file, jsonBuf(body));
  fixtures.push({ file, message, expect: violation ? "reject" : "accept", ...(violation ? { violation } : {}) });
}

outputs.set(
  "README.md",
  Buffer.from(
    readText(new URL("readme-1.7.md", import.meta.url))
      .replace("{{BASE_PIN}}", basePin)
      .replace("{{COMPANY_WORK_PIN}}", companyWorkPin),
    "utf8",
  ),
);

const packFiles = ["contract.json", ...outputs.keys()].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));

const contract = {
  contract_id: "atum.mobile-native-api",
  version: "1.7",
  status: "frozen",
  pack_files: packFiles,
  base: {
    contract: "atum.mobile-native-api/1.6",
    path: "spec/mobile-native-api/v1.6",
    sha256: basePin,
    rule: "additive amendment: /1 through /1.6 remain byte-unchanged; adds Atum-Company-Work: 1 capability profile on GET /api/matrix/v1/company-capabilities and admits Company Work teammate routes under /api/matrix/v1/companies/{companyId}/work/**",
  },
  dependencies: [
    {
      contract: "atum.company-work/1",
      path: "spec/company-work/v1",
      sha256: companyWorkPin,
    },
  ],
  row: "REQ-SPACE-WORK-SPLIT-01 Phase 2 — Company Work Atum-Company-Work: 1 capability profile & teammate route admission",
  amendments: [
    {
      id: "company-work-capability-profile",
      change: "GET /api/matrix/v1/company-capabilities with header Atum-Company-Work: 1 returns standalone { schemaVersion: 1, companies: { <companyId>: { contract: 'atum.company-work/1', entitled, enabled, allowOnce: false } } }. Combining Atum-Company-Work with Atum-Company-Invites returns 400. Without Atum-Company-Work, legacy paths F-1 and F-2 execute unchanged with zero new lookups.",
    },
    {
      id: "company-work-teammate-route-admission",
      change: "Admits GET /work, PUT /work/settings, PATCH /work/host, DELETE /work/host, POST /work/host/abandon, POST /work/host/erase, POST /work/assertion, POST /work/tickets, GET /work/actions?thread= under /api/matrix/v1/companies/{companyId} (requiring x-atum-company-work-contract: 1) plus unauthenticated GET /api/work/company/jwks under unchanged MAS introspection, no-cookie, no-Origin, no-store, and server-derived principal rules.",
    },
    {
      id: "app-review-freeze-f1-f4",
      change: "Freezes F-1 through F-4 comparison vectors for comparison with the frozen v1.0.12 iOS profiles.",
    },
  ],
  directions,
  types,
  messages,
  invariants: [],
  state_machines: {},
  fixtures,
};

outputs.set("contract.json", jsonBuf(contract));

const digest = createHash("sha256");
for (const name of packFiles) {
  const pathBytes = Buffer.from(name, "utf8");
  const body = outputs.get(name);
  const pathLen = Buffer.alloc(4);
  const bodyLen = Buffer.alloc(8);
  pathLen.writeUInt32BE(pathBytes.length, 0);
  bodyLen.writeBigUInt64BE(BigInt(body.length), 0);
  digest.update(pathLen).update(pathBytes).update(bodyLen).update(body);
}
const pin = digest.digest("hex");
outputs.set("PINNED-SHA256", Buffer.from(`${pin}\n`, "utf8"));

const checking = process.argv.includes("--check");
for (const [name, body] of outputs) {
  const fileUrl = new URL(name, target);
  if (checking) {
    assert.deepEqual(readFileSync(fileUrl), body, `drift in spec/mobile-native-api/v1.7/${name}`);
  } else {
    mkdirSync(new URL("./", fileUrl), { recursive: true });
    writeFileSync(fileUrl, body);
  }
}

console.log(`OK mobile-native-api 1.7 pack ${checking ? "matches" : "written"} sha256=${pin} fixtures=${fixtures.length}`);
