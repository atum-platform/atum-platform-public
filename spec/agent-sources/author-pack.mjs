#!/usr/bin/env node
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const family = dirname(fileURLToPath(import.meta.url));
const root = join(family, "v1");
const fixturesRoot = join(root, "fixtures");
mkdirSync(fixturesRoot, { recursive: true });

const writeJson = (relative, body) => {
  const path = join(root, relative);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, `${JSON.stringify(body, null, 2)}\n`);
};

const uuid = { type: "string", pattern: "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" };
const sha256 = { type: "string", min: 64, max: 64, pattern: "[0-9a-f]{64}" };
const positive = { type: "integer", min: 1, max: 9007199254740991 };
const timestamp = { type: "integer", min: 0, max: 9007199254740991 };
const sourceId = {
  type: "string", min: 1, max: 160, pattern: "[a-z0-9][a-z0-9._:-]*",
  notValues: ["__proto__", "constructor", "prototype"],
};
const reference = { type: "string", min: 1, max: 256, pattern: "[A-Za-z0-9][A-Za-z0-9._:/-]*" };
const operationRef = { ...reference };
const tag = { type: "string", min: 1, max: 64, pattern: "[a-z0-9][a-z0-9._:-]*" };
const tags = { type: "array", items: { ref: "tag" }, min: 0, max: 16, unique: true };
const cursor = { type: "string", min: 1, max: 2048, pattern: "[ -~]+" };
const binding = {
  type: "object",
  required: {
    connectionRef: { ref: "reference" },
    scopeRef: { ref: "reference" },
    descriptorRevision: { ref: "positive" },
    authorityRevision: { ref: "positive" },
  },
  optional: {},
  additional: false,
};
const readCapability = {
  type: "object",
  required: { operationRef: { ref: "operation_ref" }, backgroundSafe: { type: "boolean" } },
  optional: {},
  additional: false,
};
const scanRecipe = {
  type: "object",
  required: {
    operationRef: { ref: "operation_ref" },
    cursorSemantics: { type: "string", min: 1, max: 64, pattern: "[a-z0-9][a-z0-9._:-]*" },
  },
  optional: {},
  additional: false,
};
const descriptor = {
  type: "object",
  required: {
    id: { ref: "source_id" },
    kind: { type: "string", min: 1, max: 160, pattern: "[a-z0-9][a-z0-9._:-]*" },
    connectionRef: { ref: "reference" },
    optOutGate: { anyOf: [{ type: "null" }, { type: "string", min: 1, max: 64, pattern: "[a-z][a-z0-9_]*" }] },
    revision: { ref: "positive" },
    scopeRef: { ref: "reference" },
    readCapabilities: { type: "array", items: { ref: "read_capability" }, min: 1, max: 32, unique: true },
    scan: { anyOf: [{ type: "null" }, { ref: "scan_recipe" }] },
    provenanceTags: { ref: "tags" },
    policyTags: { ref: "tags" },
  },
  optional: {},
  additional: false,
};
const descriptors = {
  type: "array", items: { ref: "descriptor" }, min: 0, max: 64, maxEncodedBytes: 65536,
};
const cursors = {
  type: "object", required: {}, optional: {}, additional: { ref: "cursor" },
  additionalKeys: { ref: "source_id" }, maxProperties: 64, maxEncodedBytes: 65536,
};
const evidence = {
  type: "object",
  required: {
    profile: { const: "atum.followup-sweep-evidence/2" },
    evidenceId: { type: "string", min: 6, max: 256, pattern: "src:[A-Za-z0-9_-]+" },
    sourceId: { ref: "source_id" },
    observedAt: { ref: "timestamp" },
    objectRef: { type: "string", min: 1, max: 512, pattern: "[ -~]+" },
    anchor: { type: "string", min: 1, max: 512, pattern: "[ -~]+" },
    dueAt: { anyOf: [{ type: "null" }, { ref: "timestamp" }] },
    content: { type: "string", min: 1, max: 8000 },
    provenanceTags: { ref: "tags" },
    policyTags: { ref: "tags" },
  },
  optional: {},
  additional: false,
};
const readCommon = {
  profile: { const: "atum.agent-sources/1" },
  requestId: { ref: "uuid" },
  sourceId: { ref: "source_id" },
  binding: { ref: "binding" },
};
const emptyEvidence = { type: "array", items: { ref: "evidence" }, min: 0, max: 0 };

