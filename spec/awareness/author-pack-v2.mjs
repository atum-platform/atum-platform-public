#!/usr/bin/env node
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const repo = join(here, "../..");
const baseDir = join(here, "v1");
const targetDir = join(here, "v2");
const base = JSON.parse(readFileSync(join(baseDir, "contract.json"), "utf8"));
const basePin = readFileSync(join(baseDir, "PINNED-SHA256"), "utf8").trim();
const expectedBasePin = "a692ba44c8362c3e9d5227f37d60eb67595f070d6b4e0d84cd8a5d1f10e48c2b";
if (basePin !== expectedBasePin) throw new Error(`unexpected awareness v1 pin ${basePin}`);

const uuid = { ref: "uuid" };
const generation = { type: "integer", min: 1, max: Number.MAX_SAFE_INTEGER };
const timestamp = { ref: "timestamp_ms" };
const sha256 = { ref: "sha256" };
const closed = (required, optional = {}) => ({ type: "object", required, optional, additional: false });
const array = (items, min, max, unique = false) => ({ type: "array", items, min, max, ...(unique ? { unique: true } : {}) });

const controlSnapshot = closed({
  state: { enum: ["on", "off", "forgotten"] },
  revision: generation,
  policyGeneration: generation,
  keyGeneration: generation,
  serviceGeneration: generation,
});
const admittedControlSnapshot = closed({
  state: { const: "on" },
  revision: generation,
  policyGeneration: generation,
  keyGeneration: generation,
  serviceGeneration: generation,
});
const personalOwner = closed({ kind: { const: "personal" }, ownerPrincipal: uuid });
const companyOwner = closed({ kind: { const: "company" }, companyId: uuid });
const owner = { anyOf: [personalOwner, companyOwner] };
const personalAudience = {
  anyOf: [
    closed({ class: { const: "private_owner" }, ownerPrincipal: uuid }),
    closed({ class: { const: "background_private" }, ownerPrincipal: uuid }),
  ],
};
const companyAudience = closed({ class: { const: "company_channel" }, companyId: uuid, channelId: uuid });
const embeddingPolicy = {
  anyOf: [
    closed({ mode: { const: "keyword" }, billable: { const: false }, fallback: { const: "keyword" } }),
    closed({
      mode: { const: "metered" },
      billable: { const: true },
      meterContract: { const: "atum.brain-embedding-meter/2" },
      providerRoute: { const: "openrouter:baai/bge-m3" },
      dimensions: { const: 1024 },
      payerClass: { const: "account" },
      approvedCeilingMicroProtons: { type: "integer", min: 1, max: 500_000_000 },
      noticeRevision: generation,
      fallback: { const: "keyword" },
    }),
  ],
};
const runBinding = {
  anyOf: [
    closed({
      profile: { const: "atum.awareness-run/2" },
      runId: uuid,
      owner: personalOwner,
      agentPrincipal: uuid,
      audience: personalAudience,
      sessionId: uuid,
      capabilityVersion: { const: "atum.awareness/2" },
      capabilityDigest: sha256,
      control: admittedControlSnapshot,
      embedding: embeddingPolicy,
    }),
    closed({
      profile: { const: "atum.awareness-run/2" },
      runId: uuid,
      owner: companyOwner,
      agentPrincipal: uuid,
      audience: companyAudience,
      sessionId: uuid,
      capabilityVersion: { const: "atum.awareness/2" },
      capabilityDigest: sha256,
      control: admittedControlSnapshot,
      embedding: embeddingPolicy,
    }),
  ],
};
const evidenceLineage = {
  anyOf: [
    closed({ kind: { const: "personal" }, ownerPrincipal: uuid, sourcePolicyGeneration: generation }),
    closed({
      kind: { const: "company" },
      companyId: uuid,
      sourcePolicyGeneration: generation,
      membershipGeneration: generation,
      sourceAudience: closed({ kind: { const: "company_channel" }, channelId: uuid }),
    }),
  ],
};
const evidenceV2 = {
  ...base.types.evidence_item_private,
  required: { ...base.types.evidence_item_private.required, lineage: evidenceLineage },
};
const recallToolArgs = closed({
  query: { type: "string", min: 1, max: 2_048 },
  limit: { type: "integer", min: 1, max: 5 },
}, { filters: { ref: "filters" } });
const recallLimits = closed({
  maxItems: { type: "integer", min: 1, max: 5 },
  maxContentBytes: { type: "integer", min: 1, max: 1_536 },
});
const retrievalRequest = closed({
  requestId: uuid,
  binding: runBinding,
  query: { type: "string", min: 1, max: 2_048 },
  limits: recallLimits,
}, { filters: { ref: "filters" } });
const retrievalResponse = {
  anyOf: [
    closed({
      requestId: uuid,
      runId: uuid,
      capabilityVersion: { const: "atum.awareness/2" },
      status: { enum: ["ok", "degraded"] },
      items: array({ ref: "evidence_item_v2" }, 0, 5),
      coverage: array({ ref: "coverage_entry" }, 0, 200),
      contentBytes: { type: "integer", min: 0, max: 1_536 },
    }),
    closed({
      requestId: uuid,
      runId: uuid,
      capabilityVersion: { const: "atum.awareness/2" },
      status: { const: "unavailable" },
      items: { type: "array", items: { ref: "evidence_item_v2" }, min: 0, max: 0 },
      coverage: array({ ref: "coverage_entry" }, 0, 200),
      contentBytes: { const: 0 },
      errors: array({ enum: ["service_unavailable", "index_unavailable", "model_unavailable", "key_unavailable", "timeout"] }, 1, 5, true),
    }),
  ],
};
const forgetTarget = {
  anyOf: [
    closed({ kind: { const: "fact" }, evidenceId: uuid }),
    closed({ kind: { const: "source" }, source: { ref: "source_ref" } }),
  ],
};
const purgeTarget = {
  anyOf: [
    closed({ operationKind: { const: "fact_forget" }, target: closed({ kind: { const: "fact" }, evidenceId: uuid }) }),
    closed({ operationKind: { const: "source_forget" }, target: closed({ kind: { const: "source" }, source: { ref: "source_ref" } }) }),
    closed({ operationKind: { const: "terminal_erase" }, target: closed({ kind: { const: "account" }, owner }) }),
  ],
};
const purgeReceiptCommon = {
  profile: { const: "atum.awareness-purge/2" },
  purgeId: uuid,
  owner,
  operation: purgeTarget,
  suppressionRecordedAt: timestamp,
  purgeBy: timestamp,
  updatedAt: timestamp,
  recallBlocked: { const: true },
};
const purgeReceipt = {
  anyOf: [
    closed({ ...purgeReceiptCommon, state: { enum: ["recorded", "active_purge_pending"] }, activeStorage: { const: "pending" }, recoverableCopies: { const: "not_proven" }, physicalPurge: { const: "not_proven" }, complete: { const: false } }),
    closed({ ...purgeReceiptCommon, state: { const: "active_purged" }, activeStorage: { const: "purged" }, recoverableCopies: { const: "not_proven" }, physicalPurge: { const: "not_proven" }, complete: { const: false } }),
    closed({ ...purgeReceiptCommon, state: { const: "recoverable_copies_pending" }, activeStorage: { const: "purged" }, recoverableCopies: { const: "pending" }, physicalPurge: { const: "not_proven" }, complete: { const: false } }),
    closed({ ...purgeReceiptCommon, state: { const: "blocked" }, activeStorage: { enum: ["pending", "purged"] }, recoverableCopies: { enum: ["not_proven", "pending"] }, physicalPurge: { const: "not_proven" }, complete: { const: false }, blocker: { enum: ["device_offline", "backup_retention", "wal_retention", "replica_retention", "archive_retention", "inventory_unavailable", "purge_failed"] } }),
    closed({ ...purgeReceiptCommon, state: { const: "complete" }, activeStorage: { const: "purged" }, recoverableCopies: { const: "purged" }, physicalPurge: { const: "verified" }, complete: { const: true } }),
  ],
};

