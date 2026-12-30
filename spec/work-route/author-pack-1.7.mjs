#!/usr/bin/env node
// Author or --check the additive spec/work-route/v1.7 pack (RD-7 Work Phone Mac operations)
// after building @atum/protocol.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import * as workPhone from "../../packages/protocol/dist/esm/work-phone.js";

const require = createRequire(new URL("../../packages/protocol/package.json", import.meta.url));
const rootRequire = createRequire(new URL("../../package.json", import.meta.url));
const { z } = require("zod");
const Ajv2020 = rootRequire("ajv/dist/2020");

const base = new URL("v1.6/", import.meta.url);
const workPhonePack = new URL("../work-phone/v1/", import.meta.url);
const target = new URL("v1.7/", import.meta.url);
const read = (dir, name) => readFileSync(new URL(name, dir));
const json = (value) => Buffer.from(JSON.stringify(value, null, 2) + "\n", "utf8");

const basePin = read(base, "PINNED-SHA256").toString("utf8").trim();
const workPhonePin = read(workPhonePack, "PINNED-SHA256").toString("utf8").trim();
const contract = JSON.parse(read(base, "contract.json").toString("utf8"));

contract.version = "1.7";
contract.base = {
  contract: "atum.work-route/1.6",
  path: "spec/work-route/v1.6",
  sha256: basePin,
  rule: "additive; inherited fixtures byte-identical; adds six RD-7 Work Phone Mac operations",
};
contract.row += ". Amendment 1.7: RD-7 Work Phone Mac host statement, phone directory, and project classification operations";

const ref = (name) => ({ ref: name });
const lit = (value) => ({ const: value });
const obj = (required, optional = {}) => ({ type: "object", required, optional, additional: false });
const arr = (items, min, max, extra = {}) => ({ type: "array", items, min, max, ...extra });
const anyOf = (...variants) => ({ anyOf: variants });
const nullable = (schema) => anyOf(schema, { type: "null" });

const SAFE_MAX = 9007199254740991;
const INT0 = { type: "integer", min: 0, max: SAFE_MAX };
const INT1 = { type: "integer", min: 1, max: SAFE_MAX };

// Additive directions (leave all 15 inherited directions untouched)
contract.directions.mac_to_platform_work_phone = {
  forbidden_fields: [
    "workspacePath", "projectName", "threadContent", "transcript", "company_work",
    "*secret*", "*token*", "*bearer*", "*authorization*", "*cookie*", "*assertion*", "*password*",
  ],
};
contract.directions.mac_to_platform_work_phone_unsigned = {
  forbidden_fields: [
    "owner", "ownerPrincipal", "owner_principal", "classification", "basis", "generation",
    "workspacePath", "projectName", "threadContent", "transcript", "company_work",
    "*secret*", "*token*", "*bearer*", "*authorization*", "*cookie*", "*assertion*", "*password*",
  ],
};
contract.directions.platform_to_mac_work_phone = {
  forbidden_fields: [
    "privateKey", "workspacePath", "projectName", "company_work",
    "*secret*", "*token*", "*bearer*", "*authorization*", "*cookie*", "*assertion*", "*password*",
  ],
};