const contract = {
  contract_id: "atum.agent-sources",
  version: 1,
  status: "frozen",
  protocol_release: "0.7.56",
  row: "Owner 2026-10-29: private, default-on agent source descriptors compose with existing live grants; unknown IDs and kinds remain valid",
  parameters: {
    maximum_sources: 64,
    maximum_source_id_characters: 160,
    maximum_cursor_bytes: 2048,
    maximum_cursor_map_bytes: 65536,
    maximum_descriptor_bytes: 65536,
    maximum_tags_per_list: 16,
    maximum_tag_bytes: 64,
    maximum_complete_route_bytes: 262144,
  },
  types: {
    uuid, sha256, positive, timestamp,
    source_id: sourceId,
    reference,
    operation_ref: operationRef,
    tag,
    tags,
    cursor,
    cursors,
    binding,
    read_capability: readCapability,
    scan_recipe: scanRecipe,
    descriptor,
    descriptors,
    registration: {
      type: "object",
      required: {
        profile: { const: "atum.agent-sources/1" },
        integrationRef: { ref: "reference" },
        integrationRevision: { ref: "positive" },
        sources: { ref: "descriptors" },
      },
      optional: {}, additional: false, maxEncodedBytes: 262144,
    },
    access_entry: {
      anyOf: [
        {
          type: "object",
          required: {
            descriptor: { ref: "descriptor" }, availability: { const: "available" },
            backgroundEligibility: { enum: ["eligible", "no_scan_recipe", "operation_not_background_safe", "operation_unresolved", "policy_unsupported"] },
            binding: { ref: "binding" },
          }, optional: {}, additional: false,
        },
        {
          type: "object",
          required: {
            descriptor: { ref: "descriptor" }, availability: { enum: ["not_configured", "not_authorized", "unavailable"] },
            backgroundEligibility: { enum: ["no_scan_recipe", "operation_not_background_safe", "operation_unresolved", "policy_unsupported"] },
            binding: { type: "null" },
          }, optional: {}, additional: false,
        },
      ],
    },
    access_snapshot: {
      type: "object",
      required: {
        profile: { const: "atum.agent-sources/1" }, snapshotRevision: { ref: "positive" },
        snapshotDigest: { ref: "sha256" }, generatedAt: { ref: "timestamp" },
        sources: { type: "array", items: { ref: "access_entry" }, min: 0, max: 64, maxEncodedBytes: 65536 },
      }, optional: {}, additional: false, maxEncodedBytes: 262144,
    },
    read_request: {
      type: "object",
      required: {
        profile: { const: "atum.agent-sources/1" }, requestId: { ref: "uuid" },
        sourceId: { ref: "source_id" }, operationRef: { ref: "operation_ref" },
        mode: { enum: ["interactive", "background"] }, binding: { ref: "binding" },
      }, optional: { cursor: { ref: "cursor" } }, additional: false, maxEncodedBytes: 262144,
    },
    evidence,
    read_result: {
      anyOf: [
        { type: "object", required: { ...readCommon, status: { const: "ok" }, evidence: { type: "array", items: { ref: "evidence" }, min: 0, max: 64, unique: true } }, optional: { cursor: { ref: "cursor" } }, additional: false, maxEncodedBytes: 262144 },
        { type: "object", required: { ...readCommon, status: { const: "partial" }, evidence: { type: "array", items: { ref: "evidence" }, min: 1, max: 64, unique: true } }, optional: { cursor: { ref: "cursor" } }, additional: false, maxEncodedBytes: 262144 },
        { type: "object", required: { ...readCommon, status: { enum: ["not_configured", "not_authorized", "unavailable", "failed", "budget_skipped"] }, evidence: emptyEvidence }, optional: {}, additional: false, maxEncodedBytes: 262144 },
        { type: "object", required: { ...readCommon, status: { const: "policy_unsupported" }, evidence: emptyEvidence, unsupportedPolicyTags: { type: "array", items: { ref: "tag" }, min: 1, max: 16, unique: true } }, optional: {}, additional: false, maxEncodedBytes: 262144 },
      ],
    },
    cursor_binding_decision: {
      type: "object",
      required: {
        profile: { const: "atum.agent-sources/1" }, sourceId: { ref: "source_id" },
        storedCursor: { ref: "cursor" }, storedBinding: { ref: "binding" },
        currentBinding: { ref: "binding" }, decision: { enum: ["reuse", "reset"] },
      }, optional: {}, additional: false,
    },
    tagged_derivation: {
      type: "object",
      required: {
        profile: { const: "atum.followup-sweep-evidence/2" },
        evidenceIds: { type: "array", items: { type: "string", min: 6, max: 256, pattern: "src:[A-Za-z0-9_-]+" }, min: 1, max: 64, unique: true },
        sourceIds: { type: "array", items: { ref: "source_id" }, min: 1, max: 64, unique: true },
        provenanceTags: { ref: "tags" }, policyTags: { ref: "tags" },
      }, optional: {}, additional: false,
    },
  },
  directions: {
    integration_to_host: { forbidden_fields: ["*credential*", "*password*", "*secret*", "*token*"] },
    host_to_runtime: { forbidden_fields: ["*credential*", "*password*", "*secret*", "*token*"] },
    provider_to_host: { forbidden_fields: ["*credential*", "*password*", "*secret*", "*token*"] },
    host_internal: { forbidden_fields: ["*credential*", "*password*", "*secret*", "*token*"] },
  },
  messages: {
    "integration.registration": { direction: "integration_to_host", schema: { ref: "registration" } },
    "access.snapshot": { direction: "host_to_runtime", schema: { ref: "access_snapshot" } },
    "read.request": { direction: "host_internal", schema: { ref: "read_request" } },
    "read.result": { direction: "provider_to_host", schema: { ref: "read_result" } },
    "cursor.map": { direction: "host_internal", schema: { ref: "cursors" } },
    "cursor.binding-decision": { direction: "host_internal", schema: { ref: "cursor_binding_decision" } },
    "derived.output": { direction: "host_internal", schema: { ref: "tagged_derivation" } },
  },
  invariants: [
    { id: "registration.sources_sorted_unique", message: "integration.registration", op: "sorted_unique", left: "sources", element: "id", required: true },
    { id: "access.sources_sorted_unique", message: "access.snapshot", op: "sorted_unique", left: "sources", element: "descriptor.id", required: true },
    { id: "read.evidence_same_source", message: "read.result", op: "all_same", left: "evidence", element: "sourceId", right: "sourceId" },
    { id: "derived.evidence_sorted_unique", message: "derived.output", op: "sorted_unique", left: "evidenceIds", required: true },
    { id: "derived.sources_sorted_unique", message: "derived.output", op: "sorted_unique", left: "sourceIds", required: true },
  ],
  state_machines: {},
};