const OWNER = "81000000-0000-4000-8000-000000000001";
const AGENT = "81000000-0000-4000-8000-000000000002";
const SESSION = "81000000-0000-4000-8000-000000000003";
const RUN = "81000000-0000-4000-8000-000000000004";
const REQUEST = "81000000-0000-4000-8000-000000000005";
const EVENT = "81000000-0000-4000-8000-000000000006";
const PURGE = "81000000-0000-4000-8000-000000000007";
const COMPANY = "82000000-0000-4000-8000-000000000001";
const CHANNEL = "82000000-0000-4000-8000-000000000002";
const control = { state: "on", revision: 3, policyGeneration: 4, keyGeneration: 5, serviceGeneration: 6 };
const keyword = { mode: "keyword", billable: false, fallback: "keyword" };
const metered = { mode: "metered", billable: true, meterContract: "atum.brain-embedding-meter/2", providerRoute: "openrouter:baai/bge-m3", dimensions: 1024, payerClass: "account", approvedCeilingMicroProtons: 5000, noticeRevision: 2, fallback: "keyword" };
const personalBinding = { profile: "atum.awareness-run/2", runId: RUN, owner: { kind: "personal", ownerPrincipal: OWNER }, agentPrincipal: AGENT, audience: { class: "private_owner", ownerPrincipal: OWNER }, sessionId: SESSION, capabilityVersion: "atum.awareness/2", capabilityDigest: "a".repeat(64), control, embedding: keyword };
const companyBinding = { profile: "atum.awareness-run/2", runId: "82000000-0000-4000-8000-000000000003", owner: { kind: "company", companyId: COMPANY }, agentPrincipal: "82000000-0000-4000-8000-000000000004", audience: { class: "company_channel", companyId: COMPANY, channelId: CHANNEL }, sessionId: "82000000-0000-4000-8000-000000000005", capabilityVersion: "atum.awareness/2", capabilityDigest: "b".repeat(64), control: { state: "on", revision: 8, policyGeneration: 9, keyGeneration: 4, serviceGeneration: 3 }, embedding: metered };
const legacyResponse = JSON.parse(readFileSync(join(baseDir, "fixtures/retrieval-private-response.json"), "utf8"));
const v2Item = { ...legacyResponse.items[0], lineage: { kind: "personal", ownerPrincipal: OWNER, sourcePolicyGeneration: 4 } };
const purgeCommon = { profile: "atum.awareness-purge/2", purgeId: PURGE, owner: personalBinding.owner, operation: { operationKind: "fact_forget", target: { kind: "fact", evidenceId: v2Item.evidenceId } }, suppressionRecordedAt: 1_793_356_800_000, purgeBy: 1_793_443_200_000, updatedAt: 1_793_356_800_100, recallBlocked: true };

