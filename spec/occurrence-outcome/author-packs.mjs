#!/usr/bin/env node
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const family = dirname(fileURLToPath(import.meta.url));
const spec = dirname(family);
const readJson = path => JSON.parse(readFileSync(path, "utf8"));
const clone = value => structuredClone(value);
const writeJson = (root, relative, value) => {
  const path = join(root, relative);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, `${JSON.stringify(value, null, 2)}\n`);
};
const replace = (value, before, after) => {
  if (Array.isArray(value)) return value.map(child => replace(child, before, after));
  if (value !== null && typeof value === "object") {
    return Object.fromEntries(Object.entries(value).map(([key, child]) => [key, replace(child, before, after)]));
  }
  return value === before ? after : value;
};
const pin = (root, files) => {
  const digest = createHash("sha256");
  for (const relative of files) {
    const name = Buffer.from(relative, "utf8");
    const body = readFileSync(join(root, relative));
    const nameLength = Buffer.alloc(4); nameLength.writeUInt32BE(name.length);
    const bodyLength = Buffer.alloc(8); bodyLength.writeBigUInt64BE(BigInt(body.length));
    digest.update(nameLength).update(name).update(bodyLength).update(body);
  }
  writeFileSync(join(root, "PINNED-SHA256"), `${digest.digest("hex")}\n`);
};

const outcomeTypes = {
  native_execution: {
    type: "object",
    required: {
      jobId: { type: "string", min: 1, max: 128, pattern: "[A-Za-z0-9][A-Za-z0-9._:-]*" },
      executionId: { type: "string", min: 1, max: 128, pattern: "[A-Za-z0-9][A-Za-z0-9._:-]*" },
    },
    optional: {}, additional: false,
  },
  occurrence_outcome: {
    type: "object",
    required: {
      profile: { const: "atum.occurrence-outcome/1" },
      stage: { enum: ["policy", "script", "preflight", "model", "delivery"] },
      code: { enum: [
        "completed", "legacy_unclassified", "disabled", "not_due", "owner_active", "pending_work",
        "missing_time_zone", "audience_unavailable", "source_denied", "source_unavailable", "source_failed",
        "no_change", "model_budget_exhausted", "compute_budget_exhausted", "unfunded", "lease_lost",
        "definition_stale", "tools_policy_mismatch", "script_failed", "script_timeout", "preflight_failed",
        "model_failed", "result_invalid", "submission_unknown", "delivery_pending", "delivery_failed", "stopped",
      ] },
      retryable: { type: "boolean" },
      disposition: { enum: ["deferred", "silent", "offer", "delivered", "failed", "stopped", "uncertain"] },
      native: { anyOf: [{ ref: "native_execution" }, { type: "null" }] },
    },
    optional: {}, additional: false,
  },
};

const receiptsRoot = join(family, "v1");
mkdirSync(join(receiptsRoot, "fixtures"), { recursive: true });
const receiptFixtures = new Map([
  ["fixtures/delivered.json", { profile: "atum.occurrence-outcome/1", stage: "delivery", code: "completed",
    retryable: false, disposition: "delivered", native: null }],
  ["fixtures/native-script-failed.json", { profile: "atum.occurrence-outcome/1", stage: "script", code: "script_failed",
    retryable: true, disposition: "failed", native: { jobId: "sys_followup_sweep_v1", executionId: "exec_01" } }],
  ["fixtures/preflight-tools-policy.json", { profile: "atum.occurrence-outcome/1", stage: "preflight", code: "tools_policy_mismatch",
    retryable: false, disposition: "failed", native: null }],
  ["fixtures/unknown-code-rejected.json", { profile: "atum.occurrence-outcome/1", stage: "preflight", code: "raw_exception",
    retryable: true, disposition: "failed", native: null }],
]);
const receiptContract = {
  contract_id: "atum.occurrence-outcome",
  version: 1,
  status: "frozen",
  protocol_release: "0.7.59",
  row: "Owner 2026-10-30/31 scheduling slice 2: one typed occurrence outcome for scheduled and follow-up sweep receipts",
  compatibility: {
    rule: "absence means a legacy record; consumers decode terminal legacy outcome, deliveryDisposition and skipReason without rewriting history",
    rollout: "agent-home/1.8 and agent-sweep/2 stay byte-frozen; only agent-home/1.9 and agent-sweep/2.1 carry this object",
  },
  types: outcomeTypes,
  directions: { runtime_to_platform: { forbidden_fields: ["*credential*", "*password*", "*secret*", "*token*",
    "*prompt*", "*answer*", "*evidence*", "*exception*", "*tool*argument*"] } },
  messages: { receipt: { direction: "runtime_to_platform", schema: { ref: "occurrence_outcome" } } },
  invariants: [],
  fixtures: [
    { file: "fixtures/delivered.json", message: "receipt", expect: "accept" },
    { file: "fixtures/native-script-failed.json", message: "receipt", expect: "accept" },
    { file: "fixtures/preflight-tools-policy.json", message: "receipt", expect: "accept" },
    { file: "fixtures/unknown-code-rejected.json", message: "receipt", expect: "reject", violation: "enum" },
  ],
};
receiptContract.pack_files = ["README.md", "contract.json", ...receiptFixtures.keys()].sort();
writeFileSync(join(receiptsRoot, "README.md"), `# Occurrence outcome v1\n\n\`atum.occurrence-outcome/1\` is the one bounded operational receipt shared by scheduled and follow-up sweep occurrences. It records stage, closed code, retryability, terminal disposition and an optional paired native job/execution identity. It never contains prompt, evidence, answer, tool argument or exception text.\n\nThe object is required only by negotiated \`atum.agent-home/1.9\` occurrence commits and \`atum.agent-sweep/2.1\` settlements. Frozen predecessor messages and historical database rows remain valid. A compatibility decoder projects old terminal fields conservatively and returns null for live rows.\n\nProtocol release: \`@atum/protocol\` 0.7.59.\n`);
writeJson(receiptsRoot, "contract.json", receiptContract);
for (const [file, body] of receiptFixtures) writeJson(receiptsRoot, file, body);
pin(receiptsRoot, receiptContract.pack_files);
const receiptPin = readFileSync(join(receiptsRoot, "PINNED-SHA256"), "utf8").trim();