const bindingFixture = {
  connectionRef: "matrix_connection_owner_01", scopeRef: "room_unknown_app_01",
  descriptorRevision: 7, authorityRevision: 19,
};
const knownDescriptor = {
  id: "google_drive", kind: "google.drive", connectionRef: "google_connection_owner_01",
  optOutGate: "google", revision: 3, scopeRef: "google_account_01",
  readCapabilities: [{ operationRef: "google.search_drive", backgroundSafe: true }],
  scan: { operationRef: "google.search_drive", cursorSemantics: "opaque-v1" },
  provenanceTags: ["google-derived"], policyTags: ["google-limited-use-v1", "owner-only"],
};
const unknownDescriptor = {
  id: "app:550e8400-e29b-41d4-a716-446655440000:chat", kind: "matrix.bot-room",
  connectionRef: bindingFixture.connectionRef, optOutGate: "team_spaces", revision: 7,
  scopeRef: bindingFixture.scopeRef,
  readCapabilities: [{ operationRef: "matrix.read_scoped_room", backgroundSafe: true }],
  scan: { operationRef: "matrix.read_scoped_room", cursorSemantics: "opaque-v1" },
  provenanceTags: ["app-declared", "matrix-derived"], policyTags: ["owner-only"],
};
const evidenceFixture = {
  profile: "atum.followup-sweep-evidence/2", evidenceId: "src:dW5rbm93bi1yb29tLWV2ZW50LTE",
  sourceId: unknownDescriptor.id, observedAt: 1793242800000, objectRef: "event_01", anchor: "event_01",
  dueAt: null, content: "An owner-visible event from an integration unknown to product code.",
  provenanceTags: unknownDescriptor.provenanceTags, policyTags: unknownDescriptor.policyTags,
};

const fixtures = new Map();
const add = (name, message, expect, body, violation) => {
  const file = `fixtures/${name}.json`;
  fixtures.set(file, body);
  contract.fixtures ??= [];
  contract.fixtures.push({ file, message, expect, ...(violation ? { violation } : {}) });
};

add("registration-known", "integration.registration", "accept", {
  profile: "atum.agent-sources/1", integrationRef: "builtin.google", integrationRevision: 3, sources: [knownDescriptor],
});
add("registration-unknown-source-kind", "integration.registration", "accept", {
  profile: "atum.agent-sources/1", integrationRef: "app.unknown_fixture", integrationRevision: 7, sources: [unknownDescriptor],
});
add("registration-duplicate-source", "integration.registration", "reject", {
  profile: "atum.agent-sources/1", integrationRef: "app.duplicate_fixture", integrationRevision: 7,
  sources: [unknownDescriptor, { ...unknownDescriptor, revision: 8 }],
}, "invariant");
add("registration-secret-rejected", "integration.registration", "reject", {
  profile: "atum.agent-sources/1", integrationRef: "app.secret_fixture", integrationRevision: 1,
  sources: [knownDescriptor], accessToken: "must-not-cross-the-contract",
}, "forbidden_field");

