// atum.cloud-execution/2 — persistent per-agent cloud computers and host enforcement.
import {
  CLOUD_COMMON_TYPES, DIRECTIONS, T, arr, binding, bool, constant, enumOf, epochs, fixture, int,
  machineFixture, meta, nullable, obj, oneOf, readme, ref, str, tuple,
} from "./cloud-computer-common.mjs";

const DIR = "spec/cloud-execution/v2";
const RUNTIME_STATES = ["asleep", "waking", "awake", "busy", "owner_controlling", "draining", "unavailable"];
const MAX_CREDENTIAL_TTL_MS = 7_200_000;
const BROWSER_SESSION_IDLE_RETENTION_MS = 7_776_000_000;
const eraseStep = (scope) => obj({ scope: constant(scope), outcome: constant("erased"), erasedAt: ref("timestamp_ms") });
const fenceStep = (order, action, outcome = enumOf(["completed", "failed"])) => obj({ order: constant(order), action: constant(action), outcome, detail: nullable(str(1, 512)) });

const TYPES = {
  ...CLOUD_COMMON_TYPES,
  runtime_state: enumOf(RUNTIME_STATES),
  computer_assignment: obj({
    binding: ref("owner_binding"), diskId: ref("uuid"), imageId: str(1, 255), placementRevision: ref("epoch"),
    selectedGeneration: ref("epoch"), rollbackFloorGeneration: ref("epoch"), minimumExecutorVersion: ref("semver"),
    logicalDisk: obj({ kind: constant("encrypted_sparse_image"), provider: str(1, 128), volumeClass: str(1, 128), onePerAgent: constant(true) }),
    runtime: obj({ name: str(1, 128), isolationClass: str(1, 128), sandboxed: constant(true), longLivedWhileAwake: constant(true) }),
  }),
  wake_request: obj({ meta: ref("platform_meta"), binding: ref("owner_binding"), expectedAttachmentEpoch: ref("epoch"), reason: enumOf(["turn", "durable_job", "owner_session", "pending_sync"]) }),
  runtime_status: obj({
    binding: ref("owner_binding"), epochs: ref("runtime_epochs"), state: ref("runtime_state"), imageId: str(1, 255),
    executorVersion: ref("semver"), capabilityRevision: ref("epoch"), lastTransitionAt: ref("timestamp_ms"),
  }),
  capability_refresh: obj({
    meta: ref("platform_meta"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), previousRevision: ref("epoch"),
    nextRevision: ref("epoch"), minimumExecutorVersion: ref("semver"),
    operations: arr(enumOf(["terminal", "files", "browser", "computer_use", "durable_jobs", "owner_watch", "owner_control"]), { min: 1, max: 7, unique: true }),
  }),
  idle_decision: oneOf(
    obj({ binding: ref("owner_binding"), epochs: ref("runtime_epochs"), decision: constant("stay_awake"),
      reason: enumOf(["turn", "owner_session", "durable_job", "pending_sync", "idle_window"]), observedAt: ref("timestamp_ms") }),
    obj({ binding: ref("owner_binding"), epochs: ref("runtime_epochs"), decision: constant("stop"), idleForMs: int(900_000, 9_007_199_254_740_991),
      inhibitors: obj({ turn: constant(false), ownerSession: constant(false), durableJob: constant(false), pendingSync: constant(false) }), observedAt: ref("timestamp_ms") }),
  ),
  watchdog_status: oneOf(
    obj({ binding: ref("owner_binding"), epochs: ref("runtime_epochs"), outcome: constant("valid"), leaseExpiresAt: ref("timestamp_ms"), observedAt: ref("timestamp_ms") }),
    obj({ binding: ref("owner_binding"), epochs: ref("runtime_epochs"), outcome: constant("fenced"), leaseExpiresAt: ref("timestamp_ms"), observedAt: ref("timestamp_ms"),
      actions: oneOf(
        tuple(fenceStep(1, "stop_input", constant("completed")), fenceStep(2, "remount_filesystem_read_only", constant("completed")),
          fenceStep(3, "terminate_runtime", constant("completed")), fenceStep(4, "release_host_lock", constant("completed"))),
        tuple(fenceStep(1, "stop_input"), fenceStep(2, "remount_filesystem_read_only"), fenceStep(3, "terminate_runtime"),
          fenceStep(4, "release_host_lock", constant("failed"))),
      ) }),
  ),
  mount_status: obj({
    binding: ref("owner_binding"), epochs: ref("runtime_epochs"), diskId: ref("uuid"), mountId: ref("uuid"),
    mountPath: constant("/home/atum"), mode: constant("read_write"), encrypted: constant(true), backingProvider: str(1, 128), backingClass: str(1, 128),
  }),
  attachment_fence: oneOf(
    obj({ binding: ref("owner_binding"), hostId: str(1, 255), expectedAttachmentEpoch: ref("epoch"), currentAttachmentEpoch: ref("epoch"),
      expectedRuntimeEpoch: ref("epoch"), currentRuntimeEpoch: ref("epoch"), hostLockHeld: constant(true), outcome: constant("accepted") }),
    obj({ binding: ref("owner_binding"), hostId: str(1, 255), expectedAttachmentEpoch: ref("epoch"), currentAttachmentEpoch: ref("epoch"),
      expectedRuntimeEpoch: ref("epoch"), currentRuntimeEpoch: ref("epoch"), hostLockHeld: bool, outcome: constant("fenced") }),
  ),
  recovery_record: obj({
    binding: ref("owner_binding"), previousRuntimeEpoch: ref("epoch"), runtimeEpoch: ref("epoch"), attachmentEpoch: ref("epoch"),
    phase: enumOf(["detected", "fenced", "mount_verified", "jobs_reconciled", "ready", "failed"]),
    jobDisposition: enumOf(["none", "recovering", "waiting_authority", "uncertain"]), checkpointGeneration: nullable(ref("epoch")),
  }),
  installer_request: obj({
    meta: ref("platform_meta"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), installerId: ref("uuid"),
    distribution: constant("debian"), release: str(1, 64, "[a-z0-9][a-z0-9.-]*"), suite: constant("main"),
    repositorySignature: obj({ scheme: enumOf(["openpgp", "sigstore"]), keyId: str(8, 256), verified: constant(true), provenanceUrl: str(8, 1024) }),
    packages: arr(str(1, 128, "[a-z0-9][a-z0-9+.-]*"), { min: 1, max: 64, unique: true }),
    execution: obj({ staged: constant(true), guestRootOnly: constant(true), egress: constant("approved_proxy"), hostRoot: constant(false) }),
  }),
  installer_activation: oneOf(
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), installerId: ref("uuid"),
      outcome: constant("activated"), layerId: ref("sha256_hex"), provenance: obj({ repository: constant("debian_main"), manifestSha256: ref("sha256_hex"), activatedAtomically: constant(true) }) }),
    obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), epochs: ref("runtime_epochs"), installerId: ref("uuid"),
      outcome: enumOf(["refused", "failed_no_effect", "uncertain"]), layerId: nullable(ref("sha256_hex")),
      provenance: obj({ repository: constant("debian_main"), manifestSha256: ref("sha256_hex"), activatedAtomically: bool }) }),
  ),
  credential_placement: oneOf(
    obj({ binding: ref("owner_binding"), epochs: ref("runtime_epochs"), kind: enumOf(["platform", "provider", "matrix", "drive", "connector"]),
      medium: constant("tmpfs"), durable: constant(false), injectedBy: constant("control_seam"),
      authorityScope: obj({ kind: enumOf(["turn", "job"]), id: ref("uuid") }), issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms") }),
    obj({ binding: ref("owner_binding"), epochs: ref("runtime_epochs"), kind: constant("browser_session"),
      medium: constant("encrypted_logical_disk"), durable: constant(true), exception: constant("retained_browser_session"),
      lastUsedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"),
      encryption: obj({ atRest: constant(true), scopedToComputer: constant(true), eraseOnAgentDeletion: constant(true), eraseOnAccountDeletion: constant(true) }) }),
  ),
  erase_request: obj({ meta: ref("platform_meta"), binding: ref("owner_binding"), scope: enumOf(["agent_deletion", "account_deletion"]), expectedPlacementRevision: ref("epoch") }),
  erase_receipt: obj({ requestId: ref("uuid"), commandId: ref("uuid"), binding: ref("owner_binding"), scope: enumOf(["agent_deletion", "account_deletion"]),
    outcome: constant("erased"), steps: tuple(eraseStep("per_agent_disk"), eraseStep("all_sealed_checkpoint_generations"), eraseStep("all_snapshots"), eraseStep("package_layers"), eraseStep("retained_browser_session_store")) }),
  restore_record: obj({ binding: ref("owner_binding"), sourceSnapshotId: ref("uuid"), restoredGeneration: ref("epoch"),
    browserSessionsOnRestore: enumOf(["excluded"]), freshBrowserSignInRequired: constant(true) }),
  browser_route: obj({
    binding: ref("owner_binding"), epochs: ref("runtime_epochs"), browser: constant("chromium"), display: constant("private_xvfb"),
    transport: constant("authenticated_device_hub_tunnel"), publicEndpoint: constant(false), targetResolver: constant("shared_terminal_files_browser_computer_use"),
  }),
};

const MESSAGES = {
  "computer.assignment": { direction: "platform_internal", schema: ref("computer_assignment") },
  "runtime.wake.request": { direction: "controller_to_computer", schema: ref("wake_request") },
  "runtime.status": { direction: "computer_to_controller", schema: ref("runtime_status") },
  "runtime.capability.refresh": { direction: "controller_to_computer", schema: ref("capability_refresh") },
  "runtime.idle.decision": { direction: "platform_internal", schema: ref("idle_decision") },
  "watchdog.lease.status": { direction: "computer_to_controller", schema: ref("watchdog_status") },
  "mount.status": { direction: "computer_to_controller", schema: ref("mount_status") },
  "attachment.fence": { direction: "platform_internal", schema: ref("attachment_fence") },
  "recovery.record": { direction: "platform_internal", schema: ref("recovery_record") },
  "installer.request": { direction: "controller_to_computer", schema: ref("installer_request") },
  "installer.activation": { direction: "computer_to_controller", schema: ref("installer_activation") },
  "credential.placement": { direction: "platform_internal", schema: ref("credential_placement") },
  "browser.route": { direction: "platform_internal", schema: ref("browser_route") },
  "storage.erase.request": { direction: "platform_internal", schema: ref("erase_request") },
  "storage.erase.receipt": { direction: "platform_internal", schema: ref("erase_receipt") },
  "restore.record": { direction: "platform_internal", schema: ref("restore_record") },
};

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, required: true, ...extra });
const INVARIANTS = [
  inv("assignment.selected_at_or_above_floor", "computer.assignment", "le", "rollbackFloorGeneration", ["selectedGeneration"]),
  inv("runtime.wake.expires_within_limit", "runtime.wake.request", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: MAX_CREDENTIAL_TTL_MS }),
  inv("runtime.capability.expires_within_limit", "runtime.capability.refresh", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: MAX_CREDENTIAL_TTL_MS }),
  inv("installer.request.expires_within_limit", "installer.request", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: MAX_CREDENTIAL_TTL_MS }),
  inv("storage.erase.expires_within_limit", "storage.erase.request", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: MAX_CREDENTIAL_TTL_MS }),
  inv("capability_revision.advances", "runtime.capability.refresh", "eq", "nextRevision", ["previousRevision"], { offset: 1 }),
  inv("watchdog.valid_before_expiry", "watchdog.lease.status", "le", "observedAt", ["leaseExpiresAt"], { offset: -1, when: { path: "outcome", equals: "valid" } }),
  inv("watchdog.fenced_expired", "watchdog.lease.status", "le", "leaseExpiresAt", ["observedAt"], { when: { path: "outcome", equals: "fenced" } }),
  inv("attachment.accepted_attachment_epoch", "attachment.fence", "same", "expectedAttachmentEpoch", "currentAttachmentEpoch", { when: { path: "outcome", equals: "accepted" } }),
  inv("attachment.accepted_runtime_epoch", "attachment.fence", "same", "expectedRuntimeEpoch", "currentRuntimeEpoch", { when: { path: "outcome", equals: "accepted" } }),
  inv("recovery.runtime_epoch_advances", "recovery.record", "eq", "runtimeEpoch", ["previousRuntimeEpoch"], { offset: 1 }),
  inv("credential.expires_within_scope", "credential.placement", "le", "expiresAt", ["issuedAt"], { offset: MAX_CREDENTIAL_TTL_MS,
    when: { path: "medium", equals: "tmpfs" } }),
  inv("browser_session.expires_after_idle_bound", "credential.placement", "le", "expiresAt", ["lastUsedAt"], { offset: BROWSER_SESSION_IDLE_RETENTION_MS,
    when: { path: "kind", equals: "browser_session" } }),
];

