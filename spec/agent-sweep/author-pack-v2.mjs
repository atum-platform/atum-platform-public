#!/usr/bin/env node
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const family = dirname(fileURLToPath(import.meta.url));
const root = join(family, "v2");
const fixturesRoot = join(root, "fixtures");
const v11Root = join(family, "v1.1");
const sourceRoot = join(dirname(family), "agent-sources", "v1");
mkdirSync(fixturesRoot, { recursive: true });

const readJson = (path) => JSON.parse(readFileSync(path, "utf8"));
const fixtureV11 = (name) => readJson(join(v11Root, "fixtures", `${name}.json`));
const sourceFixture = (name) => readJson(join(sourceRoot, "fixtures", `${name}.json`));
const clone = (value) => structuredClone(value);
const writeJson = (relative, body) => {
  const path = join(root, relative);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, `${JSON.stringify(body, null, 2)}\n`);
};
const replaceProfile = (value) => {
  if (Array.isArray(value)) return value.map(replaceProfile);
  if (value !== null && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([key, child]) => [key, replaceProfile(child)]));
  }
  return value === "atum.agent-sweep/1.1" ? "atum.agent-sweep/2" : value;
};

const base = readJson(join(v11Root, "contract.json"));
const sources = readJson(join(sourceRoot, "contract.json"));
const sourceTypeNames = [
  "source_id", "reference", "operation_ref", "tag", "tags", "cursor", "cursors",
  "binding", "read_capability", "scan_recipe", "descriptor",
];
const types = {};
for (const name of [
  "uuid", "sha256", "token", "timestamp", "positive", "event", "watermark", "owner_event", "activity",
  "policy", "setting_snapshot", "setting_write", "classifier_result",
  "budget_normal", "budget_warmup", "managed_grant", "google_grant",
  "cloud_authorization_normal", "cloud_authorization_warmup", "destination",
  "native_authorization_normal", "native_authorization_warmup", "usage", "commit_binding",
  "outbox_present", "publication_none", "publication_suppressed", "publication_admitted",
  "native_meta", "native_lease_fence", "native_authority_fence",
]) types[name] = clone(base.types[name]);
for (const name of sourceTypeNames) types[name] = clone(sources.types[name]);

