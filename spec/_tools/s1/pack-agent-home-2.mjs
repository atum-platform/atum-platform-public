// atum.agent-home/2 — mounted working home, sealed checkpoints and import-once migration.
import {
  CLOUD_COMMON_TYPES, DIRECTIONS, T, arr, binding, bool, constant, enumOf, epochs, fixture, int,
  machineFixture, meta, nullable, obj, oneOf, readme, ref, str,
} from "./cloud-computer-common.mjs";
import { b64uSha256, utf8 } from "./lib.mjs";

const DIR = "spec/agent-home/v2";

const TYPES = {
  ...CLOUD_COMMON_TYPES,
  home_binding: obj({ ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), computerId: ref("uuid"), homeId: ref("uuid"), diskId: ref("uuid") }),
  compatibility: obj({ homeFormat: int(2, 2), minimumExecutorVersion: ref("semver"), minimumControllerProtocol: int(3, 3), rollbackFloorGeneration: ref("epoch") }),
  mount_request: obj({ meta: ref("platform_meta"), binding: ref("home_binding"), epochs: ref("runtime_epochs"), expectedPlacementRevision: ref("epoch") }),
  mount_result: oneOf(
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("home_binding"), epochs: ref("runtime_epochs"), outcome: constant("mounted"),
      placementRevision: ref("epoch"), selectedGeneration: ref("epoch"), workingHome: obj({ mode: constant("mounted_read_write"), path: constant("/home/atum"), encrypted: constant(true) }), compatibility: ref("compatibility") }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("home_binding"), epochs: ref("runtime_epochs"),
      outcome: enumOf(["update_required", "binding_mismatch", "unavailable"]), placementRevision: ref("epoch"), selectedGeneration: ref("epoch"),
      workingHome: obj({ mode: constant("not_mounted"), path: constant("/home/atum"), encrypted: constant(true) }), compatibility: ref("compatibility") }),
  ),
  checkpoint_commit: obj({
    meta: ref("workload_meta"), binding: ref("home_binding"), epochs: ref("runtime_epochs"), generation: ref("epoch"),
    parentGeneration: ref("epoch"), manifestSha256: ref("sha256_hex"), reason: enumOf(["idle_stop", "job_checkpoint", "owner_requested", "migration"]),
  }),
  checkpoint_committed: obj({
    requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("home_binding"), generation: ref("epoch"),
    parentGeneration: ref("epoch"), manifestSha256: ref("sha256_hex"), sealed: constant(true), immutable: constant(true), writable: constant(false),
  }),
  placement_update: obj({
    meta: ref("platform_meta"), binding: ref("home_binding"), expectedPlacementRevision: ref("epoch"), nextPlacementRevision: ref("epoch"),
    selectedGeneration: ref("epoch"), previousRollbackFloorGeneration: ref("epoch"), rollbackFloorGeneration: ref("epoch"), generationSealed: constant(true),
    reason: enumOf(["checkpoint", "restore", "migration", "rollback"]), outcome: enumOf(["applied", "below_floor", "stale_revision"]),
  }),
  migration_import: obj({
    meta: ref("platform_meta"), binding: ref("home_binding"), migrationId: ref("uuid"), importKey: ref("b64u_sha256"),
    source: obj({ kind: enumOf(["mac_home", "legacy_cloud_home", "agent_commit_v1"]), deviceServiceId: ref("uuid"), homeIdentity: ref("uuid"),
      generation: ref("epoch"), manifestSha256: ref("sha256_hex"), format: int(1, 2) }),
    targetGeneration: ref("epoch"), minimumCompatibleExecutor: ref("semver"),
  }),
  migration_result: oneOf(
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("home_binding"), migrationId: ref("uuid"), importKey: ref("b64u_sha256"),
      outcome: constant("imported"), generation: ref("epoch"), manifestSha256: ref("sha256_hex"), placementRevision: ref("epoch") }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("home_binding"), migrationId: ref("uuid"), importKey: ref("b64u_sha256"),
      outcome: constant("already_imported"), generation: ref("epoch"), manifestSha256: ref("sha256_hex"), placementRevision: ref("epoch") }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("home_binding"), migrationId: ref("uuid"), importKey: ref("b64u_sha256"),
      outcome: enumOf(["refused", "failed_no_effect", "uncertain"]), reason: enumOf(["binding_mismatch", "source_changed", "executor_too_old", "placement_conflict", "effect_unknown"]) }),
  ),
  claim_compatibility: oneOf(
    obj({ binding: ref("home_binding"), migrated: bool, controllerProtocol: int(3, 9_007_199_254_740_991), executorVersion: ref("semver"),
      clientKind: enumOf(["desktop", "phone", "controller"]), outcome: constant("claimed") }),
    obj({ binding: ref("home_binding"), migrated: bool, controllerProtocol: int(1, 9_007_199_254_740_991), executorVersion: ref("semver"),
      clientKind: enumOf(["desktop", "phone", "controller"]), outcome: constant("update_required"),
      reason: enumOf(["old_controller", "old_client", "executor_too_old", "home_format_too_new"]) }),
  ),
  import_once_case: obj({
    request: ref("migration_import"), prior: nullable(obj({ importKey: ref("b64u_sha256"), generation: ref("epoch"), manifestSha256: ref("sha256_hex") })),
    nullValue: constant(null),
    expect: oneOf(
      obj({ outcome: constant("imported"), generation: ref("epoch") }),
      obj({ outcome: constant("already_imported"), generation: ref("epoch") }),
      obj({ outcome: constant("refused"), generation: constant(null), reason: enumOf(["key_mismatch", "manifest_mismatch"]) }),
    ),
  }),
};