const smallDescriptor = (index) => ({
  id: `source.${String(index).padStart(2, "0")}`, kind: "fixture.source", connectionRef: `connection_${index}`,
  optOutGate: null, revision: 1, scopeRef: `scope_${index}`,
  readCapabilities: [{ operationRef: "fixture.read", backgroundSafe: true }],
  scan: { operationRef: "fixture.read", cursorSemantics: "opaque-v1" }, provenanceTags: [], policyTags: [],
});
add("registration-64-sources", "integration.registration", "accept", {
  profile: "atum.agent-sources/1", integrationRef: "fixture.max_sources", integrationRevision: 1,
  sources: Array.from({ length: 64 }, (_, index) => smallDescriptor(index)),
});
add("registration-65-sources-rejected", "integration.registration", "reject", {
  profile: "atum.agent-sources/1", integrationRef: "fixture.too_many_sources", integrationRevision: 1,
  sources: Array.from({ length: 65 }, (_, index) => smallDescriptor(index)),
}, "bound");

const longToken = (prefix, length) => `${prefix}${"x".repeat(length - prefix.length)}`;
const longTags = Array.from({ length: 16 }, (_, index) => `${String(index).padStart(2, "0")}-${"t".repeat(61)}`);
add("registration-descriptors-oversize-rejected", "integration.registration", "reject", {
  profile: "atum.agent-sources/1", integrationRef: "fixture.oversize_descriptors", integrationRevision: 1,
  sources: Array.from({ length: 64 }, (_, index) => ({
    id: `oversize.${String(index).padStart(2, "0")}`, kind: "fixture.oversize",
    connectionRef: longToken("conn", 256), optOutGate: null, revision: 1,
    scopeRef: longToken("scope", 256),
    readCapabilities: [{ operationRef: longToken("operation", 256), backgroundSafe: true }],
    scan: { operationRef: longToken("operation", 256), cursorSemantics: "opaque-v1" },
    provenanceTags: longTags, policyTags: longTags,
  })),
}, "bound");

add("access-snapshot", "access.snapshot", "accept", {
  profile: "atum.agent-sources/1", snapshotRevision: 21, snapshotDigest: "1".repeat(64), generatedAt: 1793242800000,
  sources: [
    { descriptor: unknownDescriptor, availability: "available", backgroundEligibility: "eligible", binding: bindingFixture },
    { descriptor: knownDescriptor, availability: "not_authorized", backgroundEligibility: "operation_unresolved", binding: null },
  ],
});
add("read-request-unknown", "read.request", "accept", {
  profile: "atum.agent-sources/1", requestId: "10000000-0000-4000-8000-000000000001",
  sourceId: unknownDescriptor.id, operationRef: "matrix.read_scoped_room", mode: "background",
  binding: bindingFixture, cursor: "opaque:room:event_00",
});
add("read-result-unknown-ok", "read.result", "accept", {
  profile: "atum.agent-sources/1", requestId: "10000000-0000-4000-8000-000000000001",
  sourceId: unknownDescriptor.id, binding: bindingFixture, status: "ok",
  evidence: [evidenceFixture], cursor: "opaque:room:event_01",
});
add("read-result-empty-success", "read.result", "accept", {
  profile: "atum.agent-sources/1", requestId: "10000000-0000-4000-8000-000000000002",
  sourceId: unknownDescriptor.id, binding: bindingFixture, status: "ok", evidence: [], cursor: "opaque:room:event_02",
});
add("read-result-partial", "read.result", "accept", {
  profile: "atum.agent-sources/1", requestId: "10000000-0000-4000-8000-000000000003",
  sourceId: unknownDescriptor.id, binding: bindingFixture, status: "partial", evidence: [evidenceFixture],
});
add("read-result-failed", "read.result", "accept", {
  profile: "atum.agent-sources/1", requestId: "10000000-0000-4000-8000-000000000004",
  sourceId: unknownDescriptor.id, binding: bindingFixture, status: "failed", evidence: [],
});
add("read-result-policy-unsupported", "read.result", "accept", {
  profile: "atum.agent-sources/1", requestId: "10000000-0000-4000-8000-000000000005",
  sourceId: unknownDescriptor.id, binding: bindingFixture, status: "policy_unsupported", evidence: [],
  unsupportedPolicyTags: ["future-mandatory-policy-v9"],
});
add("cursor-binding-reset", "cursor.binding-decision", "accept", {
  profile: "atum.agent-sources/1", sourceId: unknownDescriptor.id, storedCursor: "opaque:old-account",
  storedBinding: bindingFixture, currentBinding: { ...bindingFixture, scopeRef: "room_unknown_app_02", authorityRevision: 20 },
  decision: "reset",
});
add("derived-output-tags", "derived.output", "accept", {
  profile: "atum.followup-sweep-evidence/2", evidenceIds: [evidenceFixture.evidenceId], sourceIds: [unknownDescriptor.id],
  provenanceTags: ["app-declared", "google-derived", "matrix-derived"],
  policyTags: ["google-limited-use-v1", "owner-only"],
});