types.binding_map = {
  type: "object", required: {}, optional: {}, additional: { ref: "binding" },
  additionalKeys: { ref: "source_id" }, maxProperties: 64,
};
types.admitted_source = {
  type: "object", required: { descriptor: { ref: "descriptor" }, binding: { ref: "binding" } },
  optional: {}, additional: false,
};
types.admission_snapshot = {
  type: "object",
  required: {
    profile: { const: "atum.agent-sources/1" }, snapshotRevision: { ref: "positive" },
    snapshotDigest: { ref: "sha256" },
    sources: { type: "array", items: { ref: "admitted_source" }, min: 0, max: 64, maxEncodedBytes: 65536 },
  }, optional: {}, additional: false,
};
types.claim = clone(base.types.claim);
types.claim.required.profile = { const: "atum.agent-sweep/2" };
types.defer = clone(base.types.defer);
types.defer.required.profile = { const: "atum.agent-sweep/2" };
const claimFields = (baseName) => {
  const value = clone(base.types[baseName]);
  value.required.profile = { const: "atum.agent-sweep/2" };
  delete value.required.sourceWatermarks;
  value.required.admittedSources = { ref: "admission_snapshot" };
  value.required.sourceCursors = { ref: "cursors" };
  value.required.cursorBindings = { ref: "binding_map" };
  return value;
};
types.claimed_normal = claimFields("claimed_normal");
types.claimed_warmup = claimFields("claimed_warmup");
types.dispatch = clone(base.types.dispatch);
types.dispatch.required.profile = { const: "atum.agent-sweep/2" };
const dispatchFields = (baseName) => {
  const value = clone(base.types[baseName]);
  value.required.profile = { const: "atum.agent-sweep/2" };
  value.required.sourceSnapshotRevision = { ref: "positive" };
  value.required.sourceSnapshotDigest = { ref: "sha256" };
  return value;
};
types.dispatch_normal = dispatchFields("dispatch_normal");
types.dispatch_warmup = dispatchFields("dispatch_warmup");
types.evidence_id = { type: "string", min: 6, max: 256, pattern: "src:[A-Za-z0-9_-]+" };
const outcomeCommon = {
  sourceId: { ref: "source_id" }, binding: { ref: "binding" },
  provenanceTags: { ref: "tags" }, policyTags: { ref: "tags" },
};
types.source_outcome = {
  anyOf: [
    { type: "object", required: { ...outcomeCommon, status: { const: "ok" }, evidenceIds: { type: "array", items: { ref: "evidence_id" }, min: 0, max: 64, unique: true } }, optional: {}, additional: false },
    { type: "object", required: { ...outcomeCommon, status: { const: "partial" }, evidenceIds: { type: "array", items: { ref: "evidence_id" }, min: 1, max: 64, unique: true } }, optional: {}, additional: false },
    { type: "object", required: { ...outcomeCommon, status: { enum: ["not_configured", "not_authorized", "unavailable", "failed", "budget_skipped"] }, evidenceIds: { type: "array", items: { ref: "evidence_id" }, min: 0, max: 0 } }, optional: {}, additional: false },
    { type: "object", required: { ...outcomeCommon, status: { const: "policy_unsupported" }, evidenceIds: { type: "array", items: { ref: "evidence_id" }, min: 0, max: 0 }, unsupportedPolicyTags: { type: "array", items: { ref: "tag" }, min: 1, max: 16, unique: true } }, optional: {}, additional: false },
  ],
};
types.scan = {
  type: "object",
  required: {
    digest: { ref: "sha256" }, sourceSnapshotDigest: { ref: "sha256" },
    cursorDeltas: { ref: "cursors" },
    sources: { type: "array", items: { ref: "source_outcome" }, min: 0, max: 64 },
  }, optional: {}, additional: false,
};
for (const name of ["settle_silent", "settle_offer", "settle_none"]) {
  types[name] = clone(base.types[name]);
  types[name].required.profile = { const: "atum.agent-sweep/2" };
  types[name].required.scan = { ref: "scan" };
}
for (const name of [
  "settlement_normal_silent", "settlement_normal_offer", "settlement_normal_none",
  "settlement_warmup_silent", "settlement_warmup_offer", "settlement_warmup_none",
]) {
  types[name] = clone(base.types[name]);
  types[name].required.profile = { const: "atum.agent-sweep/2" };
}
types.release = clone(base.types.release);
types.release.required.profile = { const: "atum.agent-sweep/2" };
types.release_released = clone(base.types.release_released);
types.release_released.required.profile = { const: "atum.agent-sweep/2" };
types.release_retired = clone(base.types.release_retired);
types.release_retired.required.profile = { const: "atum.agent-sweep/2" };
types.native_claim_envelope = clone(base.types.native_claim_envelope);
types.native_active_envelope = clone(base.types.native_active_envelope);
types.native_release_envelope = clone(base.types.native_release_envelope);
types.settlement_admission_check = {
  type: "object",
  required: {
    profile: { const: "atum.agent-sweep/2" }, admittedSources: { ref: "admission_snapshot" },
    settlement: { anyOf: [{ ref: "settle_silent" }, { ref: "settle_offer" }, { ref: "settle_none" }] },
  }, optional: {}, additional: false,
};
types.legacy_watermarks = clone(base.types.watermarks);
types.legacy_projection = {
  type: "object",
  required: {
    profile: { const: "atum.agent-sweep/2" }, sourceCursors: { ref: "cursors" },
    legacySourceWatermarks: { ref: "legacy_watermarks" },
  }, optional: {}, additional: false,
};