const fixtures = new Map([
  ["fixtures/control.snapshot.on.json", control],
  ["fixtures/control.advance.json", { owner: personalBinding.owner, previous: control, current: { ...control, state: "off", revision: 4, policyGeneration: 5 } }],
  ["fixtures/control.advance-revision-regression.json", { owner: personalBinding.owner, previous: control, current: { ...control, revision: 3, policyGeneration: 5 } }],
  ["fixtures/control.advance-policy-regression.json", { owner: personalBinding.owner, previous: control, current: { ...control, revision: 4, policyGeneration: 3 } }],
  ["fixtures/control.command-off.json", { profile: "atum.awareness-control/2", requestId: REQUEST, expectedRevision: 3, action: "off" }],
  ["fixtures/forget.command-fact.json", { profile: "atum.awareness-control/2", requestId: REQUEST, expectedRevision: 3, action: "forget", target: { kind: "fact", evidenceId: v2Item.evidenceId } }],
  ["fixtures/terminal-erase.command.json", { profile: "atum.awareness-control/2", requestId: REQUEST, expectedRevision: 3, action: "terminal_erase", confirmation: "terminal" }],
  ["fixtures/run-binding.personal.json", personalBinding],
  ["fixtures/run-binding.company.json", companyBinding],
  ["fixtures/run-binding-forged-audience.json", { ...personalBinding, audience: { class: "private_owner", ownerPrincipal: "81000000-0000-4000-8000-000000000099" } }],
  ["fixtures/run-binding-forged-account.json", { ...companyBinding, audience: { ...companyBinding.audience, companyId: "82000000-0000-4000-8000-000000000099" } }],
  ["fixtures/embedding-policy.keyword.json", keyword],
  ["fixtures/embedding-policy.metered.json", metered],
  ["fixtures/recall-tool-args.json", { query: "Cuộc họp tháng Mười diễn ra khi nào?", limit: 5, filters: { sourceKinds: ["human_group"] } }],
  ["fixtures/recall-tool-args-forged-binding.json", { query: "Cuộc họp tháng Mười diễn ra khi nào?", limit: 5, owner: personalBinding.owner, audience: personalBinding.audience }],
  ["fixtures/retrieval.request-v2.json", { requestId: REQUEST, binding: personalBinding, query: "Cuộc họp tháng Mười diễn ra khi nào?", limits: { maxItems: 5, maxContentBytes: 1536 }, filters: { sourceKinds: ["human_group"] } }],
  ["fixtures/retrieval.response-v2.json", { requestId: REQUEST, runId: RUN, capabilityVersion: "atum.awareness/2", status: "ok", items: [v2Item], coverage: [], contentBytes: Buffer.byteLength(v2Item.content, "utf8") }],
  ["fixtures/invalidation.event.json", { profile: "atum.awareness-invalidation/2", eventId: EVENT, owner: personalBinding.owner, cause: "fact_forget", target: { kind: "evidence", evidenceId: v2Item.evidenceId }, control: { ...control, revision: 4, policyGeneration: 5 }, occurredAt: 1_793_356_800_000 }],
  ["fixtures/purge.receipt-recorded.json", { ...purgeCommon, state: "recorded", activeStorage: "pending", recoverableCopies: "not_proven", physicalPurge: "not_proven", complete: false }],
  ["fixtures/purge.receipt-complete.json", { ...purgeCommon, state: "complete", activeStorage: "purged", recoverableCopies: "purged", physicalPurge: "verified", complete: true, updatedAt: 1_793_443_199_999 }],
  ["fixtures/purge.receipt-false-complete.json", { ...purgeCommon, state: "complete", activeStorage: "purged", recoverableCopies: "pending", physicalPurge: "not_proven", complete: true }],
  ["fixtures/purge.receipt-late.json", { ...purgeCommon, purgeBy: purgeCommon.suppressionRecordedAt + 86_400_001, state: "recorded", activeStorage: "pending", recoverableCopies: "not_proven", physicalPurge: "not_proven", complete: false }],
  ["fixtures/control.sequence.json", { steps: [{ from: "on", to: "off", event: "off" }, { from: "off", to: "on", event: "on" }, { from: "on", to: "forgotten", event: "terminal_erase" }] }],
  ["fixtures/control-forgotten-restart.sequence.json", { steps: [{ from: "forgotten", to: "on", event: "on" }] }],
  ["fixtures/run-invalidation.sequence.json", { steps: [{ from: "active", to: "invalidated", event: "authority_event" }, { from: "invalidated", to: "cancelling", event: "cancel" }, { from: "cancelling", to: "retired", event: "retire_lineage" }] }],
  ["fixtures/run-invalidation-restart.sequence.json", { steps: [{ from: "active", to: "invalidated", event: "authority_event" }, { from: "invalidated", to: "active", event: "authority_restored" }] }],
  ["fixtures/purge.sequence.json", { steps: [{ from: "recorded", to: "active_purge_pending", event: "begin_active_purge" }, { from: "active_purge_pending", to: "active_purged", event: "active_bytes_removed" }, { from: "active_purged", to: "recoverable_copies_pending", event: "copies_inventory_pending" }, { from: "recoverable_copies_pending", to: "complete", event: "recoverable_copies_expired" }] }],
  ["fixtures/purge-regression.sequence.json", { steps: [{ from: "recorded", to: "active_purge_pending", event: "begin_active_purge" }, { from: "active_purge_pending", to: "recorded", event: "retry" }] }],
]);

