#!/usr/bin/env node
// Author the H-F execution-policy contract from one deterministic source.
//
//   node spec/execution-policy/author-pack.mjs
//   node spec/execution-policy/author-pack.mjs --check

// The pack is data only. It does not allocate a migration, add a route, or
// change the active executor policy.
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = dirname(fileURLToPath(import.meta.url));
const target = join(root, "v1");
const check = process.argv.includes("--check");
const json = (value) => `${JSON.stringify(value, null, 2)}\n`;
const packDigest = (files) => {
  const digest = createHash("sha256");
  for (const [path, body] of files) {
    const encoded = Buffer.from(path, "utf8");
    const pathLength = Buffer.alloc(4);
    pathLength.writeUInt32BE(encoded.length);
    const bodyLength = Buffer.alloc(8);
    bodyLength.writeBigUInt64BE(BigInt(body.length));
    digest.update(pathLength).update(encoded).update(bodyLength).update(body);
  }
  return digest.digest("hex");
};

const uuid = "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}";
const destinationId = `(?:cloud|mac:${uuid})`;
const ref = (name) => ({ ref: name });
const obj = (required, optional) => ({ type: "object", required, ...(optional ? { optional } : {}) });
const arr = (items, min, max, unique = false) => ({ type: "array", items, min, max, ...(unique ? { unique: true } : {}) });
const integer = (min, max = 9007199254740991) => ({ type: "integer", min, max });
const enumOf = (...values) => ({ enum: values });
const nullable = (schema) => ({ anyOf: [schema, { type: "null" }] });
const jsonValue = {
  anyOf: [
    { type: "object", additional: { ref: "json_value" } },
    { type: "array", items: { ref: "json_value" } },
    { type: "string" }, { type: "integer" }, { type: "boolean" }, { type: "null" },
  ],
};

const types = {
  uuid: { type: "string", pattern: uuid },
  timestamp_ms: integer(0),
  revision: integer(0),
  json_value: jsonValue,
  destination_id: { type: "string", pattern: destinationId },
  destination_order: arr(ref("destination_id"), 1, 65, true),
  disabled_destinations: arr(ref("destination_id"), 0, 65, true),
  policy_snapshot: {
    anyOf: [
      obj({
        profile: { const: "atum.execution-policy/1" }, agentPrincipal: ref("uuid"),
        revision: { const: 0 }, source: { const: "default" },
        order: ref("destination_order"), disabled: ref("disabled_destinations"),
      }),
      obj({
        profile: { const: "atum.execution-policy/1" }, agentPrincipal: ref("uuid"),
        revision: integer(1), source: { const: "saved" },
        order: ref("destination_order"), disabled: ref("disabled_destinations"),
      }),
    ],
  },
  destination_status_value: {
    anyOf: [
      obj({ state: { const: "ready" }, observedAt: ref("timestamp_ms") }),
      obj({ state: { const: "working" }, observedAt: ref("timestamp_ms") }),
      obj({ state: { const: "busy" }, reason: { const: "busy" }, observedAt: ref("timestamp_ms") }),
      obj({ state: { const: "yielding" }, reason: { const: "higher_priority" }, observedAt: ref("timestamp_ms") }),
      obj({ state: { const: "offline" }, reason: enumOf("not_present", "locked", "stale"), observedAt: ref("timestamp_ms") }),
      obj({ state: { const: "disabled" }, reason: { const: "owner_disabled" }, observedAt: ref("timestamp_ms") }),
      obj({ state: { const: "degraded" }, reason: enumOf(
        "server_down", "upgrade_required", "model_incompatible", "data_incompatible",
        "entitlement_required", "consent_required", "execution_failed",
      ), observedAt: ref("timestamp_ms") }),
    ],
  },
  destination_statuses: {
    type: "object", required: {}, additional: ref("destination_status_value"), additionalKeys: ref("destination_id"),
  },
  inventory_value: obj({
    authority: enumOf("valid", "lost"),
    eligible: { type: "boolean" },
    stable: { type: "boolean" },
    activity: enumOf("idle", "working", "busy"),
  }),
  inventory: {
    type: "object", required: {}, additional: ref("inventory_value"), additionalKeys: ref("destination_id"),
  },
  selection_expected: obj({
    action: enumOf("acquire", "retain", "yield", "pause", "wait", "stop"),
    desired: nullable(ref("destination_id")),
    reason: enumOf("policy_first", "current_preferred", "active_turn", "all_disabled", "no_eligible", "higher_priority", "authority_lost"),
  }),
  validation_subject: enumOf("policy.snapshot", "status.snapshot", "selection.input"),
  validation_violation: enumOf("cloud_required", "disabled_subset", "revision_source", "future_observation", "status_coherence", "inventory_mismatch"),
  off_case: obj({
    caseId: { type: "string", min: 1, max: 80, pattern: "[a-z][a-z0-9_-]*" },
    savedPolicy: { type: "boolean" }, cloudEnabled: { type: "boolean" }, liveCloudTerm: { type: "boolean" },
    cloudBusy: { type: "boolean" }, takenUnderLiveTerm: { type: "boolean" }, staleTaken: { type: "boolean" },
    macTerm: { type: "boolean" }, currentAnsweringMode: enumOf("cloud", "local"),
    expected: obj({
      outcome: enumOf("reset", "queue_busy"), policyPresent: { type: "boolean" },
      answeringMode: enumOf("cloud", "local"), cloudAuthority: enumOf("preserved", "removed", "absent"),
      macAuthority: enumOf("preserved", "absent"), source: enumOf("saved", "default"), revision: ref("revision"),
      defaultCloudFirstIsRoutingAuthority: { type: "boolean" },
    }),
  }),
  mode_case: obj({
    caseId: { type: "string", min: 1, max: 80, pattern: "[a-z][a-z0-9_-]*" },
    cloudEnabled: { type: "boolean" }, liveCloudTurn: { type: "boolean" }, currentMode: enumOf("cloud", "local"),
    expectedMode: enumOf("cloud", "local"), deferred: { type: "boolean" },
  }),
};