const contract = {
  contract_id: "atum.agent-sweep",
  version: 2,
  status: "frozen",
  protocol_release: "0.7.56",
  row: "Owner 2026-10-29: negotiated open-source sweep profile retains v1.1 cadence and release while freezing admitted descriptors, bindings and generic cursor deltas per occurrence",
  compatibility: {
    legacy_profiles: ["atum.agent-sweep/1", "atum.agent-sweep/1.1"],
    rule: "profiles /1 and /1.1 remain byte-frozen and project exactly googleMail, googleCalendar, atumChats, conversation and memory",
    recovery: "an in-flight occurrence keeps its negotiated profile and admitted snapshot; no settlement translation",
  },
  parameters: {
    ...base.parameters,
    maximum_sources: 64,
    maximum_cursor_bytes: 2048,
    maximum_cursor_map_bytes: 65536,
    maximum_descriptor_bytes: 65536,
    maximum_complete_route_bytes: 262144,
  },
  types,
  directions: clone(base.directions),
  messages: {
    "setting.snapshot": { direction: "platform_to_runtime", schema: { ref: "setting_snapshot" } },
    "setting.write": { direction: "owner_to_platform", schema: { ref: "setting_write" } },
    claim: { direction: "runtime_to_platform", schema: { ref: "claim" } },
    "claim.response": { direction: "platform_to_runtime", schema: { anyOf: [{ ref: "defer" }, { ref: "claimed_normal" }, { ref: "claimed_warmup" }] } },
    dispatch: { direction: "runtime_to_platform", schema: { ref: "dispatch" } },
    "dispatch.response": { direction: "platform_to_runtime", schema: { anyOf: [{ ref: "defer" }, { ref: "dispatch_normal" }, { ref: "dispatch_warmup" }] } },
    settle: { direction: "runtime_to_platform", schema: { anyOf: [{ ref: "settle_silent" }, { ref: "settle_offer" }, { ref: "settle_none" }] } },
    settlement: { direction: "platform_to_runtime", schema: { anyOf: [
      { ref: "settlement_normal_silent" }, { ref: "settlement_normal_offer" }, { ref: "settlement_normal_none" },
      { ref: "settlement_warmup_silent" }, { ref: "settlement_warmup_offer" }, { ref: "settlement_warmup_none" },
    ] } },
    release: { direction: "runtime_to_platform", schema: { ref: "release" } },
    "release.response": { direction: "platform_to_runtime", schema: { anyOf: [{ ref: "release_released" }, { ref: "release_retired" }] } },
    "classifier.result": { direction: "model_to_home", schema: { ref: "classifier_result" } },
    "native.claim-envelope": { direction: "signed_native_to_platform", schema: { ref: "native_claim_envelope" } },
    "native.active-envelope": { direction: "signed_native_to_platform", schema: { ref: "native_active_envelope" } },
    "native.release-envelope": { direction: "signed_native_to_platform", schema: { ref: "native_release_envelope" } },
    "settlement.admission-check": { direction: "platform_to_runtime", schema: { ref: "settlement_admission_check" } },
    "legacy.projection": { direction: "platform_to_runtime", schema: { ref: "legacy_projection" } },
  },
  invariants: [
    { id: "effective_due_is_occurrence", message: "claim.response", op: "eq", left: "effectiveDueAt", right: ["occurrenceAt"] },
    { id: "claim_cursor_bindings_are_admitted", message: "claim.response", op: "agent_sweep_v2_claim_bindings", admitted: "admittedSources.sources", cursors: "sourceCursors", bindings: "cursorBindings", source: "descriptor.id", binding: "binding" },
    { id: "claim_sources_sorted_unique", message: "claim.response", op: "sorted_unique", left: "admittedSources.sources", element: "descriptor.id" },
    { id: "settle_sources_sorted_unique", message: "settle", op: "sorted_unique", left: "scan.sources", element: "sourceId", required: true },
    { id: "settlement_is_admitted", message: "settlement.admission-check", op: "agent_sweep_v2_settlement_admission", admitted: "admittedSources.sources", admittedDigest: "admittedSources.snapshotDigest", settlementDigest: "settlement.scan.sourceSnapshotDigest", outcomes: "settlement.scan.sources", deltas: "settlement.scan.cursorDeltas", source: "descriptor.id", binding: "binding", outcomeSource: "sourceId", outcomeBinding: "binding", outcomeStatus: "status" },
    { id: "legacy_projection_is_exact", message: "legacy.projection", op: "legacy_five_key_projection", cursors: "sourceCursors", legacy: "legacySourceWatermarks", mapping: { googleMail: "google_mail", googleCalendar: "google_calendar", atumChats: "atum_chats", conversation: "conversation", memory: "memory" } },
    { id: "active_fence_is_occurrence_job", message: "native.active-envelope", op: "same", left: "fence.operation.id", right: "request.occurrenceId" },
    { id: "claim_home_lease_is_request_token", message: "native.claim-envelope", op: "same", left: "home.leaseId", right: "request.leaseToken" },
    { id: "release_home_lease_is_request_token", message: "native.release-envelope", op: "same", left: "home.leaseId", right: "request.leaseToken" },
  ],
  state_machines: clone(base.state_machines),
};