const messages = {
  "envelope.managed.v1": { direction: "reader_to_managed_brain_v1", schema: base.messages["envelope.managed"].schema },
  "retrieval.response.v1": { direction: "brain_to_controller_v1", schema: base.messages["retrieval.response"].schema },
  "control.snapshot": { direction: "control_to_runtime", schema: { ref: "control_snapshot" } },
  "control.advance": { direction: "control_to_runtime", schema: closed({ owner, previous: { ref: "control_snapshot" }, current: { ref: "control_snapshot" } }) },
  "control.command": { direction: "trusted_client_to_control", schema: closed({ profile: { const: "atum.awareness-control/2" }, requestId: uuid, expectedRevision: generation, action: { enum: ["on", "off"] } }) },
  "forget.command": { direction: "trusted_client_to_control", schema: closed({ profile: { const: "atum.awareness-control/2" }, requestId: uuid, expectedRevision: generation, action: { const: "forget" }, target: { ref: "forget_target" } }) },
  "terminal_erase.command": { direction: "trusted_client_to_control", schema: closed({ profile: { const: "atum.awareness-control/2" }, requestId: uuid, expectedRevision: generation, action: { const: "terminal_erase" }, confirmation: { const: "terminal" } }) },
  "run.binding": { direction: "authority_to_brain", schema: { ref: "run_binding_v2" } },
  "embedding.policy": { direction: "control_to_runtime", schema: { ref: "embedding_policy" } },
  "recall.tool_args.v2": { direction: "model_to_controller", schema: { ref: "recall_tool_args_v2" } },
  "retrieval.request.v2": { direction: "authority_to_brain", schema: { ref: "retrieval_request_v2" } },
  "retrieval.response.v2": { direction: "brain_to_controller_v2", schema: { ref: "retrieval_response_v2" } },
  "invalidation.event": { direction: "control_to_runtime", schema: closed({
    profile: { const: "atum.awareness-invalidation/2" },
    eventId: uuid,
    owner,
    cause: { enum: ["off", "fact_forget", "source_forget", "terminal_erase", "policy_changed", "key_changed", "service_changed", "membership_revoked", "source_visibility_changed"] },
    target: { anyOf: [closed({ kind: { const: "account" } }), closed({ kind: { const: "session" }, sessionId: uuid }), closed({ kind: { const: "source" }, source: { ref: "source_ref" } }), closed({ kind: { const: "evidence" }, evidenceId: uuid })] },
    control: { ref: "control_snapshot" },
    occurredAt: timestamp,
  }) },
  "purge.receipt": { direction: "control_to_client", schema: { ref: "purge_receipt" } },
};