const messages = {
  "policy.update.request": {
    direction: "owner_to_platform",
    schema: obj({
      requestId: ref("uuid"), expectedRevision: ref("revision"),
      order: ref("destination_order"), disabled: ref("disabled_destinations"),
    }),
  },
  "policy.off.request": {
    direction: "owner_to_platform",
    schema: obj({ requestId: ref("uuid"), expectedRevision: ref("revision") }),
  },
  "policy.snapshot": { direction: "platform_to_owner", schema: ref("policy_snapshot") },
  "status.snapshot": {
    direction: "platform_to_owner",
    schema: obj({
      profile: { const: "atum.execution-status/1" },
      agentPrincipal: ref("uuid"),
      policyRevision: ref("revision"),
      asOf: ref("timestamp_ms"),
      state: enumOf("idle", "working", "yielding", "paused", "unavailable"),
      current: nullable(ref("destination_id")),
      desired: nullable(ref("destination_id")),
      order: ref("destination_order"),
      disabled: ref("disabled_destinations"),
      destinations: ref("destination_statuses"),
    }),
  },
  "selection.case": {
    direction: "test_vector",
    schema: obj({
      caseId: { type: "string", min: 1, max: 80, pattern: "[a-z][a-z0-9_-]*" },
      policy: ref("policy_snapshot"),
      inventory: ref("inventory"),
      current: nullable(ref("destination_id")),
      activeTurn: { type: "boolean" },
      expected: ref("selection_expected"),
    }),
  },
  "error.response": {
    direction: "platform_to_owner",
    schema: {
      anyOf: [
        obj({ error: { const: "matrix_400" }, details: obj({ reason: { const: "invalid" } }) }),
        obj({ error: { const: "matrix_409" }, details: obj({ reason: { const: "request_conflict" } }) }),
        obj({ error: { const: "matrix_409" }, details: obj({ reason: { const: "revision_conflict" } }), revision: ref("revision") }),
        obj({ error: { const: "matrix_409" }, details: obj({ reason: { const: "inventory_changed" } }), revision: ref("revision") }),
        obj({ error: { const: "matrix_409" }, details: obj({ reason: { const: "queue_busy" } }) }),
        obj({ error: { const: "matrix_503" }, details: obj({ reason: { const: "unavailable" } }) }),
      ],
    },
  },
  "validation.case": {
    direction: "test_vector",
    schema: obj({
      caseId: { type: "string", min: 1, max: 80, pattern: "[a-z][a-z0-9_-]*" },
      subject: ref("validation_subject"),
      value: ref("json_value"),
      accepted: { type: "boolean" },
    }, { violation: ref("validation_violation") }),
  },
  "policy.off.case": { direction: "test_vector", schema: ref("off_case") },
  "policy.mode.case": { direction: "test_vector", schema: ref("mode_case") },
};

const agent = "11111111-1111-4111-8111-111111111111";
const macA = "mac:22222222-2222-4222-8222-222222222222";
const macB = "mac:33333333-3333-4333-8333-333333333333";
const request = "44444444-4444-4444-8444-444444444444";

const defaultPolicy = {
  profile: "atum.execution-policy/1", agentPrincipal: agent, revision: 0, source: "default",
  order: ["cloud", macA, macB], disabled: [],
};
const savedPolicy = {
  profile: "atum.execution-policy/1", agentPrincipal: agent, revision: 2, source: "saved",
  order: [macA, "cloud", macB], disabled: [macB],
};