const unknownDescriptor = sourceFixture("registration-unknown-source-kind").sources[0];
const knownDescriptor = sourceFixture("registration-known").sources[0];
const unknownBinding = sourceFixture("read-result-unknown-ok").binding;
const knownBinding = {
  connectionRef: knownDescriptor.connectionRef, scopeRef: knownDescriptor.scopeRef,
  descriptorRevision: knownDescriptor.revision, authorityRevision: 23,
};
const snapshotDigest = "a".repeat(64);
const admittedSources = {
  profile: "atum.agent-sources/1", snapshotRevision: 31, snapshotDigest,
  sources: [
    { descriptor: unknownDescriptor, binding: unknownBinding },
    { descriptor: knownDescriptor, binding: knownBinding },
  ],
};
const sourceCursors = {
  [unknownDescriptor.id]: "opaque:room:event_00",
  google_drive: "opaque:drive:revision_00",
};
const cursorBindings = {
  [unknownDescriptor.id]: unknownBinding,
  google_drive: knownBinding,
};
const sourceOutcome = (descriptor, binding, status, evidenceIds = []) => ({
  sourceId: descriptor.id, binding: clone(binding), status, evidenceIds,
  provenanceTags: clone(descriptor.provenanceTags), policyTags: clone(descriptor.policyTags),
});

const claim = (name) => {
  const body = replaceProfile(fixtureV11(name));
  delete body.sourceWatermarks;
  Object.assign(body, {
    admittedSources: clone(admittedSources),
    sourceCursors: clone(sourceCursors),
    cursorBindings: clone(cursorBindings),
  });
  return body;
};
const dispatch = (name) => Object.assign(replaceProfile(fixtureV11(name)), {
  sourceSnapshotRevision: admittedSources.snapshotRevision,
  sourceSnapshotDigest: snapshotDigest,
});
const settle = (name, options = {}) => {
  const body = replaceProfile(fixtureV11(name));
  const unknownStatus = options.unknownStatus ?? (body.outcome === "answered" ? "ok" : "failed");
  const unknownEvidence = unknownStatus === "ok" || unknownStatus === "partial"
    ? ["src:dW5rbm93bi1yb29tLWV2ZW50LTE"] : [];
  const knownStatus = options.knownStatus ?? "ok";
  const knownEvidence = knownStatus === "ok" || knownStatus === "partial" ? ["src:ZHJpdmUtZmlsZS0x"] : [];
  const outcomes = [
    sourceOutcome(unknownDescriptor, unknownBinding, unknownStatus, unknownEvidence),
    sourceOutcome(knownDescriptor, knownBinding, knownStatus, knownEvidence),
  ];
  if (unknownStatus === "policy_unsupported") outcomes[0].unsupportedPolicyTags = ["future-mandatory-policy-v9"];
  body.scan = {
    digest: body.scan.digest,
    sourceSnapshotDigest: snapshotDigest,
    cursorDeltas: {
      ...(unknownStatus === "ok" || unknownStatus === "partial" ? { [unknownDescriptor.id]: "opaque:room:event_01" } : {}),
      ...(knownStatus === "ok" || knownStatus === "partial" ? { google_drive: "opaque:drive:revision_01" } : {}),
    },
    sources: outcomes,
  };
  return body;
};

const fixtures = new Map();
const add = (name, message, expect, body, violation) => {
  const file = `fixtures/${name}.json`;
  fixtures.set(file, body);
  contract.fixtures ??= [];
  contract.fixtures.push({ file, message, expect, ...(violation ? { violation } : {}) });
};
const addMachine = (name, machine, body) => {
  const file = `fixtures/${name}.json`;
  fixtures.set(file, body);
  contract.fixtures ??= [];
  contract.fixtures.push({ file, machine, expect: "accept" });
};