const invariant = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, ...extra });
const invariants = [
  invariant("control.revision_strictly_advances", "control.advance", "le", "previous.revision", ["current.revision"], { offset: -1, required: true }),
  invariant("control.policy_generation_never_regresses", "control.advance", "le", "previous.policyGeneration", ["current.policyGeneration"], { required: true }),
  invariant("control.key_generation_never_regresses", "control.advance", "le", "previous.keyGeneration", ["current.keyGeneration"], { required: true }),
  invariant("control.service_generation_never_regresses", "control.advance", "le", "previous.serviceGeneration", ["current.serviceGeneration"], { required: true }),
  { id: "run.personal_owner_matches_audience", message: "run.binding", op: "same", left: "owner.ownerPrincipal", right: "audience.ownerPrincipal", when: { path: "owner.kind", equals: "personal" }, required: true },
  { id: "run.company_owner_matches_audience", message: "run.binding", op: "same", left: "owner.companyId", right: "audience.companyId", when: { path: "owner.kind", equals: "company" }, required: true },
  invariant("purge.within_24h", "purge.receipt", "le", "purgeBy", ["suppressionRecordedAt"], { offset: 86_400_000, required: true }),
];

const stateMachines = {
  memory_control: {
    states: ["on", "off", "forgotten"], initial: ["on"], terminal: ["forgotten"],
    transitions: [["on", "off", "off"], ["off", "on", "on"], ["on", "forgotten", "terminal_erase"], ["off", "forgotten", "terminal_erase"]],
  },
  run_invalidation: {
    states: ["active", "invalidated", "cancelling", "retired"], initial: ["active"], terminal: ["retired"],
    transitions: [["active", "invalidated", "authority_event"], ["invalidated", "cancelling", "cancel"], ["cancelling", "retired", "retire_lineage"]],
  },
  purge_receipt: {
    states: ["recorded", "active_purge_pending", "active_purged", "recoverable_copies_pending", "blocked", "complete"], initial: ["recorded"], terminal: ["complete"],
    transitions: [
      ["recorded", "active_purge_pending", "begin_active_purge"], ["recorded", "active_purged", "no_active_bytes"],
      ["active_purge_pending", "active_purged", "active_bytes_removed"], ["active_purge_pending", "blocked", "blocked"],
      ["blocked", "active_purge_pending", "retry_active"], ["blocked", "recoverable_copies_pending", "retry_recoverable"],
      ["active_purged", "recoverable_copies_pending", "copies_inventory_pending"], ["active_purged", "complete", "no_recoverable_copies"],
      ["recoverable_copies_pending", "complete", "recoverable_copies_expired"], ["recoverable_copies_pending", "blocked", "blocked"],
    ],
  },
};