const MESSAGES = {
  "home.mount.request": { direction: "controller_to_computer", schema: ref("mount_request") },
  "home.mount.result": { direction: "computer_to_controller", schema: ref("mount_result") },
  "checkpoint.commit": { direction: "computer_to_controller", schema: ref("checkpoint_commit") },
  "checkpoint.committed": { direction: "platform_internal", schema: ref("checkpoint_committed") },
  "home.placement.update": { direction: "controller_to_computer", schema: ref("placement_update") },
  "migration.import": { direction: "controller_to_computer", schema: ref("migration_import") },
  "migration.result": { direction: "computer_to_controller", schema: ref("migration_result") },
  "claim.compatibility": { direction: "platform_internal", schema: ref("claim_compatibility") },
  "case.import_once": { direction: "conformance", schema: ref("import_once_case") },
};

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, required: true, ...extra });
const INVARIANTS = [
  inv("home.mount.expires_within_limit", "home.mount.request", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("checkpoint.commit.expires_within_limit", "checkpoint.commit", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("home.placement.expires_within_limit", "home.placement.update", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("migration.import.expires_within_limit", "migration.import", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("checkpoint.parent_precedes_generation", "checkpoint.commit", "le", "parentGeneration", ["generation"], { offset: -1 }),
  inv("committed.parent_precedes_generation", "checkpoint.committed", "le", "parentGeneration", ["generation"], { offset: -1 }),
  inv("mount.mounted_at_or_above_floor", "home.mount.result", "le", "compatibility.rollbackFloorGeneration", ["selectedGeneration"], { when: { path: "outcome", equals: "mounted" } }),
  inv("placement.revision_advances", "home.placement.update", "eq", "nextPlacementRevision", ["expectedPlacementRevision"], { offset: 1,
    when: { path: "outcome", equals: "applied" } }),
  inv("placement.applied_at_or_above_floor", "home.placement.update", "le", "rollbackFloorGeneration", ["selectedGeneration"], { when: { path: "outcome", equals: "applied" } }),
  inv("placement.floor_never_decreases", "home.placement.update", "le", "previousRollbackFloorGeneration", ["rollbackFloorGeneration"]),
  inv("placement.below_floor_is_below", "home.placement.update", "le", "selectedGeneration", ["rollbackFloorGeneration"], { offset: -1,
    when: { path: "outcome", equals: "below_floor" } }),
  { id: "migration.import_key.derived", message: "migration.import", op: "sha256_b64u_join", output: "importKey",
    prefix: "atum.agent-home.v2.import\0", separator: "\0", parts: ["source.deviceServiceId", "source.homeIdentity", "source.generation"], required: true },
  { id: "import_once.imported_key_derived", message: "case.import_once", op: "sha256_b64u_join", output: "request.importKey",
    prefix: "atum.agent-home.v2.import\0", separator: "\0", parts: ["request.source.deviceServiceId", "request.source.homeIdentity", "request.source.generation"],
    when: { path: "expect.outcome", equals: "imported" }, required: true },
  { id: "import_once.replay_key_derived", message: "case.import_once", op: "sha256_b64u_join", output: "request.importKey",
    prefix: "atum.agent-home.v2.import\0", separator: "\0", parts: ["request.source.deviceServiceId", "request.source.homeIdentity", "request.source.generation"],
    when: { path: "expect.outcome", equals: "already_imported" }, required: true },
  inv("import_once.first_has_no_prior", "case.import_once", "same", "prior", "nullValue", { when: { path: "expect.outcome", equals: "imported" } }),
  inv("import_once.same_key", "case.import_once", "same", "request.importKey", "prior.importKey", { when: { path: "expect.outcome", equals: "already_imported" } }),
  inv("import_once.same_manifest", "case.import_once", "same", "request.source.manifestSha256", "prior.manifestSha256", { when: { path: "expect.outcome", equals: "already_imported" } }),
  inv("import_once.same_generation", "case.import_once", "same", "expect.generation", "prior.generation", { when: { path: "expect.outcome", equals: "already_imported" } }),
  inv("import_once.refused_key_mismatch", "case.import_once", "not_same", "request.importKey", "prior.importKey", { when: { path: "expect.reason", equals: "key_mismatch" } }),
  inv("import_once.refused_manifest_mismatch", "case.import_once", "not_same", "request.source.manifestSha256", "prior.manifestSha256", { when: { path: "expect.reason", equals: "manifest_mismatch" } }),
];

const MACHINES = {
  working_home: {
    states: ["unmounted", "mounting", "mounted", "read_only", "unavailable"], initial: ["unmounted", "unavailable"], terminal: [],
    transitions: [
      ["unmounted", "mounting", "mount_requested"], ["mounting", "mounted", "binding_and_placement_verified"],
      ["mounting", "unavailable", "mount_failed"], ["mounted", "read_only", "lease_fenced"],
      ["read_only", "unmounted", "runtime_stopped"], ["mounted", "unmounted", "clean_unmount"], ["unavailable", "unmounted", "storage_repaired"],
    ],
  },
  checkpoint: {
    states: ["working", "committing", "sealed", "rejected"], initial: ["working"], terminal: ["sealed", "rejected"],
    transitions: [
      ["working", "committing", "commit_requested"], ["committing", "sealed", "manifest_verified"],
      ["committing", "rejected", "verification_failed"],
    ],
  },
  migration: {
    states: ["absent", "importing", "imported", "failed_no_effect", "uncertain"], initial: ["absent"], terminal: ["imported", "failed_no_effect"],
    transitions: [
      ["absent", "importing", "import_admitted"], ["importing", "imported", "placement_updated"],
      ["importing", "failed_no_effect", "failed_before_effect"], ["importing", "uncertain", "effect_unknown"],
      ["uncertain", "imported", "reconciled_imported"], ["uncertain", "failed_no_effect", "reconciled_no_effect"],
    ],
  },
};

const homeBinding = () => ({ ...binding(), homeId: T.generationId, diskId: T.diskId });
const importSource = () => ({ kind: "agent_commit_v1", deviceServiceId: "dddddddd-dddd-4ddd-8ddd-dddddddddddd",
  homeIdentity: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", generation: 12, manifestSha256: T.sha256, format: 1 });
const deriveImportKey = (source) => b64uSha256(utf8(`atum.agent-home.v2.import\0${source.deviceServiceId}\0${source.homeIdentity}\0${source.generation}`));
const importRequest = () => ({
  meta: meta(), binding: homeBinding(), migrationId: T.migrationId, importKey: deriveImportKey(importSource()),
  source: importSource(),
  targetGeneration: 20, minimumCompatibleExecutor: "2.0.0",
});

const fx = {
  "fixtures/home.mount.request.json": fixture("home.mount.request", { meta: meta(), binding: homeBinding(), epochs: epochs(), expectedPlacementRevision: 9 }),
  "fixtures/home.mount.result.json": fixture("home.mount.result", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), epochs: epochs(), outcome: "mounted", placementRevision: 9,
    selectedGeneration: 12, workingHome: { mode: "mounted_read_write", path: "/home/atum", encrypted: true },
    compatibility: { homeFormat: 2, minimumExecutorVersion: "2.0.0", minimumControllerProtocol: 3, rollbackFloorGeneration: 10 },
  }),
  "fixtures/checkpoint.commit.json": fixture("checkpoint.commit", {
    meta: meta({ signer: "cloud_workload" }), binding: homeBinding(), epochs: epochs(), generation: 13, parentGeneration: 12,
    manifestSha256: T.sha256, reason: "idle_stop",
  }),
  "fixtures/checkpoint.committed.json": fixture("checkpoint.committed", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), generation: 13, parentGeneration: 12,
    manifestSha256: T.sha256, sealed: true, immutable: true, writable: false,
  }),
  "fixtures/home.placement.update.json": fixture("home.placement.update", {
    meta: meta(), binding: homeBinding(), expectedPlacementRevision: 9, nextPlacementRevision: 10, selectedGeneration: 13,
    previousRollbackFloorGeneration: 10, rollbackFloorGeneration: 10, generationSealed: true, reason: "checkpoint", outcome: "applied",
  }),
  "fixtures/migration.import.json": fixture("migration.import", importRequest()),
  "fixtures/migration.result.imported.json": fixture("migration.result", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), migrationId: T.migrationId, importKey: importRequest().importKey,
    outcome: "imported", generation: 20, manifestSha256: T.sha256, placementRevision: 11,
  }),
  "fixtures/migration.result.already-imported.json": fixture("migration.result", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), migrationId: T.migrationId, importKey: importRequest().importKey,
    outcome: "already_imported", generation: 20, manifestSha256: T.sha256, placementRevision: 11,
  }),
  "fixtures/claim.compatibility.claimed.json": fixture("claim.compatibility", {
    binding: homeBinding(), migrated: true, controllerProtocol: 3, executorVersion: "2.0.0", clientKind: "controller", outcome: "claimed",
  }),
  "fixtures/claim.compatibility.update-required.json": fixture("claim.compatibility", {
    binding: homeBinding(), migrated: true, controllerProtocol: 1, executorVersion: "1.9.0", clientKind: "desktop",
    outcome: "update_required", reason: "old_client",
  }),
  "fixtures/home.placement.rollback.json": fixture("home.placement.update", {
    meta: meta(), binding: homeBinding(), expectedPlacementRevision: 10, nextPlacementRevision: 11, selectedGeneration: 11,
    previousRollbackFloorGeneration: 10, rollbackFloorGeneration: 10, generationSealed: true, reason: "rollback", outcome: "applied",
  }),
  "fixtures/import-once.first.json": fixture("case.import_once", {
    request: importRequest(), prior: null, nullValue: null, expect: { outcome: "imported", generation: 20 },
  }),
  "fixtures/import-once.replay.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: importRequest().importKey, generation: 20, manifestSha256: T.sha256 },
    nullValue: null, expect: { outcome: "already_imported", generation: 20 },
  }),
  "fixtures/import-once.refused-key.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: "Z".repeat(43), generation: 20, manifestSha256: T.sha256 }, nullValue: null,
    expect: { outcome: "refused", generation: null, reason: "key_mismatch" },
  }),
  "fixtures/import-once.refused-manifest.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: importRequest().importKey, generation: 20, manifestSha256: "e".repeat(64) }, nullValue: null,
    expect: { outcome: "refused", generation: null, reason: "manifest_mismatch" },
  }),
  "fixtures/reject-checkpoint-writable.json": fixture("checkpoint.committed", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), generation: 13, parentGeneration: 12,
    manifestSha256: T.sha256, sealed: true, immutable: true, writable: true,
  }, "reject", "const"),
  "fixtures/reject-home-mount-window.json": fixture("home.mount.request", {
    meta: meta({ expiresAt: T.now + 7_200_001 }), binding: homeBinding(), epochs: epochs(), expectedPlacementRevision: 9,
  }, "reject", "invariant"),
  "fixtures/reject-checkpoint-window.json": fixture("checkpoint.commit", {
    meta: meta({ signer: "cloud_workload", expiresAt: T.now + 7_200_001 }), binding: homeBinding(), epochs: epochs(), generation: 13,
    parentGeneration: 12, manifestSha256: T.sha256, reason: "idle_stop",
  }, "reject", "invariant"),
  "fixtures/reject-placement-window.json": fixture("home.placement.update", {
    meta: meta({ expiresAt: T.now + 7_200_001 }), binding: homeBinding(), expectedPlacementRevision: 9, nextPlacementRevision: 10,
    selectedGeneration: 13, previousRollbackFloorGeneration: 10, rollbackFloorGeneration: 10, generationSealed: true, reason: "checkpoint", outcome: "applied",
  }, "reject", "invariant"),
  "fixtures/reject-migration-window.json": fixture("migration.import", {
    ...importRequest(), meta: meta({ expiresAt: T.now + 7_200_001 }),
  }, "reject", "invariant"),
  "fixtures/reject-placement-skips-revision.json": fixture("home.placement.update", {
    meta: meta(), binding: homeBinding(), expectedPlacementRevision: 9, nextPlacementRevision: 11, selectedGeneration: 13,
    previousRollbackFloorGeneration: 10, rollbackFloorGeneration: 10, generationSealed: true, reason: "checkpoint", outcome: "applied",
  }, "reject", "invariant"),
  "fixtures/reject-checkpoint-parent.json": fixture("checkpoint.commit", {
    meta: meta({ signer: "cloud_workload" }), binding: homeBinding(), epochs: epochs(), generation: 13, parentGeneration: 13,
    manifestSha256: T.sha256, reason: "idle_stop",
  }, "reject", "invariant"),
  "fixtures/reject-checkpoint-committed-parent.json": fixture("checkpoint.committed", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), generation: 13, parentGeneration: 13,
    manifestSha256: T.sha256, sealed: true, immutable: true, writable: false,
  }, "reject", "invariant"),
  "fixtures/reject-rollback-below-floor-as-applied.json": fixture("home.placement.update", {
    meta: meta(), binding: homeBinding(), expectedPlacementRevision: 10, nextPlacementRevision: 11, selectedGeneration: 9,
    previousRollbackFloorGeneration: 10, rollbackFloorGeneration: 10, generationSealed: true, reason: "rollback", outcome: "applied",
  }, "reject", "invariant"),
  "fixtures/reject-below-floor-at-floor.json": fixture("home.placement.update", {
    meta: meta(), binding: homeBinding(), expectedPlacementRevision: 10, nextPlacementRevision: 10, selectedGeneration: 10,
    previousRollbackFloorGeneration: 10, rollbackFloorGeneration: 10, generationSealed: true, reason: "rollback", outcome: "below_floor",
  }, "reject", "invariant"),
  "fixtures/reject-placement-lowers-floor.json": fixture("home.placement.update", {
    meta: meta(), binding: homeBinding(), expectedPlacementRevision: 10, nextPlacementRevision: 11, selectedGeneration: 9,
    previousRollbackFloorGeneration: 10, rollbackFloorGeneration: 9, generationSealed: true, reason: "rollback", outcome: "applied",
  }, "reject", "invariant"),
  "fixtures/reject-import-replay-other-key.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: "Z".repeat(43), generation: 20, manifestSha256: T.sha256 },
    nullValue: null, expect: { outcome: "already_imported", generation: 20 },
  }, "reject", "invariant"),
  "fixtures/reject-import-replay-other-generation.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: importRequest().importKey, generation: 19, manifestSha256: T.sha256 },
    nullValue: null, expect: { outcome: "already_imported", generation: 20 },
  }, "reject", "invariant"),
  "fixtures/reject-import-replay-other-manifest.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: importRequest().importKey, generation: 20, manifestSha256: "e".repeat(64) },
    nullValue: null, expect: { outcome: "already_imported", generation: 20 },
  }, "reject", "invariant"),
  "fixtures/reject-import-key-derivation.json": fixture("migration.import", {
    ...importRequest(), importKey: "Z".repeat(43),
  }, "reject", "invariant"),
  "fixtures/reject-import-case-key-derivation.json": fixture("case.import_once", {
    request: { ...importRequest(), importKey: "Z".repeat(43) }, prior: null, nullValue: null,
    expect: { outcome: "imported", generation: 20 },
  }, "reject", "invariant"),
  "fixtures/reject-import-replay-key-derivation.json": fixture("case.import_once", {
    request: { ...importRequest(), importKey: "Z".repeat(43) }, prior: { importKey: "Z".repeat(43), generation: 20, manifestSha256: T.sha256 },
    nullValue: null, expect: { outcome: "already_imported", generation: 20 },
  }, "reject", "invariant"),
  "fixtures/reject-refused-key-with-same-key.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: importRequest().importKey, generation: 20, manifestSha256: T.sha256 }, nullValue: null,
    expect: { outcome: "refused", generation: null, reason: "key_mismatch" },
  }, "reject", "invariant"),
  "fixtures/reject-refused-manifest-with-same-manifest.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: importRequest().importKey, generation: 20, manifestSha256: T.sha256 }, nullValue: null,
    expect: { outcome: "refused", generation: null, reason: "manifest_mismatch" },
  }, "reject", "invariant"),
  "fixtures/reject-double-import.json": fixture("case.import_once", {
    request: importRequest(), prior: { importKey: importRequest().importKey, generation: 20, manifestSha256: T.sha256 },
    nullValue: null, expect: { outcome: "imported", generation: 20 },
  }, "reject", "invariant"),
  "fixtures/reject-home-unencrypted.json": fixture("home.mount.result", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), epochs: epochs(), outcome: "mounted", placementRevision: 9,
    selectedGeneration: 12, workingHome: { mode: "mounted_read_write", path: "/home/atum", encrypted: false },
    compatibility: { homeFormat: 2, minimumExecutorVersion: "2.0.0", minimumControllerProtocol: 3, rollbackFloorGeneration: 10 },
  }, "reject", "variant"),
  "fixtures/reject-binding-mismatch-mounted-rw.json": fixture("home.mount.result", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), epochs: epochs(), outcome: "binding_mismatch", placementRevision: 9,
    selectedGeneration: 12, workingHome: { mode: "mounted_read_write", path: "/home/atum", encrypted: true },
    compatibility: { homeFormat: 2, minimumExecutorVersion: "2.0.0", minimumControllerProtocol: 3, rollbackFloorGeneration: 10 },
  }, "reject", "variant"),
  "fixtures/reject-update-required-mounted-rw.json": fixture("home.mount.result", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), epochs: epochs(), outcome: "update_required", placementRevision: 9,
    selectedGeneration: 12, workingHome: { mode: "mounted_read_write", path: "/home/atum", encrypted: true },
    compatibility: { homeFormat: 2, minimumExecutorVersion: "2.0.0", minimumControllerProtocol: 3, rollbackFloorGeneration: 10 },
  }, "reject", "variant"),
  "fixtures/reject-mounted-below-floor.json": fixture("home.mount.result", {
    requestId: T.requestId, commandId: T.commandId, binding: homeBinding(), epochs: epochs(), outcome: "mounted", placementRevision: 9,
    selectedGeneration: 9, workingHome: { mode: "mounted_read_write", path: "/home/atum", encrypted: true },
    compatibility: { homeFormat: 2, minimumExecutorVersion: "2.0.0", minimumControllerProtocol: 3, rollbackFloorGeneration: 10 },
  }, "reject", "invariant"),
  "fixtures/reject-home-mount-wrong-signer.json": fixture("home.mount.request", {
    meta: meta({ signer: "cloud_workload" }), binding: homeBinding(), epochs: epochs(), expectedPlacementRevision: 9,
  }, "reject", "const"),
  "fixtures/reject-checkpoint-wrong-signer.json": fixture("checkpoint.commit", {
    meta: meta({ signer: "platform_controller" }), binding: homeBinding(), epochs: epochs(), generation: 13, parentGeneration: 12,
    manifestSha256: T.sha256, reason: "idle_stop",
  }, "reject", "const"),
  "fixtures/reject-placement-wrong-signer.json": fixture("home.placement.update", {
    meta: meta({ signer: "cloud_workload" }), binding: homeBinding(), expectedPlacementRevision: 9, nextPlacementRevision: 10, selectedGeneration: 13,
    previousRollbackFloorGeneration: 10, rollbackFloorGeneration: 10, generationSealed: true, reason: "checkpoint", outcome: "applied",
  }, "reject", "const"),
  "fixtures/reject-migration-wrong-signer.json": fixture("migration.import", {
    ...importRequest(), meta: meta({ signer: "owner_client" }),
  }, "reject", "const"),
  "fixtures/working-home.sequence.json": machineFixture("working_home", { steps: [
    { from: "unmounted", to: "mounting", event: "mount_requested" }, { from: "mounting", to: "mounted", event: "binding_and_placement_verified" },
    { from: "mounted", to: "read_only", event: "lease_fenced" }, { from: "read_only", to: "unmounted", event: "runtime_stopped" },
  ] }),
  "fixtures/checkpoint.sequence.json": machineFixture("checkpoint", { steps: [
    { from: "working", to: "committing", event: "commit_requested" }, { from: "committing", to: "sealed", event: "manifest_verified" },
  ] }),
  "fixtures/migration.sequence.json": machineFixture("migration", { steps: [
    { from: "absent", to: "importing", event: "import_admitted" }, { from: "importing", to: "imported", event: "placement_updated" },
  ] }),
  "fixtures/migration.reconcile.sequence.json": machineFixture("migration", { steps: [
    { from: "absent", to: "importing", event: "import_admitted" }, { from: "importing", to: "uncertain", event: "effect_unknown" },
    { from: "uncertain", to: "imported", event: "reconciled_imported" },
  ] }),
  "fixtures/reject-working-home-direct-mount.sequence.json": machineFixture("working_home", { steps: [
    { from: "unmounted", to: "mounted", event: "binding_and_placement_verified" },
  ] }, "reject", "transition"),
  "fixtures/reject-checkpoint-reopen-sealed.sequence.json": machineFixture("checkpoint", { steps: [
    { from: "working", to: "committing", event: "commit_requested" }, { from: "committing", to: "sealed", event: "manifest_verified" },
    { from: "sealed", to: "committing", event: "commit_requested" },
  ] }, "reject", "transition"),
  "fixtures/reject-migration-double-import.sequence.json": machineFixture("migration", { steps: [
    { from: "absent", to: "importing", event: "import_admitted" }, { from: "importing", to: "imported", event: "placement_updated" },
    { from: "imported", to: "importing", event: "import_admitted" },
  ] }, "reject", "transition"),
};