add("setting.snapshot", "setting.snapshot", "accept", fixtureV11("setting.snapshot"));
add("setting.write", "setting.write", "accept", fixtureV11("setting.write"));
add("claim.request", "claim", "accept", replaceProfile(fixtureV11("claim.request")));
add("claim.request-v11-downgrade-rejected", "claim", "reject", fixtureV11("claim.request"), "const");
add("claim.defer", "claim.response", "accept", replaceProfile(fixtureV11("claim.defer")));
add("claim.normal", "claim.response", "accept", claim("claim.normal"));
const nextClaim = claim("claim.normal");
nextClaim.occurrenceId = "41111111-1111-4111-8111-111111111112";
nextClaim.occurrenceAt += 7200000;
nextClaim.effectiveDueAt += 7200000;
nextClaim.expiresAt += 7200000;
nextClaim.sourceCursors[unknownDescriptor.id] = "opaque:room:event_01";
nextClaim.sourceCursors.google_drive = "opaque:drive:revision_01";
add("claim.next-after-settlement", "claim.response", "accept", nextClaim);
add("claim.warmup", "claim.response", "accept", claim("claim.warmup"));
const staleClaim = claim("claim.normal");
staleClaim.cursorBindings[unknownDescriptor.id] = { ...unknownBinding, authorityRevision: unknownBinding.authorityRevision - 1 };
add("claim.stale-binding-rejected", "claim.response", "reject", staleClaim, "invariant");
const unadmittedClaim = claim("claim.normal");
unadmittedClaim.sourceCursors["plugin:future:source"] = "opaque:future";
unadmittedClaim.cursorBindings["plugin:future:source"] = { ...unknownBinding, scopeRef: "future_scope" };
add("claim.unadmitted-cursor-rejected", "claim.response", "reject", unadmittedClaim, "invariant");

add("dispatch.request", "dispatch", "accept", replaceProfile(fixtureV11("dispatch.request")));
for (const name of [
  "dispatch.normal.cloud-managed", "dispatch.normal.cloud-google",
  "dispatch.normal.native", "dispatch.normal.native-google",
  "dispatch.warmup", "dispatch.warmup.native-google",
]) add(name, "dispatch.response", "accept", dispatch(name));
add("dispatch.defer", "dispatch.response", "accept", replaceProfile(fixtureV11("dispatch.defer")));

const settleSilent = settle("settle.normal-silent");
const settleOffer = settle("settle.normal-offer");
const settleNone = settle("settle.normal-none", { unknownStatus: "failed", knownStatus: "budget_skipped" });
const settleWarmup = settle("settle.warmup-offer", { unknownStatus: "partial", knownStatus: "policy_unsupported" });
settleWarmup.scan.sources[1].unsupportedPolicyTags = ["future-mandatory-policy-v9"];
for (const [name, body] of [
  ["settle.normal-silent", settleSilent], ["settle.normal-offer", settleOffer],
  ["settle.normal-none", settleNone], ["settle.warmup-offer", settleWarmup],
]) add(name, "settle", "accept", body);
const duplicateScan = clone(settleOffer);
duplicateScan.scan.sources.splice(1, 0, { ...duplicateScan.scan.sources[0], status: "partial" });
add("settle.duplicate-source-rejected", "settle", "reject", duplicateScan, "invariant");

for (const name of [
  "settlement.normal-silent", "settlement.normal-offer", "settlement.normal-none",
  "settlement.normal-suppressed", "settlement.warmup-silent", "settlement.warmup-offer",
  "settlement.warmup-none", "settlement.warmup-suppressed",
]) add(name, "settlement", "accept", replaceProfile(fixtureV11(name)));

add("release.request", "release", "accept", replaceProfile(fixtureV11("release.request")));
add("release.released", "release.response", "accept", replaceProfile(fixtureV11("release.released")));
add("release.retired", "release.response", "accept", replaceProfile(fixtureV11("release.retired")));
add("result.silent", "classifier.result", "accept", fixtureV11("result.silent"));
add("result.offer", "classifier.result", "accept", fixtureV11("result.offer"));
add("result.offer-unknown-source", "classifier.result", "accept", {
  profile: "atum.followup-sweep-result/1", decision: "offer",
  evidenceIds: ["src:dW5rbm93bi1yb29tLWV2ZW50LTE"], urgency: "normal",
  text: "I noticed an update in your connected app conversation. Would you like a quick summary?",
});

add("native.claim-envelope", "native.claim-envelope", "accept", replaceProfile(fixtureV11("native.claim-envelope")));
add("native.active-envelope", "native.active-envelope", "accept", replaceProfile(fixtureV11("native.active-envelope")));
add("native.release-envelope", "native.release-envelope", "accept", replaceProfile(fixtureV11("native.release-envelope")));