const fixtureEntries = [
  ["fixtures/legacy-envelope.managed.json", "envelope.managed.v1", "accept"],
  ["fixtures/legacy-retrieval.response.json", "retrieval.response.v1", "accept"],
  ["fixtures/control.snapshot.on.json", "control.snapshot", "accept"],
  ["fixtures/control.advance.json", "control.advance", "accept"],
  ["fixtures/control.advance-revision-regression.json", "control.advance", "reject", "invariant"],
  ["fixtures/control.advance-policy-regression.json", "control.advance", "reject", "invariant"],
  ["fixtures/control.command-off.json", "control.command", "accept"],
  ["fixtures/forget.command-fact.json", "forget.command", "accept"],
  ["fixtures/terminal-erase.command.json", "terminal_erase.command", "accept"],
  ["fixtures/run-binding.personal.json", "run.binding", "accept"],
  ["fixtures/run-binding.company.json", "run.binding", "accept"],
  ["fixtures/run-binding-forged-audience.json", "run.binding", "reject", "invariant"],
  ["fixtures/run-binding-forged-account.json", "run.binding", "reject", "invariant"],
  ["fixtures/embedding-policy.keyword.json", "embedding.policy", "accept"],
  ["fixtures/embedding-policy.metered.json", "embedding.policy", "accept"],
  ["fixtures/recall-tool-args.json", "recall.tool_args.v2", "accept"],
  ["fixtures/recall-tool-args-forged-binding.json", "recall.tool_args.v2", "reject", "forbidden_field"],
  ["fixtures/retrieval.request-v2.json", "retrieval.request.v2", "accept"],
  ["fixtures/retrieval.response-v2.json", "retrieval.response.v2", "accept"],
  ["fixtures/invalidation.event.json", "invalidation.event", "accept"],
  ["fixtures/purge.receipt-recorded.json", "purge.receipt", "accept"],
  ["fixtures/purge.receipt-complete.json", "purge.receipt", "accept"],
  ["fixtures/purge.receipt-false-complete.json", "purge.receipt", "reject", "variant"],
  ["fixtures/purge.receipt-late.json", "purge.receipt", "reject", "invariant"],
];
const machineEntries = [
  ["fixtures/control.sequence.json", "memory_control", "accept"],
  ["fixtures/control-forgotten-restart.sequence.json", "memory_control", "reject", "transition"],
  ["fixtures/run-invalidation.sequence.json", "run_invalidation", "accept"],
  ["fixtures/run-invalidation-restart.sequence.json", "run_invalidation", "reject", "transition"],
  ["fixtures/purge.sequence.json", "purge_receipt", "accept"],
  ["fixtures/purge-regression.sequence.json", "purge_receipt", "reject", "transition"],
];

const readme = readFileSync(join(here, "readme-v2.md"));
const rawFiles = new Map([
  ["README.md", readme],
  ["fixtures/legacy-envelope.managed.json", readFileSync(join(baseDir, "fixtures/envelope-human-group-message.managed.json"))],
  ["fixtures/legacy-retrieval.response.json", readFileSync(join(baseDir, "fixtures/retrieval-private-response.json"))],
]);
for (const [name, value] of fixtures) rawFiles.set(name, Buffer.from(`${JSON.stringify(value, null, 2)}\n`));