const fixtures = {
  "fixtures/policy-default.response.json": ["policy.snapshot", "accept", defaultPolicy],
  "fixtures/policy-saved.response.json": ["policy.snapshot", "accept", savedPolicy],
  "fixtures/policy-update.request.json": ["policy.update.request", "accept", {
    requestId: request, expectedRevision: 2, order: ["cloud", macA, macB], disabled: [macB],
  }],
  "fixtures/policy-update-duplicate.request.json": ["policy.update.request", "reject", {
    requestId: request, expectedRevision: 2, order: ["cloud", "cloud"], disabled: [],
  }, "unique"],
  "fixtures/policy-update-runtime-injection.request.json": ["policy.update.request", "reject", {
    requestId: request, expectedRevision: 2, order: ["cloud"], disabled: [], current: macA,
  }, "forbidden_field"],
  "fixtures/policy-off.request.json": ["policy.off.request", "accept", {
    requestId: "44444444-4444-4444-8444-444444444445", expectedRevision: 2,
  }],
  "fixtures/policy-off-no-policy.request.json": ["policy.off.request", "accept", {
    requestId: "44444444-4444-4444-8444-444444444449", expectedRevision: 0,
  }],
  "fixtures/policy-off-identity-injection.request.json": ["policy.off.request", "reject", {
    requestId: "44444444-4444-4444-8444-444444444446", expectedRevision: 2, agentPrincipal: agent,
  }, "forbidden_field"],
  "fixtures/policy-off-missing-revision.request.json": ["policy.off.request", "reject", {
    requestId: "44444444-4444-4444-8444-444444444447",
  }, "missing"],
  "fixtures/policy-off-unknown-field.request.json": ["policy.off.request", "reject", {
    requestId: "44444444-4444-4444-8444-444444444448", expectedRevision: 2, force: true,
  }, "unknown_field"],
  "fixtures/policy-off-default.response.json": ["policy.snapshot", "accept", defaultPolicy],
  "fixtures/status-working.response.json": ["status.snapshot", "accept", {
    profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 2, asOf: 1_791_877_000_000,
    state: "working", current: macA, desired: macA, order: [macA, "cloud", macB], disabled: [macB],
    destinations: {
      [macA]: { state: "working", observedAt: 1_791_876_999_000 },
      cloud: { state: "ready", observedAt: 1_791_876_998_000 },
      [macB]: { state: "disabled", reason: "owner_disabled", observedAt: 1_791_876_997_000 },
    },
  }],
  "fixtures/status-yielding.response.json": ["status.snapshot", "accept", {
    profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 2, asOf: 1_791_877_000_000,
    state: "yielding", current: "cloud", desired: macA, order: [macA, "cloud", macB], disabled: [macB],
    destinations: {
      [macA]: { state: "ready", observedAt: 1_791_876_999_000 },
      cloud: { state: "yielding", reason: "higher_priority", observedAt: 1_791_876_999_000 },
      [macB]: { state: "disabled", reason: "owner_disabled", observedAt: 1_791_876_997_000 },
    },
  }],
  "fixtures/status-disabled-yielding.response.json": ["status.snapshot", "accept", {
    profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 4, asOf: 1_791_877_000_000,
    state: "yielding", current: "cloud", desired: macA, order: [macA, "cloud"], disabled: ["cloud"],
    destinations: {
      [macA]: { state: "ready", observedAt: 1_791_876_999_000 },
      cloud: { state: "yielding", reason: "higher_priority", observedAt: 1_791_876_999_000 },
    },
  }],
  "fixtures/status-disabled-active.response.json": ["status.snapshot", "accept", {
    profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 3, asOf: 1_791_877_000_000,
    state: "working", current: "cloud", desired: "cloud", order: ["cloud", macA], disabled: ["cloud", macA],
    destinations: {
      cloud: { state: "working", observedAt: 1_791_876_999_000 },
      [macA]: { state: "disabled", reason: "owner_disabled", observedAt: 1_791_876_999_000 },
    },
  }],
  "fixtures/status-all-disabled.response.json": ["status.snapshot", "accept", {
    profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 3, asOf: 1_791_877_000_000,
    state: "paused", current: null, desired: null, order: ["cloud", macA], disabled: ["cloud", macA],
    destinations: {
      cloud: { state: "disabled", reason: "owner_disabled", observedAt: 1_791_876_999_000 },
      [macA]: { state: "disabled", reason: "owner_disabled", observedAt: 1_791_876_999_000 },
    },
  }],
  "fixtures/status-idle.response.json": ["status.snapshot", "accept", {
    profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 0, asOf: 1_791_877_000_000,
    state: "idle", current: null, desired: "cloud", order: ["cloud"], disabled: [],
    destinations: { cloud: { state: "ready", observedAt: 1_791_876_999_000 } },
  }],
  "fixtures/status-unavailable.response.json": ["status.snapshot", "accept", {
    profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 0, asOf: 1_791_877_000_000,
    state: "unavailable", current: null, desired: null, order: ["cloud", macA], disabled: [],
    destinations: {
      cloud: { state: "degraded", reason: "server_down", observedAt: 1_791_876_999_000 },
      [macA]: { state: "offline", reason: "not_present", observedAt: 1_791_876_998_000 },
    },
  }],
  "fixtures/status-secret.response.json": ["status.snapshot", "reject", {
    profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 2, asOf: 1_791_877_000_000,
    state: "idle", current: null, desired: "cloud", order: ["cloud"], disabled: [],
    destinations: { cloud: { state: "ready", observedAt: 1_791_876_999_000, leaseToken: "synthetic" } },
  }, "forbidden_field"],
  "fixtures/error-invalid.response.json": ["error.response", "accept", { error: "matrix_400", details: { reason: "invalid" } }],
  "fixtures/error-request-conflict.response.json": ["error.response", "accept", { error: "matrix_409", details: { reason: "request_conflict" } }],
  "fixtures/error-revision-conflict.response.json": ["error.response", "accept", { error: "matrix_409", details: { reason: "revision_conflict" }, revision: 3 }],
  "fixtures/error-inventory-changed.response.json": ["error.response", "accept", { error: "matrix_409", details: { reason: "inventory_changed" }, revision: 3 }],
  "fixtures/error-queue-busy.response.json": ["error.response", "accept", { error: "matrix_409", details: { reason: "queue_busy" } }],
  "fixtures/error-unavailable.response.json": ["error.response", "accept", { error: "matrix_503", details: { reason: "unavailable" } }],
  "fixtures/off-live-cloud-busy.case.json": ["policy.off.case", "accept", {
    caseId: "off_live_cloud_busy", savedPolicy: true, cloudEnabled: true, liveCloudTerm: true, currentAnsweringMode: "cloud",
    cloudBusy: true, takenUnderLiveTerm: false, staleTaken: false, macTerm: true,
    expected: { outcome: "queue_busy", policyPresent: true, answeringMode: "cloud", cloudAuthority: "preserved",
      macAuthority: "preserved", source: "saved", revision: 2, defaultCloudFirstIsRoutingAuthority: false },
  }],
  "fixtures/off-live-cloud-taken.case.json": ["policy.off.case", "accept", {
    caseId: "off_live_cloud_taken", savedPolicy: true, cloudEnabled: true, liveCloudTerm: true, currentAnsweringMode: "cloud",
    cloudBusy: false, takenUnderLiveTerm: true, staleTaken: false, macTerm: true,
    expected: { outcome: "queue_busy", policyPresent: true, answeringMode: "cloud", cloudAuthority: "preserved",
      macAuthority: "preserved", source: "saved", revision: 2, defaultCloudFirstIsRoutingAuthority: false },
  }],
  "fixtures/off-stale-taken-resets.case.json": ["policy.off.case", "accept", {
    caseId: "off_stale_taken_resets", savedPolicy: true, cloudEnabled: true, liveCloudTerm: false, currentAnsweringMode: "cloud",
    cloudBusy: false, takenUnderLiveTerm: false, staleTaken: true, macTerm: true,
    expected: { outcome: "reset", policyPresent: false, answeringMode: "local", cloudAuthority: "removed",
      macAuthority: "preserved", source: "default", revision: 0, defaultCloudFirstIsRoutingAuthority: false },
  }],
  "fixtures/off-no-policy-noop.case.json": ["policy.off.case", "accept", {
    caseId: "off_no_policy_noop", savedPolicy: false, cloudEnabled: false, liveCloudTerm: false, currentAnsweringMode: "local",
    cloudBusy: false, takenUnderLiveTerm: false, staleTaken: false, macTerm: true,
    expected: { outcome: "reset", policyPresent: false, answeringMode: "local", cloudAuthority: "absent",
      macAuthority: "preserved", source: "default", revision: 0, defaultCloudFirstIsRoutingAuthority: false },
  }],
  "fixtures/off-idle-cloud-resets.case.json": ["policy.off.case", "accept", {
    caseId: "off_idle_cloud_resets", savedPolicy: true, cloudEnabled: true, liveCloudTerm: true, currentAnsweringMode: "cloud",
    cloudBusy: false, takenUnderLiveTerm: false, staleTaken: false, macTerm: true,
    expected: { outcome: "reset", policyPresent: false, answeringMode: "local", cloudAuthority: "removed",
      macAuthority: "preserved", source: "default", revision: 0, defaultCloudFirstIsRoutingAuthority: false },
  }],
  "fixtures/off-stale-taken-live-term-resets.case.json": ["policy.off.case", "accept", {
    caseId: "off_stale_taken_live_term_resets", savedPolicy: true, cloudEnabled: true, liveCloudTerm: true, currentAnsweringMode: "cloud",
    cloudBusy: false, takenUnderLiveTerm: false, staleTaken: true, macTerm: true,
    expected: { outcome: "reset", policyPresent: false, answeringMode: "local", cloudAuthority: "removed",
      macAuthority: "preserved", source: "default", revision: 0, defaultCloudFirstIsRoutingAuthority: false },
  }],
  "fixtures/off-disabled-cloud-busy-local.case.json": ["policy.off.case", "accept", {
    caseId: "off_disabled_cloud_busy_local", savedPolicy: true, cloudEnabled: false, liveCloudTerm: true, currentAnsweringMode: "local",
    cloudBusy: true, takenUnderLiveTerm: false, staleTaken: false, macTerm: true,
    expected: { outcome: "queue_busy", policyPresent: true, answeringMode: "local", cloudAuthority: "preserved",
      macAuthority: "preserved", source: "saved", revision: 2, defaultCloudFirstIsRoutingAuthority: false },
  }],
  "fixtures/mode-cloud-enabled.case.json": ["policy.mode.case", "accept", {
    caseId: "mode_cloud_enabled", cloudEnabled: true, liveCloudTurn: false, currentMode: "local",
    expectedMode: "cloud", deferred: false,
  }],
  "fixtures/mode-cloud-disabled.case.json": ["policy.mode.case", "accept", {
    caseId: "mode_cloud_disabled", cloudEnabled: false, liveCloudTurn: false, currentMode: "cloud",
    expectedMode: "local", deferred: false,
  }],
  "fixtures/mode-cloud-disabled-live.case.json": ["policy.mode.case", "accept", {
    caseId: "mode_cloud_disabled_live", cloudEnabled: false, liveCloudTurn: true, currentMode: "cloud",
    expectedMode: "cloud", deferred: true,
  }],
  "fixtures/selection-default-cloud.case.json": ["selection.case", "accept", {
    caseId: "default_cloud_first", policy: defaultPolicy,
    inventory: {
      cloud: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macA]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macB]: { authority: "valid", eligible: false, stable: false, activity: "idle" },
    }, current: null, activeTurn: false,
    expected: { action: "acquire", desired: "cloud", reason: "policy_first" },
  }],
  "fixtures/selection-saved-local.case.json": ["selection.case", "accept", {
    caseId: "saved_local_first", policy: savedPolicy,
    inventory: {
      cloud: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macA]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macB]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
    }, current: null, activeTurn: false,
    expected: { action: "acquire", desired: macA, reason: "policy_first" },
  }],
  "fixtures/selection-active-turn-retained.case.json": ["selection.case", "accept", {
    caseId: "active_turn_retained", policy: savedPolicy,
    inventory: {
      cloud: { authority: "valid", eligible: true, stable: true, activity: "working" },
      [macA]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macB]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
    }, current: "cloud", activeTurn: true,
    expected: { action: "retain", desired: "cloud", reason: "active_turn" },
  }],
  "fixtures/selection-idle-yield.case.json": ["selection.case", "accept", {
    caseId: "idle_holder_yields", policy: savedPolicy,
    inventory: {
      cloud: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macA]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macB]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
    }, current: "cloud", activeTurn: false,
    expected: { action: "yield", desired: macA, reason: "higher_priority" },
  }],
  "fixtures/selection-all-disabled.case.json": ["selection.case", "accept", {
    caseId: "all_disabled", policy: {
      profile: "atum.execution-policy/1", agentPrincipal: agent, revision: 3, source: "saved",
      order: ["cloud", macA], disabled: ["cloud", macA],
    }, inventory: {
      cloud: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macA]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
    }, current: null, activeTurn: false,
    expected: { action: "pause", desired: null, reason: "all_disabled" },
  }],
  "fixtures/selection-no-eligible.case.json": ["selection.case", "accept", {
    caseId: "no_eligible_destination", policy: defaultPolicy,
    inventory: {
      cloud: { authority: "valid", eligible: false, stable: true, activity: "idle" },
      [macA]: { authority: "valid", eligible: true, stable: false, activity: "idle" },
      [macB]: { authority: "valid", eligible: true, stable: true, activity: "busy" },
    }, current: null, activeTurn: false,
    expected: { action: "wait", desired: null, reason: "no_eligible" },
  }],
  "fixtures/selection-current-preferred.case.json": ["selection.case", "accept", {
    caseId: "current_preferred", policy: savedPolicy,
    inventory: {
      cloud: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macA]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macB]: { authority: "valid", eligible: false, stable: true, activity: "idle" },
    }, current: macA, activeTurn: false,
    expected: { action: "retain", desired: macA, reason: "current_preferred" },
  }],
  "fixtures/selection-working-not-acquirable.case.json": ["selection.case", "accept", {
    caseId: "working_not_acquirable", policy: defaultPolicy,
    inventory: {
      cloud: { authority: "valid", eligible: true, stable: true, activity: "working" },
      [macA]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macB]: { authority: "valid", eligible: true, stable: true, activity: "busy" },
    }, current: null, activeTurn: false,
    expected: { action: "acquire", desired: macA, reason: "policy_first" },
  }],
  "fixtures/selection-authority-lost.case.json": ["selection.case", "accept", {
    caseId: "authority_lost_stops", policy: savedPolicy,
    inventory: {
      cloud: { authority: "lost", eligible: false, stable: true, activity: "working" },
      [macA]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
      [macB]: { authority: "valid", eligible: true, stable: true, activity: "idle" },
    }, current: "cloud", activeTurn: true,
    expected: { action: "stop", desired: null, reason: "authority_lost" },
  }],
  "fixtures/validation-cloud-required.case.json": ["validation.case", "accept", {
    caseId: "cloud_required", subject: "policy.snapshot", accepted: false, violation: "cloud_required",
    value: { profile: "atum.execution-policy/1", agentPrincipal: agent, revision: 1, source: "saved", order: [macA], disabled: [] },
  }],
  "fixtures/validation-disabled-subset.case.json": ["validation.case", "accept", {
    caseId: "disabled_subset", subject: "policy.snapshot", accepted: false, violation: "disabled_subset",
    value: { ...savedPolicy, disabled: [macB, "mac:55555555-5555-4555-8555-555555555555"] },
  }],
  "fixtures/validation-default-revision.case.json": ["validation.case", "accept", {
    caseId: "default_revision", subject: "policy.snapshot", accepted: false, violation: "revision_source",
    value: { ...defaultPolicy, revision: 5 },
  }],
  "fixtures/validation-saved-revision.case.json": ["validation.case", "accept", {
    caseId: "saved_revision", subject: "policy.snapshot", accepted: false, violation: "revision_source",
    value: { ...savedPolicy, revision: 0 },
  }],
  "fixtures/validation-future-observation.case.json": ["validation.case", "accept", {
    caseId: "future_observation", subject: "status.snapshot", accepted: false, violation: "future_observation",
    value: {
      profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 0, asOf: 100,
      state: "idle", current: null, desired: "cloud", order: ["cloud"], disabled: [],
      destinations: { cloud: { state: "ready", observedAt: 101 } },
    },
  }],
  "fixtures/validation-paused-holder.case.json": ["validation.case", "accept", {
    caseId: "paused_holder", subject: "status.snapshot", accepted: false, violation: "status_coherence",
    value: {
      profile: "atum.execution-status/1", agentPrincipal: agent, policyRevision: 1, asOf: 100,
      state: "paused", current: "cloud", desired: null, order: ["cloud"], disabled: ["cloud"],
      destinations: { cloud: { state: "disabled", reason: "owner_disabled", observedAt: 99 } },
    },
  }],
  "fixtures/validation-inventory-mismatch.case.json": ["validation.case", "accept", {
    caseId: "inventory_mismatch", subject: "selection.input", accepted: false, violation: "inventory_mismatch",
    value: {
      policy: defaultPolicy,
      inventory: { cloud: { authority: "valid", eligible: true, stable: true, activity: "idle" } },
      current: null, activeTurn: false,
    },
  }],
};