const MACHINES = {
  runtime: {
    states: RUNTIME_STATES, initial: ["asleep", "unavailable"], terminal: [],
    transitions: [
      ["asleep", "waking", "wake_requested"], ["waking", "awake", "supervisor_ready"], ["waking", "unavailable", "wake_failed"],
      ["awake", "busy", "work_started"], ["busy", "awake", "work_quiet"], ["awake", "owner_controlling", "owner_takeover"],
      ["busy", "owner_controlling", "owner_takeover"], ["owner_controlling", "awake", "owner_released"],
      ["awake", "draining", "idle_stop"], ["awake", "draining", "lease_expired"], ["busy", "draining", "lease_expired"], ["owner_controlling", "draining", "lease_expired"],
      ["awake", "unavailable", "host_lost"], ["busy", "unavailable", "host_lost"], ["owner_controlling", "unavailable", "host_lost"],
      ["draining", "unavailable", "host_lost"], ["draining", "asleep", "stopped"], ["unavailable", "asleep", "placement_repaired"],
    ],
  },
  recovery: {
    states: ["detected", "fenced", "mount_verified", "jobs_reconciled", "ready", "failed"], initial: ["detected"], terminal: ["ready", "failed"],
    transitions: [
      ["detected", "fenced", "epochs_advanced"], ["fenced", "mount_verified", "mount_verified"],
      ["mount_verified", "jobs_reconciled", "jobs_reconciled"], ["jobs_reconciled", "ready", "runtime_ready"],
      ["detected", "failed", "unrecoverable"], ["fenced", "failed", "unrecoverable"], ["mount_verified", "failed", "unrecoverable"],
      ["jobs_reconciled", "failed", "unrecoverable"],
    ],
  },
  installer: {
    states: ["requested", "staging", "verified", "activated", "refused", "failed", "uncertain"], initial: ["requested"], terminal: ["activated", "refused", "failed"],
    transitions: [
      ["requested", "staging", "admitted"], ["requested", "refused", "refused"], ["staging", "verified", "manifest_verified"],
      ["staging", "failed", "stage_failed"], ["verified", "activated", "atomic_publish"], ["verified", "failed", "publish_failed"],
      ["verified", "uncertain", "publish_unknown"], ["uncertain", "activated", "reconciled_activated"], ["uncertain", "failed", "reconciled_no_effect"],
    ],
  },
  attachment: {
    states: ["detached", "claiming", "attached", "fenced"], initial: ["detached", "fenced"], terminal: [],
    transitions: [
      ["detached", "claiming", "cas_started"], ["claiming", "attached", "cas_and_host_lock_won"],
      ["claiming", "fenced", "cas_or_host_lock_lost"], ["attached", "fenced", "epoch_or_lease_lost"],
      ["fenced", "claiming", "fresh_epoch"], ["fenced", "detached", "revocation_completed"],
    ],
  },
  erase: {
    states: ["requested", "erasing", "erased", "failed"], initial: ["requested"], terminal: ["erased", "failed"],
    transitions: [["requested", "erasing", "admitted"], ["erasing", "erased", "all_steps_erased"], ["erasing", "failed", "step_failed"]],
  },
};