const contract = {
  contract_id: "atum.awareness",
  version: 2,
  status: "frozen",
  base: { contract: "atum.awareness/1", path: "spec/awareness/v1", sha256: basePin },
  protocol_release: "0.7.58",
  pack_files: [],
  compatibility: {
    unchanged_v1_messages: ["envelope.managed", "envelope.local", "retrieval.response"],
    unchanged_v1_type: "citation",
    rule: "v1 envelopes and citations remain byte-identical; v2 authority is capability-negotiated beside them",
  },
  limits: { ...base.limits, managed_recall_items: 5, managed_recall_content_bytes: 1_536, managed_recall_total_budget_ms: 800, purge_within_ms: 86_400_000 },
  types: {
    ...base.types,
    generation,
    control_snapshot: controlSnapshot,
    admitted_control_snapshot: admittedControlSnapshot,
    owner,
    personal_audience_v2: personalAudience,
    company_audience_v2: companyAudience,
    embedding_policy: embeddingPolicy,
    evidence_lineage: evidenceLineage,
    evidence_item_v2: evidenceV2,
    run_binding_v2: runBinding,
    recall_tool_args_v2: recallToolArgs,
    retrieval_request_v2: retrievalRequest,
    retrieval_response_v2: retrievalResponse,
    forget_target: forgetTarget,
    purge_target: purgeTarget,
    purge_receipt: purgeReceipt,
  },
  directions: {
    reader_to_managed_brain_v1: base.directions.reader_to_managed_brain,
    brain_to_controller_v1: base.directions.brain_to_controller,
    model_to_controller: { description: "Untrusted model arguments; the controller binds all authority.", forbidden_fields: ["owner", "ownerPrincipal", "account", "companyId", "agentPrincipal", "audience", "sessionId", "runId", "capabilityVersion", "capabilityDigest", "control", "embedding", "credential", "token"] },
    authority_to_brain: { description: "Trusted controller to the selected brain after authentication and authority reads.", forbidden_fields: ["accessToken", "refreshToken", "credential", "databaseUrl", "providerKey", "openrouterApiKey"] },
    brain_to_controller_v2: { description: "Bound v2 recall result; evidence keeps required lineage but no top-level owner selector or credentials are reflected.", forbidden_fields: ["owner", "account", "accessToken", "refreshToken", "credential", "databaseUrl", "providerKey", "openrouterApiKey"] },
    control_to_runtime: { description: "Private external authority snapshot or invalidation; contains no source text or credentials.", forbidden_fields: ["content", "text", "accessToken", "refreshToken", "credential", "databaseUrl", "providerKey", "openrouterApiKey"] },
    trusted_client_to_control: { description: "Authenticated product control command; owner is derived outside the body.", forbidden_fields: ["owner", "ownerPrincipal", "account", "companyId", "agentPrincipal", "accessToken", "refreshToken", "credential"] },
    control_to_client: { description: "Body-free purge progress for the already authenticated owner.", forbidden_fields: ["content", "text", "accessToken", "refreshToken", "credential", "databaseUrl", "providerKey", "openrouterApiKey"] },
  },
  messages,
  invariants,
  state_machines: stateMachines,
  fixtures: [
    ...fixtureEntries.map(([file, message, expect, violation]) => ({ file, message, expect, ...(violation ? { violation } : {}) })),
    ...machineEntries.map(([file, machine, expect, violation]) => ({ file, machine, expect, ...(violation ? { violation } : {}) })),
  ],
};

const fileNames = [...rawFiles.keys(), "contract.json"].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
contract.pack_files = fileNames;
rawFiles.set("contract.json", Buffer.from(`${JSON.stringify(contract, null, 2)}\n`));

const digest = (files) => {
  const hash = createHash("sha256");
  for (const name of fileNames) {
    const body = files.get(name);
    const path = Buffer.from(name);
    const pathLength = Buffer.alloc(4); pathLength.writeUInt32BE(path.length);
    const bodyLength = Buffer.alloc(8); bodyLength.writeBigUInt64BE(BigInt(body.length));
    hash.update(pathLength).update(path).update(bodyLength).update(body);
  }
  return hash.digest("hex");
};
const pin = `${digest(rawFiles)}\n`;
const expected = new Map([...rawFiles, ["PINNED-SHA256", Buffer.from(pin)]]);

const walk = (directory) => {
  if (!existsSync(directory)) return [];
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const path = join(directory, entry.name);
    return entry.isDirectory() ? walk(path) : [relative(targetDir, path).split("\\").join("/")];
  });
};

const check = process.argv.includes("--check");
if (!check && !process.argv.includes("--write")) {
  console.error("usage: node spec/awareness/author-pack-v2.mjs --write|--check");
  process.exit(2);
}
let failed = false;
for (const [name, body] of expected) {
  const path = join(targetDir, name);
  if (check) {
    if (!existsSync(path) || !readFileSync(path).equals(body)) { console.error(`drift: ${name}`); failed = true; }
  } else {
    mkdirSync(dirname(path), { recursive: true });
    writeFileSync(path, body);
  }
}
for (const name of walk(targetDir)) {
  if (!expected.has(name)) { console.error(`unexpected file: ${name}`); failed = true; }
}
if (failed) process.exitCode = 1;
else console.log(`${check ? "checked" : "wrote"} atum.awareness/2 sha256=${pin.trim()} files=${fileNames.length}`);