Object.assign(contract.types, {
  wp_sha256: { type: "string", min: 64, max: 64, pattern: "[0-9a-f]{64}" },
  wp_base64url: { type: "string", min: 1, max: 8192, pattern: "[A-Za-z0-9_-]+" },
  wp_key_id: { type: "string", min: 43, max: 43, pattern: "[A-Za-z0-9_-]{43}" },
  wp_p256_sig: { type: "string", min: 86, max: 86, pattern: "[A-Za-z0-9_-]{86}" },
  wp_rfc3339: { type: "string", min: 20, max: 27, pattern: "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]{1,6})?Z" },
  wp_https_origin: { type: "string", min: 10, max: 270, pattern: "https://[a-z0-9][a-z0-9.-]{0,251}[a-z0-9](:[0-9]{1,5})?" },
  wp_opaque_id: { type: "string", min: 1, max: 256, pattern: "[A-Za-z0-9:._-]{1,256}" },
  wp_display_name: { type: "string", min: 1, max: 64, pattern: "[^\\u0000-\\u001f\\u007f-\\u009f]{1,64}" },
  wp_pem: { type: "string", min: 64, max: 4096, pattern: "-----BEGIN PUBLIC KEY-----\\n[A-Za-z0-9+/=\\n]+\\n-----END PUBLIC KEY-----" },
  wp_purpose: { enum: ["read", "reply", "decide"] },
  wp_host_grant: obj({
    phoneId: ref("uuid"),
    phoneEpoch: INT1,
    purpose: ref("wp_purpose"),
    generation: INT1,
  }),
  wp_host_statement: obj({
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    routeEpoch: INT1,
    owner: ref("uuid"),
    environmentId: ref("uuid"),
    environmentKeyPem: ref("wp_pem"),
    endpoint: ref("wp_https_origin"),
    doorContract: lit("atum.work-phone/1"),
    managed: { type: "boolean" },
    grants: arr(ref("wp_host_grant"), 0, 24),
    classGen: INT0,
    issuedAt: INT0,
    expiresAt: INT0,
  }),
  wp_host_set_request: obj({
    statement: ref("wp_host_statement"),
    ttlMs: { type: "integer", min: 1, max: 900000 },
    signature: ref("wp_p256_sig"),
    environmentSig: ref("wp_base64url"),
  }),
  wp_host_set_response: obj({
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    routeEpoch: INT1,
    environmentId: ref("uuid"),
    expiresAt: INT0,
    recordedAt: INT0,
  }),
  wp_host_clear_request: obj({ deviceServiceId: ref("uuid") }),
  wp_host_clear_response: obj({ deviceServiceId: ref("uuid"), cleared: lit(true) }),
  wp_directory_entry: obj({
    phoneId: ref("uuid"),
    displayName: ref("wp_display_name"),
    identityKey: ref("wp_base64url"),
    identityKeyId: ref("wp_key_id"),
    approvalKey: ref("wp_base64url"),
    approvalKeyId: ref("wp_key_id"),
    epoch: INT1,
    state: lit("active"),
    registeredAt: ref("wp_rfc3339"),
  }),
  wp_directory_read_request: obj({}),
  wp_directory_read_response: obj({ phones: arr(ref("wp_directory_entry"), 0, 8) }),
  wp_project_attestation: obj({
    deviceServiceId: ref("uuid"),
    enrollmentEpoch: INT1,
    owner: ref("uuid"),
    environmentId: ref("uuid"),
    projectId: ref("wp_opaque_id"),
    workspaceDigest: ref("wp_sha256"),
    managed: { type: "boolean" },
    attestation: lit("owner_personal"),
    attestedAt: INT0,
  }),
  wp_project_classify_request: obj({
    attestation: ref("wp_project_attestation"),
    signature: ref("wp_p256_sig"),
  }),
  wp_project_classification_record: anyOf(
    obj({
      deviceServiceId: ref("uuid"),
      environmentId: ref("uuid"),
      projectId: ref("wp_opaque_id"),
      workspaceDigest: ref("wp_sha256"),
      classification: lit("restricted"),
      basis: { enum: ["company_host", "managed_mac"] },
      generation: INT1,
      attestedAt: nullable(ref("wp_rfc3339")),
      updatedAt: ref("wp_rfc3339"),
    }),
    obj({
      deviceServiceId: ref("uuid"),
      environmentId: ref("uuid"),
      projectId: ref("wp_opaque_id"),
      workspaceDigest: ref("wp_sha256"),
      classification: lit("company"),
      basis: lit("company_claim"),
      generation: INT1,
      attestedAt: nullable(ref("wp_rfc3339")),
      updatedAt: ref("wp_rfc3339"),
    }),
    obj({
      deviceServiceId: ref("uuid"),
      environmentId: ref("uuid"),
      projectId: ref("wp_opaque_id"),
      workspaceDigest: ref("wp_sha256"),
      classification: lit("personal"),
      basis: lit("owner_attested"),
      generation: INT1,
      attestedAt: ref("wp_rfc3339"),
      updatedAt: ref("wp_rfc3339"),
    }),
  ),
  wp_project_classify_response: obj({ record: ref("wp_project_classification_record") }),
  wp_project_classification_clear_request: obj({
    deviceServiceId: ref("uuid"),
    environmentId: ref("uuid"),
    projectId: ref("wp_opaque_id"),
  }),
  wp_project_classification_clear_response: obj({
    deviceServiceId: ref("uuid"),
    environmentId: ref("uuid"),
    projectId: ref("wp_opaque_id"),
    cleared: lit(true),
    generation: INT1,
  }),
  wp_project_classifications_read_request: obj(
    { deviceServiceId: ref("uuid") },
    { environmentId: ref("uuid") },
  ),
  wp_project_classifications_read_response: obj({
    deviceServiceId: ref("uuid"),
    generation: INT0,
    records: arr(ref("wp_project_classification_record"), 0, 512),
  }),
});