export function buildAgentHome2({ base }) {
  const device = base("spec/device-service/v3");
  const execution = base("spec/cloud-execution/v2");
  const contract = {
    contract_id: "atum.agent-home", version: 2, status: "frozen",
    require_reject_per_invariant: true, require_illegal_transition_per_machine: true,
    dependencies: [
      { contract: "atum.device-service/3", path: "spec/device-service/v3", sha256: device.digest },
      { contract: "atum.cloud-execution/2", path: "spec/cloud-execution/v2", sha256: execution.digest },
    ],
    row: "Phase 1 mounted working home and immutable recovery generations",
    homeModel: {
      working: "one encrypted, mounted, writable home bound to owner/agent/computer/disk",
      recovery: "sealed generations are immutable; the one platform placement record carries selectedGeneration and changes by placementRevision",
      migration: "one import key has one terminal generation; replay returns already_imported and never imports twice",
      generationLineage: "v1.x agent.commit generations and v2 sealed checkpoints are the same monotonic generation lineage; existing state is imported once, never renumbered into a parallel lineage",
      importKeyDerivation: "base64url(sha256(utf8('atum.agent-home.v2.import\\0' + deviceServiceId + '\\0' + homeIdentity + '\\0' + generation)))",
      processMemory: "not a checkpoint format",
    },
    compatibility: {
      minimumDeviceProtocol: 3, minimumHomeFormat: 2, rollbackFloor: "declared per home",
      oldControllerMigratedAgent: "claim_denied", oldClient: "update_required",
    },
    signing: {
      inheritedFrom: "atum.device-service/3", domain: "atum.device-service.v3\\u0000",
      admission: "same pinned-key, commandId/nonce replay, owner/agent/computer binding and expiry rules as device-service/3",
      signers: { "home.mount.request": ["platform_controller"], "checkpoint.commit": ["cloud_workload"],
        "home.placement.update": ["platform_controller"], "migration.import": ["platform_controller"] },
    },
    types: TYPES, directions: DIRECTIONS, messages: MESSAGES, invariants: INVARIANTS, state_machines: MACHINES,
  };
  return {
    dir: DIR, contract, fixtures: fx,
    readme: readme("atum.agent-home", 2, `
This major replaces archive-as-home semantics with one encrypted working home mounted read/write on
the agent's stable cloud computer. The binding includes owner, agent, computer, home and disk; a
mismatch never mounts. Sealed generations are immutable recovery checkpoints, not another writable
home. The one platform placement record carries \`selectedGeneration\` and is CAS-versioned by
\`placementRevision\`; there is no separate pointer or pointer revision. Rollback is a placement update
to an older sealed generation at or above the floor.

Each checkpoint declares its parent and manifest. Home compatibility and the placement record declare
the format, minimum executor and monotonic rollback floor. The floor prevents selecting a generation
whose format or runtime can no longer be safely served. No
process-memory checkpoint is valid home state.

Migration is import-once. The v1.x \`agent.commit\` generations and v2 sealed checkpoints are the same
generation lineage. The import key is derived from source home identity plus source generation and can
create exactly one generation and placement result;
a replay returns \`already_imported\` with the same generation. A mismatched replay is refused, and
an ambiguous effect stays \`uncertain\`. Controllers below device protocol 3 cannot claim a migrated
agent. Old desktop and phone clients receive \`update_required\` instead of an empty or fabricated
home.
`),
  };
}