add("cursor-map-64", "cursor.map", "accept",
  Object.fromEntries(Array.from({ length: 64 }, (_, index) => [`source.${String(index).padStart(2, "0")}`, `cursor-${index}`])));
add("cursor-map-65-rejected", "cursor.map", "reject",
  Object.fromEntries(Array.from({ length: 65 }, (_, index) => [`source.${String(index).padStart(2, "0")}`, `cursor-${index}`])), "bound");
add("cursor-oversize-rejected", "cursor.map", "reject", { source: "x".repeat(2049) }, "bound");
add("cursor-map-oversize-rejected", "cursor.map", "reject",
  Object.fromEntries(Array.from({ length: 33 }, (_, index) => [`source.${String(index).padStart(2, "0")}`, "x".repeat(2048)])), "bound");
add("cursor-prototype-key-rejected", "cursor.map", "reject", { prototype: "cursor" }, "enum");

contract.pack_files = ["README.md", "contract.json", ...fixtures.keys()].sort();
contract.fixtures.sort((left, right) => left.file.localeCompare(right.file));

const readme = `# Agent sources v1\n\n\`atum.agent-sources/1\` is the private descriptor and live-access contract for agent-readable sources. A source ID and kind are open, opaque data rather than product enums. Trusted integrations register descriptors beside their existing broker or operation registration; the host expands only verified connection and scope references and intersects them with live owner/agent authority. A descriptor is ON by default when that authority exists, while existing opt-out gates still win.\n\nThe contract does not carry credentials, arbitrary URLs, model-written code, or a new permission grant. Unknown IDs and kinds round-trip. An unresolved operation is unavailable; an unfamiliar mandatory policy is \`policy_unsupported\`. Sources without a background-safe bounded scan remain interactive-only.\n\n## Bounds\n\n- 64 source instances per agent.\n- Source IDs match \`[a-z0-9][a-z0-9._:-]{0,159}\` and reject prototype-reserved keys.\n- Cursors are 1..2,048 printable ASCII bytes; the open cursor map is at most 64 entries and 65,536 encoded bytes.\n- Descriptor arrays are at most 64 entries and 65,536 encoded bytes.\n- Provenance and mandatory-policy tag lists contain at most 16 sorted unique ASCII tags of at most 64 bytes.\n- A complete route body remains below 262,144 encoded bytes.\n\n\`ok\` includes an empty successful read. \`partial\` may advance only a provider-proven cursor through retained evidence. \`not_configured\`, \`not_authorized\`, \`unavailable\`, \`failed\`, \`budget_skipped\`, and \`policy_unsupported\` carry no evidence or cursor. Cursor reuse requires exact connection, scope, descriptor-revision and authority-revision equality.\n\n\`atum.followup-sweep-evidence/2\` carries the open source ID and inherited provenance/policy tags. The derived-output fixture shows the union that must survive model context, outbox and derived-memory boundaries. \`atum.followup-sweep-result/1\` is unchanged because it already cites opaque evidence IDs.\n\nProtocol release: \`@atum/protocol\` 0.7.56. Runtime migration and activation belong to the platform and client lanes; this pack creates neither.\n`;
writeFileSync(join(root, "README.md"), readme);
writeJson("contract.json", contract);
for (const [relative, body] of fixtures) writeJson(relative, body);

const digest = createHash("sha256");
for (const relative of contract.pack_files) {
  const path = Buffer.from(relative, "utf8");
  const body = readFileSync(join(root, relative));
  const pathLength = Buffer.alloc(4); pathLength.writeUInt32BE(path.length);
  const bodyLength = Buffer.alloc(8); bodyLength.writeBigUInt64BE(BigInt(body.length));
  digest.update(pathLength).update(path).update(bodyLength).update(body);
}
writeFileSync(join(root, "PINNED-SHA256"), `${digest.digest("hex")}\n`);
console.log(`authored ${root}`);