const admissionCheck = { profile: "atum.agent-sweep/2", admittedSources, settlement: settleOffer };
add("settlement.admission-check", "settlement.admission-check", "accept", admissionCheck);
const staleAuthority = clone(admissionCheck);
staleAuthority.settlement.scan.sources[0].binding.authorityRevision -= 1;
add("settlement.stale-authority-rejected", "settlement.admission-check", "reject", staleAuthority, "invariant");
const unadmittedDelta = clone(admissionCheck);
unadmittedDelta.settlement.scan.cursorDeltas["plugin:future:source"] = "opaque:future";
add("settlement.unadmitted-cursor-rejected", "settlement.admission-check", "reject", unadmittedDelta, "invariant");
const failedAdvance = clone(admissionCheck);
failedAdvance.settlement.scan.sources[0].status = "failed";
failedAdvance.settlement.scan.sources[0].evidenceIds = [];
add("settlement.failed-cursor-rejected", "settlement.admission-check", "reject", failedAdvance, "invariant");
const wrongDigest = clone(admissionCheck);
wrongDigest.settlement.scan.sourceSnapshotDigest = "b".repeat(64);
add("settlement.snapshot-digest-rejected", "settlement.admission-check", "reject", wrongDigest, "invariant");

const legacyProjection = {
  profile: "atum.agent-sweep/2",
  sourceCursors: {
    [unknownDescriptor.id]: "opaque:unknown",
    atum_chats: "legacy:chats",
    conversation: "legacy:conversation",
    google_calendar: "legacy:mixed-calendar-drive",
    google_drive: "opaque:drive:first-independent",
    google_mail: "legacy:mail",
  },
  legacySourceWatermarks: {
    googleMail: "legacy:mail", googleCalendar: "legacy:mixed-calendar-drive",
    atumChats: "legacy:chats", conversation: "legacy:conversation", memory: null,
  },
};
add("legacy.projection", "legacy.projection", "accept", legacyProjection);
const legacyExtra = clone(legacyProjection);
legacyExtra.legacySourceWatermarks.googleDrive = "must-not-widen-legacy-wire";
add("legacy.projection-extra-key-rejected", "legacy.projection", "reject", legacyExtra, "unknown_field");

addMachine("occurrence.lifecycle", "occurrence", fixtureV11("occurrence.lifecycle"));

contract.pack_files = ["README.md", "contract.json", ...fixtures.keys()].sort();
contract.fixtures.sort((left, right) => left.file.localeCompare(right.file));

const readme = `# Agent sweep v2\n\n\`atum.agent-sweep/2\` is a separately negotiated major profile. It retains the complete normal, first-48-hour warm-up, cloud/native authorization, settlement, publication and release behavior of \`/1.1\`, while replacing the closed five-key \`sourceWatermarks\` wire with an admitted \`atum.agent-sources/1\` snapshot, its digest/revision, an open bounded \`sourceCursors\` map and exact cursor bindings.\n\nThe platform pins the profile and admitted snapshot per occurrence. Dispatch repeats the snapshot digest/revision. Settlement cites that digest, carries sorted open source outcomes and proposes only generic cursor deltas. The platform accepts a delta only for an admitted \`ok\` or \`partial\` outcome under the byte-identical connection, scope, descriptor-revision and authority-revision binding. Failed, denied, unavailable, policy-unsupported and budget-skipped sources do not advance. Unmentioned stored cursors survive. Replay returns the durable receipt; recovery never translates an in-flight occurrence to another profile.\n\nUnknown source IDs and kinds are valid. The accepted admission fixture carries an app/room descriptor unknown to product code through claim, settlement and the next claim cursor. The stale-binding, unadmitted-delta, duplicate-source, failed-cursor and snapshot-digest fixtures close the occurrence authority boundary.\n\n## Legacy compatibility\n\n\`atum.agent-sweep/1\` and \`atum.agent-sweep/1.1\` remain frozen. Their \`sourceWatermarks\` object still contains exactly five keys: \`googleMail\`, \`googleCalendar\`, \`atumChats\`, \`conversation\`, and \`memory\`. The compatibility projection maps non-null open cursors for those five IDs and emits \`null\` for an absent key. It omits Drive and every unknown source. Legacy nulls migrate to absent \`/2\` keys. Google Drive begins without an inherited cursor; Calendar may retain the old mixed bytes only until its first successful Calendar-only frontier.\n\nThe release adds no \`budgetWeight\`, rotation state, scheduler or per-source enablement. Existing grants make admitted descriptors ON by default; existing opt-outs and live authority still win.\n\nProtocol release: \`@atum/protocol\` 0.7.56. Runtime migration allocation and activation belong to the platform lane.\n`;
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