const newMessages = {
  "phone_host_set.request": ["mac_to_platform_work_phone", "wp_host_set_request"],
  "phone_host_set.response": ["platform_to_mac_work_phone", "wp_host_set_response"],
  "phone_host_clear.request": ["mac_to_platform_work_phone_unsigned", "wp_host_clear_request"],
  "phone_host_clear.response": ["platform_to_mac_work_phone", "wp_host_clear_response"],
  "phone_directory_read.request": ["mac_to_platform_work_phone_unsigned", "wp_directory_read_request"],
  "phone_directory_read.response": ["platform_to_mac_work_phone", "wp_directory_read_response"],
  "project_classify.request": ["mac_to_platform_work_phone", "wp_project_classify_request"],
  "project_classify.response": ["platform_to_mac_work_phone", "wp_project_classify_response"],
  "project_classification_clear.request": ["mac_to_platform_work_phone_unsigned", "wp_project_classification_clear_request"],
  "project_classification_clear.response": ["platform_to_mac_work_phone", "wp_project_classification_clear_response"],
  "project_classifications_read.request": ["mac_to_platform_work_phone_unsigned", "wp_project_classifications_read_request"],
  "project_classifications_read.response": ["platform_to_mac_work_phone", "wp_project_classifications_read_response"],
};
for (const [name, [direction, typeName]] of Object.entries(newMessages)) {
  contract.messages["work.1.7." + name] = { direction, schema: ref(typeName) };
}

contract.invariants.push(
  { id: "wp_host_statement_lifetime_bounds", message: "work.1.7.phone_host_set.request", op: "difference_bounds", left: "statement.expiresAt", right: "statement.issuedAt", min: 1, max: 900000, required: true },
  { id: "wp_host_statement_ttl_matches", message: "work.1.7.phone_host_set.request", op: "eq", left: "statement.expiresAt", right: ["statement.issuedAt", "ttlMs"], offset: 0, required: true },
);

contract.semantic_rules.push(
  { id: "work_phone_mac_operations", rule: "Adds six owner-bearer device-services operations (work_phone_host_set, work_phone_host_clear, work_phone_directory_read, work_project_classify, work_project_classification_clear, work_project_classifications_read). Existing /1 through /1.6 operations and fixtures remain byte-identical." },
  { id: "work_phone_classification_precedence", rule: "Platform evaluates C1 company_host (restricted) > C2 managed_mac (restricted) > C3 company_claim (company) > C4 owner_attested (personal); workspaceDigest is HMAC-SHA256 so raw paths and project names never reach Platform." },
);

// Pull verified signed payloads straight from spec/work-phone/v1 vectors so both packs share exact bytes!
const sigVectors = JSON.parse(read(workPhonePack, "fixtures/vectors/signatures.vectors.json").toString("utf8"));
const hostStmtCase = sigVectors.cases.find((c) => c.id === "host-statement");
const projAttCase = sigVectors.cases.find((c) => c.id === "project-attestation");
assert.ok(hostStmtCase && projAttCase, "work-phone v1 signature vectors must exist");