const packFiles = ["README.md", "contract.json", ...Object.keys(fixtures)].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
const contract = {
  contract_id: "atum.execution-policy", version: 1, status: "frozen", pack_files: packFiles,
  row: "H-F / U13-MACHINES: owner-controlled per-agent executor order and enablement",
  amendment: {
    previous_sha256: "310e50b8d5278619def8037127983b4e03d4a076122ee02162092d98e1984bbc",
    rule: "additive Contract 6 amendment: existing message profiles and fixtures remain unchanged; add DELETE off request, queue_busy, semantic cases, and capability gating",
  },
  supersedes: {
    "atum.cloud-execution/1.1 A1-A2": "answering mode is no longer a permanent cloud-versus-local partition",
    "spec/cloud-local-preference/v1": "surface preference is replaced by owner-saved order over one existing lease",
  },
  routes: {
    "GET /api/matrix/v1/agents/{agentPrincipal}/execution-policy": { status: "planned", auth: "owner", response: "policy.snapshot" },
    "PUT /api/matrix/v1/agents/{agentPrincipal}/execution-policy": { status: "planned", auth: "owner", request: "policy.update.request", response: "policy.snapshot" },
    "DELETE /api/matrix/v1/agents/{agentPrincipal}/execution-policy": { status: "planned", auth: "owner", request: "policy.off.request", response: "policy.snapshot", capability: "OPTIONS advertises DELETE only when this same route gate is enabled" },
    "OPTIONS /api/matrix/v1/agents/{agentPrincipal}/execution-policy": { status: "planned", auth: "owner", response: "Allow includes DELETE if and only if the DELETE route is enabled" },
    "GET /api/matrix/v1/agents/{agentPrincipal}/execution-status": { status: "planned", auth: "owner", response: "status.snapshot" },
  },
  parameters: {
    maximum_destinations: 65,
    active_turn_policy: "finish_current_term_unless_stopped_or_authority_lost",
    write_effective_boundary: "before_next_claim",
  },
  types,
  semantic_rules: [
    { id: "cloud_required", rule: "policy order contains cloud exactly once" },
    { id: "disabled_subset", rule: "every disabled destination appears in order" },
    { id: "revision_source", rule: "default has revision 0; saved has revision at least 1" },
    { id: "future_observation", rule: "every status observation is at or before asOf" },
    { id: "status_coherence", rule: "status order, disabled set, current, desired and state describe one representable lease state" },
    { id: "inventory_mismatch", rule: "selection policy and provider inventory name the same destinations; activeTurn has one current holder" },
    { id: "off_live_cloud_turn", rule: "DELETE refuses unchanged with queue_busy only for a busy live cloud holder or a queue item taken under that live term; a stale taken row alone is not busy" },
    { id: "off_reset", rule: "successful DELETE removes the saved policy, watchdog holds, and idle cloud lease or attestation authority; preserves Mac terms; derives local answering mode; records the existing audit; and returns the default revision-0 snapshot" },
    { id: "answering_mode_derived", rule: "while a saved policy exists answering_mode is cloud when cloud is enabled and local when cloud is disabled; a live cloud turn defers the local flip until the next lease path" },
    { id: "default_snapshot_not_authority", rule: "after DELETE the default cloud-first order is inventory metadata, not authority to route the legacy-local agent to cloud" },
  ],
  off_switch: {
    identity: "owner bearer and route agent only; active human owner and active non-app agent; exact request body has requestId and expectedRevision",
    replay: "idempotent by owner requestId, route agent, and exact body; reuse for another agent or changed body is request_conflict; expectedRevision fences the current saved revision or zero when absent",
    no_policy: "valid revision-zero DELETE is a default no-op and never synthesizes cloud authority",
    success: "delete saved policy and watchdog holds; remove only idle cloud lease and attestation material; preserve active Mac terms; set answering_mode local; record existing answering audit; return default snapshot",
    capability: "OPTIONS and DELETE share one gate; never advertise DELETE while the route is inactive",
    activation: "contract only; production enablement requires explicit owner go",
  },
  directions: {
    owner_to_platform: { forbidden_fields: ["owner", "agentPrincipal", "revision", "source", "state", "current", "desired", "asOf", "observedAt", "*token*", "*secret*", "*credential*", "*authorization*"] },
    platform_to_owner: { forbidden_fields: ["owner", "executorId", "leaseToken", "*token*", "*secret*", "*credential*", "*authorization*"] },
    test_vector: { forbidden_fields: ["owner", "executorId", "leaseToken", "*token*", "*secret*", "*credential*", "*authorization*"] },
  },
  messages,
  invariants: [],
  state_machines: {},
  fixtures: Object.entries(fixtures).map(([file, [message, expect, _value, violation]]) => ({
    file, message, expect, ...(violation ? { violation } : {}),
  })),
};