const sweepV2Root = join(spec, "agent-sweep", "v2");
const sweepRoot = join(spec, "agent-sweep", "v2.1");
mkdirSync(join(sweepRoot, "fixtures"), { recursive: true });
const sweepBase = readJson(join(sweepV2Root, "contract.json"));
const sweepContract = replace(clone(sweepBase), "atum.agent-sweep/2", "atum.agent-sweep/2.1");
sweepContract.version = "2.1";
sweepContract.protocol_release = "0.7.59";
sweepContract.row = "Scheduling slice 2: open-source sweep profile plus the shared occurrence outcome receipt";
sweepContract.base = {
  contract: "atum.agent-sweep/2",
  sha256: readFileSync(join(sweepV2Root, "PINNED-SHA256"), "utf8").trim(),
  occurrenceOutcome: { contract: "atum.occurrence-outcome/1", sha256: receiptPin },
};
Object.assign(sweepContract.types, clone(outcomeTypes));
for (const name of ["settle_silent", "settle_offer", "settle_none"]) {
  sweepContract.types[name].required.occurrenceOutcome = { ref: "occurrence_outcome" };
}
for (const name of [
  "settlement_normal_silent", "settlement_normal_offer", "settlement_normal_none",
  "settlement_warmup_silent", "settlement_warmup_offer", "settlement_warmup_none",
]) sweepContract.types[name].required.occurrenceOutcome = { ref: "occurrence_outcome" };
const receiptForSweep = body => {
  if (body.outcome === "answered") {
    return { profile: "atum.occurrence-outcome/1", stage: "delivery", code: "completed", retryable: false,
      disposition: body.disposition, native: null };
  }
  return { profile: "atum.occurrence-outcome/1", stage: body.outcome === "uncertain" ? "model" : "preflight",
    code: body.outcome === "uncertain" ? "submission_unknown" : body.outcome === "stopped" ? "stopped" : "preflight_failed",
    retryable: false, disposition: body.outcome, native: null };
};
for (const fixture of sweepContract.fixtures) {
  const source = join(sweepV2Root, fixture.file);
  const body = replace(readJson(source), "atum.agent-sweep/2", "atum.agent-sweep/2.1");
  if (fixture.message === "settle" || fixture.message === "settlement") body.occurrenceOutcome = receiptForSweep(body);
  if (fixture.message === "settlement.admission-check") body.settlement.occurrenceOutcome = receiptForSweep(body.settlement);
  writeJson(sweepRoot, fixture.file, body);
}
sweepContract.pack_files = ["README.md", "contract.json", ...sweepContract.fixtures.map(item => item.file)].sort();
writeFileSync(join(sweepRoot, "README.md"), `# Agent sweep v2.1\n\n\`atum.agent-sweep/2.1\` is an additive negotiated minor over the byte-frozen \`/2\` pack. Claim, dispatch, release, source snapshots, cursor authority, billing and publication are unchanged. Every settle request and settlement response additionally carries the same strict \`atum.occurrence-outcome/1\` receipt.\n\nOlder controllers and desktops continue to use \`/2\`; the platform retains that exact path. An occurrence never changes profile in flight. The outcome receipt is operational metadata only: it is excluded from result fingerprints, source snapshots, funding and publication bodies.\n\nProtocol release: \`@atum/protocol\` 0.7.59.\n`);
writeJson(sweepRoot, "contract.json", sweepContract);
pin(sweepRoot, sweepContract.pack_files);