const MAC_ID = hostStmtCase.payload.deviceServiceId;
const ENV_ID = hostStmtCase.payload.environmentId;
const PHONE_ID = hostStmtCase.payload.grants[0].phoneId;
const WORKSPACE_DIGEST = projAttCase.payload.workspaceDigest;

const hostSetReq = {
  statement: hostStmtCase.payload,
  ttlMs: hostStmtCase.payload.expiresAt - hostStmtCase.payload.issuedAt,
  signature: hostStmtCase.sig,
  environmentSig: hostStmtCase.environmentSig,
};
const hostSetRes = {
  deviceServiceId: MAC_ID,
  enrollmentEpoch: 3,
  routeEpoch: 7,
  environmentId: ENV_ID,
  expiresAt: hostStmtCase.payload.expiresAt,
  recordedAt: 1797140001000,
};
const dirEntry = {
  phoneId: PHONE_ID,
  displayName: "Minh iPhone 16 Pro",
  identityKey: sigVectors.publicKeys.phoneIdentity.spkiB64u,
  identityKeyId: sigVectors.publicKeys.phoneIdentity.kid,
  approvalKey: sigVectors.publicKeys.phoneApproval.spkiB64u,
  approvalKeyId: sigVectors.publicKeys.phoneApproval.kid,
  epoch: 1,
  state: "active",
  registeredAt: "2026-12-13T08:00:00Z",
};
const projClassifyReq = {
  attestation: projAttCase.payload,
  signature: projAttCase.sig,
};
const recordPersonal = {
  deviceServiceId: MAC_ID,
  environmentId: ENV_ID,
  projectId: "proj_personal_01",
  workspaceDigest: WORKSPACE_DIGEST,
  classification: "personal",
  basis: "owner_attested",
  generation: 12,
  attestedAt: "2026-12-13T08:00:00Z",
  updatedAt: "2026-12-13T08:00:01Z",
};
const recordCompanyHost = {
  ...recordPersonal,
  classification: "restricted",
  basis: "company_host",
  generation: 13,
  attestedAt: null,
};
const recordManagedMac = {
  ...recordPersonal,
  classification: "restricted",
  basis: "managed_mac",
  generation: 14,
  attestedAt: null,
};
const recordCompanyClaim = {
  ...recordPersonal,
  classification: "company",
  basis: "company_claim",
  generation: 15,
  attestedAt: null,
};