const fx = {
  "fixtures/computer.assignment.json": fixture("computer.assignment", {
    binding: binding(), diskId: T.diskId, imageId: "atum-cloud-2026-10-24", placementRevision: 3, selectedGeneration: 12,
    rollbackFloorGeneration: 10, minimumExecutorVersion: "2.0.0",
    logicalDisk: { kind: "encrypted_sparse_image", provider: "aws_ebs", volumeClass: "gp3", onePerAgent: true },
    runtime: { name: "gvisor", isolationClass: "runsc", sandboxed: true, longLivedWhileAwake: true },
  }),
  "fixtures/runtime.wake.request.json": fixture("runtime.wake.request", {
    meta: meta(), binding: binding(), expectedAttachmentEpoch: 7, reason: "turn",
  }),
  "fixtures/runtime.status.json": fixture("runtime.status", {
    binding: binding(), epochs: epochs(), state: "awake", imageId: "atum-cloud-2026-10-24", executorVersion: "2.0.0",
    capabilityRevision: 5, lastTransitionAt: T.now,
  }),
  "fixtures/runtime.capability.refresh.json": fixture("runtime.capability.refresh", {
    meta: meta(), binding: binding(), epochs: epochs(), previousRevision: 5, nextRevision: 6, minimumExecutorVersion: "2.0.0",
    operations: ["terminal", "files", "browser", "computer_use", "durable_jobs", "owner_watch", "owner_control"],
  }),
  "fixtures/runtime.idle.stay-awake.json": fixture("runtime.idle.decision", {
    binding: binding(), epochs: epochs(), decision: "stay_awake", reason: "durable_job", observedAt: T.now,
  }),
  "fixtures/runtime.idle.stop.json": fixture("runtime.idle.decision", {
    binding: binding(), epochs: epochs(), decision: "stop", idleForMs: 900_000,
    inhibitors: { turn: false, ownerSession: false, durableJob: false, pendingSync: false }, observedAt: T.now,
  }),
  "fixtures/watchdog.lease.valid.json": fixture("watchdog.lease.status", {
    binding: binding(), epochs: epochs(), outcome: "valid", leaseExpiresAt: T.now + 30_000, observedAt: T.now,
  }),
  "fixtures/watchdog.lease.fenced.json": fixture("watchdog.lease.status", {
    binding: binding(), epochs: epochs(), outcome: "fenced", leaseExpiresAt: T.now - 1, observedAt: T.now,
    actions: [
      { order: 1, action: "stop_input", outcome: "completed", detail: null },
      { order: 2, action: "remount_filesystem_read_only", outcome: "completed", detail: null },
      { order: 3, action: "terminate_runtime", outcome: "completed", detail: null },
      { order: 4, action: "release_host_lock", outcome: "completed", detail: null },
    ],
  }),
  "fixtures/watchdog.lease.partial-fence.json": fixture("watchdog.lease.status", {
    binding: binding(), epochs: epochs(), outcome: "fenced", leaseExpiresAt: T.now - 1, observedAt: T.now,
    actions: [
      { order: 1, action: "stop_input", outcome: "completed", detail: null },
      { order: 2, action: "remount_filesystem_read_only", outcome: "completed", detail: null },
      { order: 3, action: "terminate_runtime", outcome: "failed", detail: "runtime supervisor unreachable" },
      { order: 4, action: "release_host_lock", outcome: "failed", detail: "retained until runtime is fenced" },
    ],
  }),
  "fixtures/mount.status.json": fixture("mount.status", {
    binding: binding(), epochs: epochs(), diskId: T.diskId, mountId: "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
    mountPath: "/home/atum", mode: "read_write", encrypted: true, backingProvider: "aws_ebs", backingClass: "gp3",
  }),
  "fixtures/attachment.fence.accepted.json": fixture("attachment.fence", {
    binding: binding(), hostId: "host-a", expectedAttachmentEpoch: 7, currentAttachmentEpoch: 7,
    expectedRuntimeEpoch: 4, currentRuntimeEpoch: 4, hostLockHeld: true, outcome: "accepted",
  }),
  "fixtures/attachment.fence.stale.json": fixture("attachment.fence", {
    binding: binding(), hostId: "host-b", expectedAttachmentEpoch: 7, currentAttachmentEpoch: 8,
    expectedRuntimeEpoch: 4, currentRuntimeEpoch: 4, hostLockHeld: false, outcome: "fenced",
  }),
  "fixtures/recovery.record.json": fixture("recovery.record", {
    binding: binding(), previousRuntimeEpoch: 3, runtimeEpoch: 4, attachmentEpoch: 7, phase: "jobs_reconciled",
    jobDisposition: "waiting_authority", checkpointGeneration: 12,
  }),
  "fixtures/installer.request.json": fixture("installer.request", {
    meta: meta(), binding: binding(), epochs: epochs(), installerId: T.installerId, distribution: "debian", release: "bookworm", suite: "main",
    repositorySignature: { scheme: "openpgp", keyId: "debian-archive-bookworm", verified: true, provenanceUrl: "https://deb.debian.org/debian" },
    packages: ["libreoffice", "gimp"], execution: { staged: true, guestRootOnly: true, egress: "approved_proxy", hostRoot: false },
  }),
  "fixtures/installer.activation.json": fixture("installer.activation", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), installerId: T.installerId,
    outcome: "activated", layerId: T.sha256, provenance: { repository: "debian_main", manifestSha256: T.sha256, activatedAtomically: true },
  }),
  "fixtures/credential.tmpfs.json": fixture("credential.placement", {
    binding: binding(), epochs: epochs(), kind: "provider", medium: "tmpfs", durable: false, injectedBy: "control_seam",
    authorityScope: { kind: "job", id: T.jobId }, issuedAt: T.now, expiresAt: T.now + 60_000,
  }),
  "fixtures/credential.browser-session-exception.json": fixture("credential.placement", {
    binding: binding(), epochs: epochs(), kind: "browser_session", medium: "encrypted_logical_disk", durable: true,
    exception: "retained_browser_session", lastUsedAt: T.now, expiresAt: T.now + BROWSER_SESSION_IDLE_RETENTION_MS,
    encryption: { atRest: true, scopedToComputer: true, eraseOnAgentDeletion: true, eraseOnAccountDeletion: true },
  }),
  "fixtures/browser.route.json": fixture("browser.route", {
    binding: binding(), epochs: epochs(), browser: "chromium", display: "private_xvfb", transport: "authenticated_device_hub_tunnel",
    publicEndpoint: false, targetResolver: "shared_terminal_files_browser_computer_use",
  }),
  "fixtures/storage.erase.request.json": fixture("storage.erase.request", {
    meta: meta(), binding: binding(), scope: "agent_deletion", expectedPlacementRevision: 3,
  }),
  "fixtures/storage.erase.receipt.json": fixture("storage.erase.receipt", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), scope: "agent_deletion", outcome: "erased",
    steps: ["per_agent_disk", "all_sealed_checkpoint_generations", "all_snapshots", "package_layers", "retained_browser_session_store"]
      .map((scope) => ({ scope, outcome: "erased", erasedAt: T.now })),
  }),
  "fixtures/restore.record.json": fixture("restore.record", {
    binding: binding(), sourceSnapshotId: "edededed-eded-4ded-8ded-edededededed", restoredGeneration: 12,
    browserSessionsOnRestore: "excluded", freshBrowserSignInRequired: true,
  }),
  "fixtures/reject-idle-stop-too-early.json": fixture("runtime.idle.decision", {
    binding: binding(), epochs: epochs(), decision: "stop", idleForMs: 899_999,
    inhibitors: { turn: false, ownerSession: false, durableJob: false, pendingSync: false }, observedAt: T.now,
  }, "reject", "variant"),
  "fixtures/reject-assignment-below-floor.json": fixture("computer.assignment", {
    binding: binding(), diskId: T.diskId, imageId: "atum-cloud-2026-10-24", placementRevision: 3, selectedGeneration: 9,
    rollbackFloorGeneration: 10, minimumExecutorVersion: "2.0.0",
    logicalDisk: { kind: "encrypted_sparse_image", provider: "aws_ebs", volumeClass: "gp3", onePerAgent: true },
    runtime: { name: "gvisor", isolationClass: "runsc", sandboxed: true, longLivedWhileAwake: true },
  }, "reject", "invariant"),
  "fixtures/reject-runtime-wake-window.json": fixture("runtime.wake.request", {
    meta: meta({ expiresAt: T.now + MAX_CREDENTIAL_TTL_MS + 1 }), binding: binding(), expectedAttachmentEpoch: 7, reason: "turn",
  }, "reject", "invariant"),
  "fixtures/reject-runtime-capability-window.json": fixture("runtime.capability.refresh", {
    meta: meta({ expiresAt: T.now + MAX_CREDENTIAL_TTL_MS + 1 }), binding: binding(), epochs: epochs(), previousRevision: 5, nextRevision: 6,
    minimumExecutorVersion: "2.0.0", operations: ["terminal", "files", "browser"],
  }, "reject", "invariant"),
  "fixtures/reject-installer-window.json": fixture("installer.request", {
    meta: meta({ expiresAt: T.now + MAX_CREDENTIAL_TTL_MS + 1 }), binding: binding(), epochs: epochs(), installerId: T.installerId,
    distribution: "debian", release: "bookworm", suite: "main",
    repositorySignature: { scheme: "openpgp", keyId: "debian-archive-bookworm", verified: true, provenanceUrl: "https://deb.debian.org/debian" },
    packages: ["gimp"], execution: { staged: true, guestRootOnly: true, egress: "approved_proxy", hostRoot: false },
  }, "reject", "invariant"),
  "fixtures/reject-erase-window.json": fixture("storage.erase.request", {
    meta: meta({ expiresAt: T.now + MAX_CREDENTIAL_TTL_MS + 1 }), binding: binding(), scope: "agent_deletion", expectedPlacementRevision: 3,
  }, "reject", "invariant"),
  "fixtures/reject-runtime-wake-wrong-signer.json": fixture("runtime.wake.request", {
    meta: meta({ signer: "cloud_workload" }), binding: binding(), expectedAttachmentEpoch: 7, reason: "turn",
  }, "reject", "const"),
  "fixtures/reject-runtime-capability-wrong-signer.json": fixture("runtime.capability.refresh", {
    meta: meta({ signer: "owner_client" }), binding: binding(), epochs: epochs(), previousRevision: 5, nextRevision: 6,
    minimumExecutorVersion: "2.0.0", operations: ["terminal", "files", "browser"],
  }, "reject", "const"),
  "fixtures/reject-installer-wrong-signer.json": fixture("installer.request", {
    meta: meta({ signer: "cloud_workload" }), binding: binding(), epochs: epochs(), installerId: T.installerId,
    distribution: "debian", release: "bookworm", suite: "main",
    repositorySignature: { scheme: "openpgp", keyId: "debian-archive-bookworm", verified: true, provenanceUrl: "https://deb.debian.org/debian" },
    packages: ["gimp"], execution: { staged: true, guestRootOnly: true, egress: "approved_proxy", hostRoot: false },
  }, "reject", "const"),
  "fixtures/reject-erase-wrong-signer.json": fixture("storage.erase.request", {
    meta: meta({ signer: "owner_client" }), binding: binding(), scope: "agent_deletion", expectedPlacementRevision: 3,
  }, "reject", "const"),
  "fixtures/reject-idle-stop-active-job.json": fixture("runtime.idle.decision", {
    binding: binding(), epochs: epochs(), decision: "stop", idleForMs: 900_000,
    inhibitors: { turn: false, ownerSession: false, durableJob: true, pendingSync: false }, observedAt: T.now,
  }, "reject", "variant"),
  "fixtures/reject-provider-credential-on-disk.json": fixture("credential.placement", {
    binding: binding(), epochs: epochs(), kind: "provider", medium: "encrypted_logical_disk", durable: true,
    injectedBy: "control_seam", expiresAt: T.now + 60_000,
  }, "reject", "variant"),
  "fixtures/reject-browser-session-unencrypted.json": fixture("credential.placement", {
    binding: binding(), epochs: epochs(), kind: "browser_session", medium: "encrypted_logical_disk", durable: true,
    exception: "retained_browser_session", lastUsedAt: T.now, expiresAt: T.now + BROWSER_SESSION_IDLE_RETENTION_MS,
    encryption: { atRest: false, scopedToComputer: true, eraseOnAgentDeletion: true, eraseOnAccountDeletion: true },
  }, "reject", "variant"),
  "fixtures/reject-installer-non-main.json": fixture("installer.request", {
    meta: meta(), binding: binding(), epochs: epochs(), installerId: T.installerId, distribution: "debian", release: "bookworm", suite: "contrib",
    repositorySignature: { scheme: "openpgp", keyId: "debian-archive-bookworm", verified: true, provenanceUrl: "https://deb.debian.org/debian" },
    packages: ["gimp"], execution: { staged: true, guestRootOnly: true, egress: "approved_proxy", hostRoot: false },
  }, "reject", "const"),
  "fixtures/reject-browser-public-endpoint.json": fixture("browser.route", {
    binding: binding(), epochs: epochs(), browser: "chromium", display: "private_xvfb", transport: "authenticated_device_hub_tunnel",
    publicEndpoint: true, targetResolver: "shared_terminal_files_browser_computer_use",
  }, "reject", "const"),
  "fixtures/reject-package-duplicate.json": fixture("installer.request", {
    meta: meta(), binding: binding(), epochs: epochs(), installerId: T.installerId, distribution: "debian", release: "bookworm", suite: "main",
    repositorySignature: { scheme: "openpgp", keyId: "debian-archive-bookworm", verified: true, provenanceUrl: "https://deb.debian.org/debian" },
    packages: ["gimp", "gimp"], execution: { staged: true, guestRootOnly: true, egress: "approved_proxy", hostRoot: false },
  }, "reject", "unique"),
  "fixtures/reject-capability-skips-revision.json": fixture("runtime.capability.refresh", {
    meta: meta(), binding: binding(), epochs: epochs(), previousRevision: 5, nextRevision: 7, minimumExecutorVersion: "2.0.0",
    operations: ["terminal", "files", "browser"],
  }, "reject", "invariant"),
  "fixtures/reject-watchdog-valid-expired.json": fixture("watchdog.lease.status", {
    binding: binding(), epochs: epochs(), outcome: "valid", leaseExpiresAt: T.now - 1, observedAt: T.now,
  }, "reject", "invariant"),
  "fixtures/reject-watchdog-valid-at-boundary.json": fixture("watchdog.lease.status", {
    binding: binding(), epochs: epochs(), outcome: "valid", leaseExpiresAt: T.now, observedAt: T.now,
  }, "reject", "invariant"),
  "fixtures/reject-watchdog-fenced-before-expiry.json": fixture("watchdog.lease.status", {
    binding: binding(), epochs: epochs(), outcome: "fenced", leaseExpiresAt: T.now + 1, observedAt: T.now,
    actions: [
      { order: 1, action: "stop_input", outcome: "completed", detail: null },
      { order: 2, action: "remount_filesystem_read_only", outcome: "completed", detail: null },
      { order: 3, action: "terminate_runtime", outcome: "completed", detail: null },
      { order: 4, action: "release_host_lock", outcome: "completed", detail: null },
    ],
  }, "reject", "invariant"),
  "fixtures/reject-watchdog-actions-out-of-order.json": fixture("watchdog.lease.status", {
    binding: binding(), epochs: epochs(), outcome: "fenced", leaseExpiresAt: T.now - 1, observedAt: T.now,
    actions: [
      { order: 2, action: "remount_filesystem_read_only", outcome: "completed", detail: null },
      { order: 1, action: "stop_input", outcome: "completed", detail: null },
      { order: 3, action: "terminate_runtime", outcome: "completed", detail: null },
      { order: 4, action: "release_host_lock", outcome: "completed", detail: null },
    ],
  }, "reject", "variant"),
  "fixtures/reject-watchdog-release-after-terminate-failed.json": fixture("watchdog.lease.status", {
    binding: binding(), epochs: epochs(), outcome: "fenced", leaseExpiresAt: T.now - 1, observedAt: T.now,
    actions: [
      { order: 1, action: "stop_input", outcome: "completed", detail: null },
      { order: 2, action: "remount_filesystem_read_only", outcome: "completed", detail: null },
      { order: 3, action: "terminate_runtime", outcome: "failed", detail: "runtime supervisor unreachable" },
      { order: 4, action: "release_host_lock", outcome: "completed", detail: null },
    ],
  }, "reject", "variant"),
  "fixtures/reject-attachment-accepted-without-lock.json": fixture("attachment.fence", {
    binding: binding(), hostId: "host-a", expectedAttachmentEpoch: 7, currentAttachmentEpoch: 7,
    expectedRuntimeEpoch: 4, currentRuntimeEpoch: 4, hostLockHeld: false, outcome: "accepted",
  }, "reject", "variant"),
  "fixtures/reject-recovery-skips-runtime-epoch.json": fixture("recovery.record", {
    binding: binding(), previousRuntimeEpoch: 3, runtimeEpoch: 5, attachmentEpoch: 7, phase: "jobs_reconciled",
    jobDisposition: "waiting_authority", checkpointGeneration: 12,
  }, "reject", "invariant"),
  "fixtures/reject-attachment-accepted-attachment-epoch.json": fixture("attachment.fence", {
    binding: binding(), hostId: "host-a", expectedAttachmentEpoch: 7, currentAttachmentEpoch: 8,
    expectedRuntimeEpoch: 4, currentRuntimeEpoch: 4, hostLockHeld: true, outcome: "accepted",
  }, "reject", "invariant"),
  "fixtures/reject-attachment-accepted-runtime-epoch.json": fixture("attachment.fence", {
    binding: binding(), hostId: "host-a", expectedAttachmentEpoch: 7, currentAttachmentEpoch: 7,
    expectedRuntimeEpoch: 4, currentRuntimeEpoch: 5, hostLockHeld: true, outcome: "accepted",
  }, "reject", "invariant"),
  "fixtures/reject-credential-ttl.json": fixture("credential.placement", {
    binding: binding(), epochs: epochs(), kind: "provider", medium: "tmpfs", durable: false, injectedBy: "control_seam",
    authorityScope: { kind: "job", id: T.jobId }, issuedAt: T.now, expiresAt: T.now + MAX_CREDENTIAL_TTL_MS + 1,
  }, "reject", "invariant"),
  "fixtures/reject-browser-session-retention.json": fixture("credential.placement", {
    binding: binding(), epochs: epochs(), kind: "browser_session", medium: "encrypted_logical_disk", durable: true,
    exception: "retained_browser_session", lastUsedAt: T.now, expiresAt: T.now + BROWSER_SESSION_IDLE_RETENTION_MS + 1,
    encryption: { atRest: true, scopedToComputer: true, eraseOnAgentDeletion: true, eraseOnAccountDeletion: true },
  }, "reject", "invariant"),
  "fixtures/reject-installer-egress.json": fixture("installer.request", {
    meta: meta(), binding: binding(), epochs: epochs(), installerId: T.installerId, distribution: "debian", release: "bookworm", suite: "main",
    repositorySignature: { scheme: "openpgp", keyId: "debian-archive-bookworm", verified: true, provenanceUrl: "https://deb.debian.org/debian" },
    packages: ["gimp"], execution: { staged: true, guestRootOnly: true, egress: "public_internet", hostRoot: false },
  }, "reject", "const"),
  "fixtures/reject-installer-host-root.json": fixture("installer.request", {
    meta: meta(), binding: binding(), epochs: epochs(), installerId: T.installerId, distribution: "debian", release: "bookworm", suite: "main",
    repositorySignature: { scheme: "openpgp", keyId: "debian-archive-bookworm", verified: true, provenanceUrl: "https://deb.debian.org/debian" },
    packages: ["gimp"], execution: { staged: true, guestRootOnly: true, egress: "approved_proxy", hostRoot: true },
  }, "reject", "const"),
  "fixtures/reject-installer-activated-null-layer.json": fixture("installer.activation", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), installerId: T.installerId,
    outcome: "activated", layerId: null, provenance: { repository: "debian_main", manifestSha256: T.sha256, activatedAtomically: true },
  }, "reject", "variant"),
  "fixtures/reject-installer-not-atomic.json": fixture("installer.activation", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), epochs: epochs(), installerId: T.installerId,
    outcome: "activated", layerId: T.sha256, provenance: { repository: "debian_main", manifestSha256: T.sha256, activatedAtomically: false },
  }, "reject", "variant"),
  "fixtures/reject-erase-missing-browser-store.json": fixture("storage.erase.receipt", {
    requestId: T.requestId, commandId: T.commandId, binding: binding(), scope: "account_deletion", outcome: "erased",
    steps: ["per_agent_disk", "all_sealed_checkpoint_generations", "all_snapshots", "package_layers"].map((scope) => ({ scope, outcome: "erased", erasedAt: T.now })),
  }, "reject", "bound"),
  "fixtures/reject-restore-browser-sessions.json": fixture("restore.record", {
    binding: binding(), sourceSnapshotId: "edededed-eded-4ded-8ded-edededededed", restoredGeneration: 12,
    browserSessionsOnRestore: "restored", freshBrowserSignInRequired: false,
  }, "reject", "enum"),
  "fixtures/runtime.sequence.json": machineFixture("runtime", { steps: [
    { from: "asleep", to: "waking", event: "wake_requested" }, { from: "waking", to: "awake", event: "supervisor_ready" },
    { from: "awake", to: "busy", event: "work_started" }, { from: "busy", to: "awake", event: "work_quiet" },
    { from: "awake", to: "draining", event: "idle_stop" }, { from: "draining", to: "asleep", event: "stopped" },
  ] }),
  "fixtures/reject-runtime-host-loss-stays-awake.sequence.json": machineFixture("runtime", { steps: [
    { from: "asleep", to: "waking", event: "wake_requested" }, { from: "waking", to: "awake", event: "supervisor_ready" },
    { from: "awake", to: "awake", event: "host_lost" },
  ] }, "reject", "transition"),
  "fixtures/recovery.sequence.json": machineFixture("recovery", { steps: [
    { from: "detected", to: "fenced", event: "epochs_advanced" }, { from: "fenced", to: "mount_verified", event: "mount_verified" },
    { from: "mount_verified", to: "jobs_reconciled", event: "jobs_reconciled" }, { from: "jobs_reconciled", to: "ready", event: "runtime_ready" },
  ] }),
  "fixtures/reject-recovery-ready-too-early.sequence.json": machineFixture("recovery", { steps: [
    { from: "detected", to: "ready", event: "runtime_ready" },
  ] }, "reject", "transition"),
  "fixtures/installer.sequence.json": machineFixture("installer", { steps: [
    { from: "requested", to: "staging", event: "admitted" }, { from: "staging", to: "verified", event: "manifest_verified" },
    { from: "verified", to: "activated", event: "atomic_publish" },
  ] }),
  "fixtures/installer.reconcile.sequence.json": machineFixture("installer", { steps: [
    { from: "requested", to: "staging", event: "admitted" }, { from: "staging", to: "verified", event: "manifest_verified" },
    { from: "verified", to: "uncertain", event: "publish_unknown" }, { from: "uncertain", to: "activated", event: "reconciled_activated" },
  ] }),
  "fixtures/reject-installer-uncertain-direct-activate.sequence.json": machineFixture("installer", { steps: [
    { from: "requested", to: "staging", event: "admitted" }, { from: "staging", to: "verified", event: "manifest_verified" },
    { from: "verified", to: "uncertain", event: "publish_unknown" }, { from: "uncertain", to: "activated", event: "atomic_publish" },
  ] }, "reject", "transition"),
  "fixtures/attachment.sequence.json": machineFixture("attachment", { steps: [
    { from: "detached", to: "claiming", event: "cas_started" }, { from: "claiming", to: "attached", event: "cas_and_host_lock_won" },
    { from: "attached", to: "fenced", event: "epoch_or_lease_lost" }, { from: "fenced", to: "claiming", event: "fresh_epoch" },
    { from: "claiming", to: "attached", event: "cas_and_host_lock_won" },
  ] }),
  "fixtures/attachment.revoke.sequence.json": machineFixture("attachment", { steps: [
    { from: "detached", to: "claiming", event: "cas_started" }, { from: "claiming", to: "attached", event: "cas_and_host_lock_won" },
    { from: "attached", to: "fenced", event: "epoch_or_lease_lost" }, { from: "fenced", to: "detached", event: "revocation_completed" },
  ] }),
  "fixtures/reject-attachment-direct-detach.sequence.json": machineFixture("attachment", { steps: [
    { from: "detached", to: "claiming", event: "cas_started" }, { from: "claiming", to: "attached", event: "cas_and_host_lock_won" },
    { from: "attached", to: "detached", event: "released" },
  ] }, "reject", "transition"),
  "fixtures/erase.sequence.json": machineFixture("erase", { steps: [
    { from: "requested", to: "erasing", event: "admitted" }, { from: "erasing", to: "erased", event: "all_steps_erased" },
  ] }),
  "fixtures/reject-erase-skips-work.sequence.json": machineFixture("erase", { steps: [
    { from: "requested", to: "erased", event: "all_steps_erased" },
  ] }, "reject", "transition"),
};