const readme = `# \`atum.execution-policy/1\`: per-agent executor order and enablement

This is the H-F provider contract for the October 13 cloud-completion program.
It extends the existing Matrix executor, enrollment, lease, invocation and
presence authorities; it does not add a second scheduler or answering-mode
switch. The owner can order and enable the logical cloud destination and their
Macs independently for each agent. Exactly one existing lease still authorizes
answering.

Contract 6 amends the same profile in place from frozen pin
\`310e50b8d5278619def8037127983b4e03d4a076122ee02162092d98e1984bbc\`.
Existing message profiles and fixtures remain unchanged; the amendment adds only
the DELETE request, \`queue_busy\`, semantic vectors, and shared capability gate.

## Authority and identifiers

- The owner is derived from the authenticated bearer and the agent from the
  route. Neither is accepted in a write body.
- \`cloud\` is the one logical cloud destination. A Mac is
  \`mac:<deviceServiceId>\`, using the stable owner device-service UUID—not an
  executor UUID, lease token, Matrix credential or display name.
- The platform derives the destination inventory and refuses unknown, foreign,
  retired or changed inventory. A client can order and enable only the current
  owner/agent inventory.
- The wire carries one unique \`order\` array plus a unique \`disabled\` subset.
  This makes logical-destination uniqueness language-neutral; clients never
  reconcile duplicate objects or last-write-wins flags.
- \`requestId\` plus the complete body is the replay key. A same-body retry
  returns the accepted snapshot; another body is \`request_conflict\`.
  \`expectedRevision\` fences concurrent writes.

## Selection

An absent saved policy resolves to cloud first, then eligible Macs under the
existing presence rules. A saved policy is authoritative: the first enabled,
eligible and stable destination is desired. Offline, locked, busy, incompatible
or stale destinations are skipped, not silently made eligible. All-disabled is
a valid paused state and produces no claim.

A policy write applies before the next claim. It never deletes a busy lease.
An active turn finishes on its current term unless the owner explicitly stops it
or authority is lost. While such a turn drains, status remains \`working\` on the
current destination even when the new policy disables it; after release, an
all-disabled policy becomes \`paused\`. An idle lower-ranked holder enters the
explicit non-working \`yielding\` state, releases through the existing lease
fence, and only then may the higher-ranked destination acquire. Authority loss
returns \`stop/authority_lost\`: no other executor receives or replays that active
turn. There is no automatic replay after an uncertain dispatch. The selected
answering destination is separate from a tool's target computer.

Eligibility includes the destination's current model, Google/data, runtime,
entitlement and consent constraints. A local subscription remains local; the
platform reports incompatibility instead of copying a credential or silently
substituting a paid model. Group failover is not implied by this contract.

## DELETE off switch and derived compatibility mode

\`DELETE /api/matrix/v1/agents/{agentPrincipal}/execution-policy\` takes the
exact body \`{requestId, expectedRevision}\`. The owner comes only from the MAS
bearer and the active non-app agent only from the route. Replay is idempotent by
owner, request ID and exact body; a changed body is \`request_conflict\`, and
\`expectedRevision\` fences the saved revision or zero when no policy exists.

A live cloud term blocks DELETE only while its holder is busy or a queue item was
taken under that same live term. The route then returns \`queue_busy\` without a
write. A stale \`taken\` row whose term is gone does not block reset. Success
deletes the saved policy and watchdog holds, removes only idle cloud
lease/attestation authority,
preserves active Mac terms, sets the compatibility \`answering_mode\` to \`local\`,
records the existing answering audit, and returns the revision-zero default
snapshot. Deleting with no saved policy is the same default no-op and never
synthesizes cloud authority.

The replay key binds the route agent as well as the exact body. Reusing a
request ID for a different agent is \`request_conflict\`, not a replay.

While a saved policy exists, \`answering_mode\` is derived compatibility data:
cloud enabled means \`cloud\`; cloud disabled means \`local\`. A live cloud turn
defers a local flip until the next lease path. Selection authority is always the
saved policy plus lease, never \`answering_mode\`. After DELETE, the returned
default order may still list cloud first because it is current inventory/default
metadata; it is not authority to route the now-legacy-local agent to cloud.

\`OPTIONS\` and DELETE share one feature gate. \`Allow\` advertises \`DELETE\` only
when that same route is enabled, so a client never offers an inert off control.

## Status and privacy

\`atum.execution-status/1\` exposes only logical destinations, closed state and
reason codes, order, enablement and observation time. It never exposes executor
IDs, lease terms, credentials, provider detail, account IDs or prompt/message
content. Only the current holder can be \`working\`; while it drains for a higher
rank it is \`yielding/higher_priority\` (not working) and the desired destination
is explicit. An unreachable authority refuses a write rather than claiming it
succeeded.

## Cross-language semantic cases and errors

The generic pack checkers validate JSON shapes. The \`semantic_rules\` list and
\`validation.case\` fixtures are the normative cross-language rules they cannot
express as scalar path arithmetic: one cloud destination, disabled-subset,
source/revision pairing, observation time, coherent status, exact
policy/inventory membership, reset/busy behavior, and derived compatibility
mode. TypeScript is one reference implementation; SQL,
Swift, Python and other consumers must run the same cases and add their own
boundary proofs rather than copying TypeScript by inspection.

Feature errors use the existing Matrix envelope: \`matrix_400/invalid\`,
\`matrix_409/{request_conflict|revision_conflict|inventory_changed|queue_busy}\`, and
\`matrix_503/unavailable\`. The inventory and revision conflicts include the
current revision. Common authentication/ownership errors keep the surrounding
Matrix API's existing 401/403/404 forms.

## Rollout boundary

Every route in this pack is marked \`planned\`. This pack allocates no migration
and changes no production behavior. The
provider migration follows the active 0223 supplier in numeric order and must
replace functions from their actual then-current bodies. Platform implementation,
controller adoption and desktop rendering each need their own conformance proof
before activation. Enabling DELETE in production additionally requires the
owner's explicit go; freezing this pack is not that approval.

Run \`pnpm verify:execution-policy-contract\`.
`;

const files = new Map([
  ["README.md", Buffer.from(readme, "utf8")],
  ["contract.json", Buffer.from(json(contract), "utf8")],
  ...Object.entries(fixtures).map(([path, [, , value]]) => [path, Buffer.from(json(value), "utf8")]),
]);
const digest = packDigest(packFiles.map((path) => [path, files.get(path)]));
files.set("PINNED-SHA256", Buffer.from(`${digest}\n`, "utf8"));

let failed = false;
if (check) {
  for (const [path, body] of files) {
    const full = join(target, path);
    if (!existsSync(full) || !readFileSync(full).equals(body)) {
      console.error(`DRIFT ${path}`);
      failed = true;
    }
  }
  if (!failed) console.log(`OK spec/execution-policy/v1 (${files.size} files, sha256=${digest})`);
} else {
  rmSync(target, { recursive: true, force: true });
  for (const [path, body] of files) {
    const full = join(target, path);
    mkdirSync(dirname(full), { recursive: true });
    writeFileSync(full, body);
  }
  console.log(`WROTE spec/execution-policy/v1 (${files.size} files, sha256=${digest})`);
}

process.exit(failed ? 1 : 0);