const fixtures17 = {
  "host-set.request.accept": ["phone_host_set.request", hostSetReq],
  "host-set-lifetime-zero.request.reject": ["phone_host_set.request", { ...hostSetReq, ttlMs: 300000, statement: { ...hostSetReq.statement, expiresAt: hostSetReq.statement.issuedAt } }, "invariant"],
  "host-set-lifetime-negative.request.reject": ["phone_host_set.request", { ...hostSetReq, ttlMs: 300000, statement: { ...hostSetReq.statement, expiresAt: hostSetReq.statement.issuedAt - 1 } }, "invariant"],
  "host-set-lifetime-overlong.request.reject": ["phone_host_set.request", { ...hostSetReq, ttlMs: 300000, statement: { ...hostSetReq.statement, expiresAt: hostSetReq.statement.issuedAt + 900001 } }, "invariant"],
  "host-set-overlong-ttl.request.reject": ["phone_host_set.request", { ...hostSetReq, ttlMs: 900001, statement: { ...hostSetReq.statement, expiresAt: hostSetReq.statement.issuedAt + 900001 } }, "invariant"],
  "host-set-exp-not-after-iat.request.reject": ["phone_host_set.request", { ...hostSetReq, ttlMs: 0, statement: { ...hostSetReq.statement, expiresAt: hostSetReq.statement.issuedAt - 1 } }, "invariant"],
  "host-set-wrong-contract.request.reject": ["phone_host_set.request", { ...hostSetReq, statement: { ...hostSetReq.statement, doorContract: "atum.work-phone/2" } }, "const"],
  "host-set-forbidden-path.request.reject": ["phone_host_set.request", { ...hostSetReq, workspacePath: "/Users/owner/secret" }, "forbidden_field"],
  "host-set.response.accept": ["phone_host_set.response", hostSetRes],
  "host-clear.request.accept": ["phone_host_clear.request", { deviceServiceId: MAC_ID }],
  "host-clear-forbidden-owner.request.reject": ["phone_host_clear.request", { deviceServiceId: MAC_ID, owner: hostStmtCase.payload.owner }, "forbidden_field"],
  "host-clear.response.accept": ["phone_host_clear.response", { deviceServiceId: MAC_ID, cleared: true }],
  "directory-read.request.accept": ["phone_directory_read.request", {}],
  "directory-read-forbidden-owner.request.reject": ["phone_directory_read.request", { owner: hostStmtCase.payload.owner }, "forbidden_field"],
  "directory-read.response.accept": ["phone_directory_read.response", { phones: [dirEntry] }],
  "project-classify.request.accept": ["project_classify.request", projClassifyReq],
  "project-classify-wrong-attestation.request.reject": ["project_classify.request", { ...projClassifyReq, attestation: { ...projClassifyReq.attestation, attestation: "company" } }, "const"],
  "project-classify-forbidden-path.request.reject": ["project_classify.request", { ...projClassifyReq, workspacePath: "/Users/owner/Projects/personal-app" }, "forbidden_field"],
  "project-classify-personal.response.accept": ["project_classify.response", { record: recordPersonal }],
  "project-classify-c1-company-host.response.accept": ["project_classify.response", { record: recordCompanyHost }],
  "project-classify-c2-managed-mac.response.accept": ["project_classify.response", { record: recordManagedMac }],
  "project-classify-c3-company-claim.response.accept": ["project_classify.response", { record: recordCompanyClaim }],
  "project-classify-basis-mismatch.response.reject": ["project_classify.response", { record: { ...recordPersonal, basis: "company_host", classification: "personal" } }, "variant"],
  "project-classification-clear.request.accept": ["project_classification_clear.request", { deviceServiceId: MAC_ID, environmentId: ENV_ID, projectId: "proj_personal_01" }],
  "project-classification-clear.response.accept": ["project_classification_clear.response", { deviceServiceId: MAC_ID, environmentId: ENV_ID, projectId: "proj_personal_01", cleared: true, generation: 16 }],
  "project-classifications-read.request.accept": ["project_classifications_read.request", { deviceServiceId: MAC_ID, environmentId: ENV_ID }],
  "project-classifications-read.response.accept": ["project_classifications_read.response", { deviceServiceId: MAC_ID, generation: 15, records: [recordPersonal, recordCompanyClaim] }],
};

const outputs = new Map();
for (const file of contract.pack_files) {
  if (!["contract.json", "README.md", "schemas.json"].includes(file)) {
    outputs.set(file, read(base, file));
  }
}
for (const [name, [message, value, violation]] of Object.entries(fixtures17)) {
  const file = `fixtures/1.7/${name}.json`;
  outputs.set(file, json(value));
  contract.fixtures.push({
    file,
    message: "work.1.7." + message,
    expect: violation ? "reject" : "accept",
    ...(violation ? { violation } : {}),
  });
}
contract.fixtures.sort((a, b) => (a.file < b.file ? -1 : a.file > b.file ? 1 : 0));

outputs.set(
  "README.md",
  Buffer.from(
    read(new URL("./", import.meta.url), "readme-1.7.md")
      .toString("utf8")
      .replace("{{BASE_PIN}}", basePin)
      .replace("{{WORK_PHONE_PIN}}", workPhonePin),
    "utf8",
  ),
);