const homeV18Root = join(spec, "agent-home", "v1.8");
const homeRoot = join(spec, "agent-home", "v1.9");
mkdirSync(join(homeRoot, "fixtures"), { recursive: true });
const homeBase = readJson(join(homeV18Root, "contract.json"));
const homeContract = clone(homeBase);
homeContract.version = "1.9";
homeContract.row = "Scheduling slice 2: occurrence commits add the shared outcome receipt without changing turn commits";
homeContract.base = {
  contract: "atum.agent-home/1.8",
  sha256: readFileSync(join(homeV18Root, "PINNED-SHA256"), "utf8").trim(),
  occurrenceOutcome: { contract: "atum.occurrence-outcome/1", sha256: receiptPin },
};
Object.assign(homeContract.types, clone(outcomeTypes));
const commitMessage = homeContract.messages["agent.commit.request"];
const deliveredOccurrence = clone(commitMessage.schema.anyOf[1]);
deliveredOccurrence.required.occurrenceOutcome = { ref: "occurrence_outcome" };
const silentOccurrence = clone(commitMessage.schema.anyOf[2]);
silentOccurrence.required.occurrenceOutcome = { ref: "occurrence_outcome" };
commitMessage.schema.anyOf.push(deliveredOccurrence, silentOccurrence);
homeContract.amendments.push({ change: "Only occurrence commit variants may carry occurrenceOutcome; invocation commits remain byte-identical. The platform commits the outcome and typed receipt atomically. Legacy variants remain accepted and historical rows remain nullable." });
for (const fixture of homeContract.fixtures) {
  writeJson(homeRoot, fixture.file, readJson(join(homeV18Root, fixture.file)));
}
const delivered = readJson(join(homeV18Root, "fixtures", "commit.request.json"));
delete delivered.invocationId;
delivered.occurrenceId = "5f6a7b8c-9d0e-4f1a-9b2c-4d5e6f7a8b9c";
delivered.occurrenceOutcome = { profile: "atum.occurrence-outcome/1", stage: "preflight", code: "tools_policy_mismatch",
  retryable: false, disposition: "failed", native: null };
delivered.outcome = "failed";
const silent = readJson(join(homeV18Root, "fixtures", "commit-occurrence-silent.request.json"));
silent.occurrenceOutcome = { profile: "atum.occurrence-outcome/1", stage: "delivery", code: "completed",
  retryable: false, disposition: "silent", native: null };
const bad = clone(delivered);
bad.occurrenceOutcome.code = "raw_exception";
for (const [file, expect, body, violation] of [
  ["fixtures/commit-occurrence-outcome.request.json", "accept", delivered],
  ["fixtures/commit-occurrence-silent-outcome.request.json", "accept", silent],
  ["fixtures/commit-occurrence-outcome-unknown-code.request.json", "reject", bad, "variant"],
]) {
  writeJson(homeRoot, file, body);
  homeContract.fixtures.push({ file, message: "agent.commit.request", expect, ...(violation ? { violation } : {}) });
}
homeContract.pack_files = ["README.md", "contract.json", ...homeContract.fixtures.map(item => item.file)].sort();
writeFileSync(join(homeRoot, "README.md"), `# Agent home v1.9\n\n\`atum.agent-home/1.9\` is an additive occurrence-commit minor over \`/1.8\`. Delivered and silent occurrence commits may carry the required strict \`atum.occurrence-outcome/1\` object; ordinary invocation commits are unchanged. Platform persistence is atomic with the existing occurrence completion, optional home advance and outbox decision.\n\nThe old delivered/silent variants remain valid for old controllers. Historical rows keep a nullable receipt and decode through the shared compatibility decoder.\n\nProtocol release: \`@atum/protocol\` 0.7.59.\n`);
writeJson(homeRoot, "contract.json", homeContract);
pin(homeRoot, homeContract.pack_files);

console.log(`authored ${receiptsRoot}, ${sweepRoot}, ${homeRoot}`);