export function buildCloudExecution2({ base }) {
  const device = base("spec/device-service/v3");
  const contract = {
    contract_id: "atum.cloud-execution", version: 2, status: "frozen",
    require_reject_per_invariant: true, require_illegal_transition_per_machine: true,
    dependencies: [{ contract: "atum.device-service/3", path: "spec/device-service/v3", sha256: device.digest }],
    row: "Phase 1 persistent per-agent cloud computer host contract",
    idleStopMs: 900_000,
    credentialMaxTtlMs: MAX_CREDENTIAL_TTL_MS,
    retainedBrowserSessionIdleRetentionMs: BROWSER_SESSION_IDLE_RETENTION_MS,
    architecture: {
      computer: "one stable deviceServiceId/computerId and one encrypted logical disk per agent; provider and volume class are descriptive placement fields",
      runtime: "one long-lived sandboxed container while awake; runtime name/isolation class are descriptive fields; no process-memory checkpoint",
      attachment: "platform CAS attachment epoch plus host lock; never two writers",
      persistence: "mounted working home is writable; sealed generations are immutable recovery checkpoints",
      credentials: "platform/provider/Matrix/Drive/connector credentials are turn/job-scoped, at most 2 hours, and tmpfs-only; retained encrypted browser sessions are the sole disk exception",
      deletion: "agent and account deletion erase the per-agent disk, every sealed checkpoint generation and snapshot, package layers, and retained-browser-session store before outcome=erased",
      restore: "browserSessionsOnRestore=excluded and freshBrowserSignInRequired=true; a later additive minor may add restored after an owner decision",
    },
    signing: {
      inheritedFrom: "atum.device-service/3", domain: "atum.device-service.v3\\u0000",
      admission: "same pinned-key, commandId/nonce replay, owner/agent/computer binding and expiry rules as device-service/3",
      signers: { "runtime.wake.request": ["platform_controller"], "runtime.capability.refresh": ["platform_controller"],
        "installer.request": ["platform_controller"], "storage.erase.request": ["platform_controller"] },
    },
    compatibility: { minimumDeviceProtocol: 3, oldControllerMigratedAgent: "claim_denied", oldClient: "update_required" },
    types: TYPES, directions: DIRECTIONS, messages: MESSAGES, invariants: INVARIANTS, state_machines: MACHINES,
  };
  return {
    dir: DIR, contract, fixtures: fx,
    readme: readme("atum.cloud-execution", 2, `
This major freezes host behavior for one persistent cloud computer per agent. A stable computer ID
owns one encrypted sparse image and one sandboxed runtime while awake; provider, volume class and
runtime implementation are descriptive placement fields, not frozen constants. The runtime mounts
the working home read/write, refreshes capabilities without changing computer identity, and stops
after 15 idle minutes only when no turn, owner session, durable job or pending sync remains.

Attachment is exclusive twice: the platform must win the attachment-epoch CAS and the host must hold
the matching lock. The watchdog fences input, remounts read-only, terminates the runtime and releases
the host lock when the lease expires. Restart recovery advances runtime epochs, verifies the mount and
reconciles jobs; it never restores process memory or invents a successful outcome.

The official Debian installer records its Debian release and verified repository signature, accepts
only \`main\`, executes as guest-root in a staged environment
behind the approved egress proxy, records provenance and atomically activates a per-agent package
layer. Platform, provider, Matrix, Drive and connector credentials exist only in memory/tmpfs.
Retained browser sessions are the explicit exception: they may persist only on the computer's
encrypted logical disk and expire after at most 90 days without use. Agent or account deletion erases
the disk, every sealed generation and snapshot, package layers and retained-session store. Restore
excludes browser sessions and requires fresh sign-in. Chromium and its private display remain private.
`),
  };
}