const schemas = JSON.parse(read(base, "schemas.json").toString("utf8"));
const workPhone17Schemas = [
  "WorkPhoneHostStatementSchema",
  "WorkPhoneHostSetRequestSchema",
  "WorkPhoneHostSetResponseSchema",
  "WorkPhoneHostClearRequestSchema",
  "WorkPhoneHostClearResponseSchema",
  "WorkPhoneDirectoryReadRequestSchema",
  "WorkPhoneDirectoryReadResponseSchema",
  "WorkPhoneProjectClassifyRequestSchema",
  "WorkPhoneProjectClassifyResponseSchema",
  "WorkPhoneProjectClassificationClearRequestSchema",
  "WorkPhoneProjectClassificationClearResponseSchema",
  "WorkPhoneProjectClassificationsReadRequestSchema",
  "WorkPhoneProjectClassificationsReadResponseSchema",
];
for (const name of workPhone17Schemas) {
  assert.ok(workPhone[name], `missing @atum/protocol schema ${name}`);
  schemas[name] = z.toJSONSchema(workPhone[name]);
}
// Embed declarative cross-field timestamp invariants directly in the published JSON Schema 2020-12
// so Ajv 2020 enforces signed HostStatement lifetime independent of wrapper ttlMs.
schemas.WorkPhoneHostStatementSchema["x-atum-invariants"] = [
  { id: "wp_host_statement_lifetime_bounds", op: "difference_bounds", left: "expiresAt", right: "issuedAt", min: 1, max: 900000 },
];
schemas.WorkPhoneHostSetRequestSchema["x-atum-invariants"] = [
  { id: "wp_host_statement_lifetime_bounds", op: "difference_bounds", left: "statement.expiresAt", right: "statement.issuedAt", min: 1, max: 900000 },
  { id: "wp_host_statement_ttl_matches", op: "eq_sum", left: "statement.expiresAt", right: ["statement.issuedAt", "ttlMs"], offset: 0 },
];
outputs.set("schemas.json", json(schemas));

// Verify EVERY 1.7 fixture against the published JSON Schema 2020-12 using Ajv 2020 with x-atum-invariants!
const ajv = new Ajv2020({ strict: false, allErrors: true });
ajv.addKeyword({
  keyword: "x-atum-invariants",
  validate: workPhone.evaluateWorkPhoneSchemaInvariants,
});
const messageToJsonSchema = {
  "phone_host_set.request": "WorkPhoneHostSetRequestSchema",
  "phone_host_set.response": "WorkPhoneHostSetResponseSchema",
  "phone_host_clear.request": "WorkPhoneHostClearRequestSchema",
  "phone_host_clear.response": "WorkPhoneHostClearResponseSchema",
  "phone_directory_read.request": "WorkPhoneDirectoryReadRequestSchema",
  "phone_directory_read.response": "WorkPhoneDirectoryReadResponseSchema",
  "project_classify.request": "WorkPhoneProjectClassifyRequestSchema",
  "project_classify.response": "WorkPhoneProjectClassifyResponseSchema",
  "project_classification_clear.request": "WorkPhoneProjectClassificationClearRequestSchema",
  "project_classification_clear.response": "WorkPhoneProjectClassificationClearResponseSchema",
  "project_classifications_read.request": "WorkPhoneProjectClassificationsReadRequestSchema",
  "project_classifications_read.response": "WorkPhoneProjectClassificationsReadResponseSchema",
};
const ajvValidators = Object.fromEntries(
  Object.entries(messageToJsonSchema).map(([msg, schemaName]) => [msg, ajv.compile(schemas[schemaName])]),
);
for (const [name, [message, value, violation]] of Object.entries(fixtures17)) {
  const valid = ajvValidators[message](value);
  assert.equal(Boolean(valid), !violation, `Ajv 2020 mismatch for fixtures/1.7/${name}.json (${message})`);
}

contract.pack_files = ["contract.json", ...outputs.keys()].sort((a, b) =>
  Buffer.compare(Buffer.from(a), Buffer.from(b)),
);
outputs.set("contract.json", json(contract));

const digest = createHash("sha256");
for (const name of contract.pack_files) {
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
  if (checking) {
    assert.deepEqual(read(target, name), body, name);
  } else {
    const file = new URL(name, target);
    mkdirSync(new URL("./", file), { recursive: true });
    writeFileSync(file, body);
  }
}

console.log(`OK work-route 1.7 pack ${checking ? "matches" : "written"} sha256=${pin} added_fixtures=${Object.keys(fixtures17).length} total_fixtures=${contract.fixtures.length}`);
