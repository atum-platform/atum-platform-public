// atum.agent-home/2.1 — portable placement, checkpoints, moves, fencing and erase.
import {
  T, arr, bool, constant, enumOf, fixture, int, machineFixture, meta, nullable, obj,
  oneOf, readme, ref, str,
} from "./cloud-computer-common.mjs";

const DIR = "spec/agent-home/v2.1";
const BASE = "spec/agent-home/v2";

const MAX = 9_007_199_254_740_991;
const ci = (value) => [...value].map((char) => /[A-Za-z]/u.test(char) ? `[${char.toLowerCase()}${char.toUpperCase()}]` : char).join("");
const PORTABLE_COMPONENT = "[^/\\\\\\u0000-\\u001F\\u007F-\\u009F]+";
const PORTABLE_FORBIDDEN_NAME = [
  "[.]", "[.][.]",
  ci("node_modules"), ci("site-packages"), ci("venv"), `[.]${ci("venv")}`, ci("package"), ci("packages"), ci("workspace"),
  ci("browser"), ci("browsers"), ci("chrome"), ci("chromium"), ci("firefox"), ci("safari"), ci("user data"), `[.]${ci("mozilla")}`, ci("google-chrome"), ci("default"), `${ci("profile")} [^/]*`,
  `[.]${ci("ssh")}`, `[.]${ci("gnupg")}`, `[.]${ci("aws")}`, `[.]${ci("kube")}`,
  `${ci("cookies")}[^/]*`, `${ci("login data")}[^/]*`, ci("local state"), `${ci("web data")}[^/]*`,
  `${ci("auth")}[.]${ci("json")}`, `${ci("credentials")}[^/]*[.]${ci("json")}`, `[.]${ci("env")}[^/]*`,
  `[.]${ci("netrc")}`, `[.]${ci("npmrc")}`, `[.]${ci("pypirc")}`, `[.]${ci("git-credentials")}`,
  `[^/]*[.]${ci("keychain")}[^/]*`, `${ci("id_rsa")}[^/]*`, `${ci("id_ed25519")}[^/]*`, `${ci("id_ecdsa")}[^/]*`,
  `[^/]*[.]${ci("pem")}`, `[^/]*[.]${ci("key")}`, `[^/]*[.]${ci("p12")}`, `[^/]*[.]${ci("pfx")}`,
  `[^/]*[.]${ci("db")}`, `[^/]*[.]${ci("sqlite")}[^/]*`, `[^/]*-(?:${ci("wal")}|${ci("shm")}|${ci("journal")})`,
].join("|");
const PORTABLE_FORBIDDEN = `(?!.*(?:^|/)(?:${PORTABLE_FORBIDDEN_NAME})(?:/|$))(?!.*(?:^|/)[.]${ci("config")}/${ci("gcloud")}(?:/|$))`;
const portablePath = (root) => ({ ...str(1, 4096, `${PORTABLE_FORBIDDEN}${root}/${PORTABLE_COMPONENT}(?:/${PORTABLE_COMPONENT})*`), normalization: "NFC" });
const portableEntry = (category, root) => obj({
  category: constant(category), path: portablePath(root), sha256: ref("sha256_hex"), bytes: int(0, MAX),
  stable: constant(true), fileType: constant("regular_file"), symlinkTraversal: constant("none"),
});
const moveBase = {
  meta: ref("platform_meta"), moveId: ref("uuid"), idempotencyKey: ref("uuid"), homeId: ref("uuid"),
  ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), source: ref("home_location"), target: ref("home_location"),
  expectedHomeEpoch: ref("epoch"), expectedPlacementRevision: ref("epoch"), requestedAtPlatform: ref("timestamp_ms"),
};
const portableCheckpointBase = {
  meta: ref("platform_meta"), fence: ref("authority_fence"), expectedHomeEpoch: ref("epoch"),
  expectedPlacementRevision: ref("epoch"), nextPlacementRevision: ref("epoch"), generation: ref("epoch"), selectedGenerationBefore: ref("epoch"),
  parentGeneration: ref("epoch"), producingHomeEpoch: ref("epoch"), eraseEpoch: ref("epoch"), manifestSha256: ref("sha256_hex"),
};

const TYPES = {
  home_location: oneOf(
    obj({ kind: constant("cloud") }),
    obj({ kind: constant("mac"), deviceServiceId: ref("uuid") }),
  ),
  operation_identity: oneOf(
    obj({ kind: constant("invocation"), id: ref("uuid") }),
    obj({ kind: constant("job"), id: ref("uuid") }),
  ),
  executor_meta: obj({
    requestId: ref("uuid"), commandId: ref("uuid"), signer: enumOf(["cloud_workload", "mac_executor"]),
    signerKeyId: ref("key_id"), deviceServiceId: ref("uuid"), sequence: ref("sequence"),
    issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"), nonce: ref("b64u_sha256"), signature: ref("sig64"),
  }),
  mac_executor_key: obj({
    deviceServiceId: ref("uuid"), keyEpoch: ref("epoch"), keyId: ref("key_id"), publicKey: str(122, 122, "[A-Za-z0-9_-]{122}"),
    status: enumOf(["active", "retired"]), activatedAtPlatform: ref("timestamp_ms"), retiredAtPlatform: nullable(ref("timestamp_ms")),
  }),
  mac_executor_key_rotation: obj({
    meta: ref("executor_meta"), deviceServiceId: ref("uuid"), previousKeyId: ref("key_id"), currentKeyEpoch: ref("epoch"),
    nextKeyEpoch: ref("epoch"), nextKeyId: ref("key_id"), nextPublicKey: str(122, 122, "[A-Za-z0-9_-]{122}"),
  }),
  executor_lease_fence: obj({
    ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), homeEpoch: ref("epoch"),
    executorTerm: ref("epoch"), leaseId: ref("uuid"), leaseExpiresAtPlatform: ref("timestamp_ms"),
  }),
  authority_fence: obj({
    ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), homeEpoch: ref("epoch"),
    executorTerm: ref("epoch"), leaseId: ref("uuid"), leaseExpiresAtPlatform: ref("timestamp_ms"),
    operation: ref("operation_identity"),
  }),
  placement_move: obj({
    moveId: ref("uuid"), idempotencyKey: ref("uuid"), intent: enumOf(["manual", "automatic_failover", "sleep_handoff", "go_home_when_idle"]),
    status: enumOf(["requested", "draining", "ready_to_commit", "committed", "aborted", "superseded"]),
    source: ref("home_location"), target: ref("home_location"), expectedHomeEpoch: ref("epoch"),
    expectedPlacementRevision: ref("epoch"), requestedAtPlatform: ref("timestamp_ms"),
  }),
  active_placement_move: obj({
    moveId: ref("uuid"), idempotencyKey: ref("uuid"), intent: enumOf(["manual", "automatic_failover", "sleep_handoff", "go_home_when_idle"]),
    status: enumOf(["requested", "draining", "ready_to_commit", "aborted", "superseded"]),
    source: ref("home_location"), target: ref("home_location"), expectedHomeEpoch: ref("epoch"),
    expectedPlacementRevision: ref("epoch"), requestedAtPlatform: ref("timestamp_ms"),
  }),
  placement_record: obj({
    ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), location: ref("home_location"),
    homeEpoch: ref("epoch"), placementRevision: ref("epoch"), selectedGeneration: ref("epoch"),
    rollbackFloorGeneration: ref("epoch"), activeMove: nullable(ref("active_placement_move")), policyRevision: ref("epoch"),
  }),
  executor_lease: obj({
    fence: ref("executor_lease_fence"), location: ref("home_location"), issuedAtPlatform: ref("timestamp_ms"),
    expiresAtPlatform: ref("timestamp_ms"), status: enumOf(["active", "draining", "expired", "revoked"]),
  }),
  move_request: oneOf(
    obj({ ...moveBase, intent: constant("manual"), priority: constant("manual"), trigger: constant("owner_request") }),
    obj({ ...moveBase, intent: constant("automatic_failover"), priority: constant("automatic"), trigger: constant("pending_unreachable"), evidence: ref("automatic_failover_evidence") }),
    obj({ ...moveBase, intent: constant("go_home_when_idle"), priority: constant("automatic"), trigger: constant("idle_return") }),
    obj({ ...moveBase, intent: constant("sleep_handoff"), priority: constant("best_effort"), trigger: constant("sleep_signal") }),
  ),
  automatic_failover_evidence: obj({
    pendingWork: oneOf(
      obj({ eventLedgerIds: arr(ref("uuid"), { min: 1, max: 10_000, unique: true }), occurrenceLedgerIds: arr(ref("uuid"), { max: 10_000, unique: true }), observedAtPlatform: ref("timestamp_ms"), basis: constant("durable_event_and_occurrence_ledgers") }),
      obj({ eventLedgerIds: arr(ref("uuid"), { max: 10_000, unique: true }), occurrenceLedgerIds: arr(ref("uuid"), { min: 1, max: 10_000, unique: true }), observedAtPlatform: ref("timestamp_ms"), basis: constant("durable_event_and_occurrence_ledgers") }),
    ),
    readiness: obj({
      homeEpoch: ref("epoch"), epochCommittedAtPlatform: ref("timestamp_ms"), lastReadyAtPlatform: nullable(ref("timestamp_ms")),
      observedAtPlatform: ref("timestamp_ms"), reachable: constant(false), powerState: enumOf(["awake", "asleep_wakeable", "asleep_not_wakeable", "unknown"]),
      unreachableSincePlatform: ref("timestamp_ms"), wakeAttemptedAtPlatform: nullable(ref("timestamp_ms")), basis: constant("authenticated_agent_service_readiness"),
    }),
  }),
  move_drain: oneOf(
    obj({ meta: ref("platform_meta"), moveId: ref("uuid"), fence: ref("authority_fence"), deadlineAtPlatform: ref("timestamp_ms"), mode: constant("ordinary"), result: enumOf(["requested", "quiesced", "timed_out", "unreachable"]), fallback: constant("none") }),
    obj({ meta: ref("platform_meta"), moveId: ref("uuid"), fence: ref("authority_fence"), deadlineAtPlatform: ref("timestamp_ms"), mode: constant("best_effort_sleep"), result: enumOf(["requested", "quiesced"]), fallback: constant("none") }),
    obj({ meta: ref("platform_meta"), moveId: ref("uuid"), fence: ref("authority_fence"), deadlineAtPlatform: ref("timestamp_ms"), mode: constant("best_effort_sleep"), result: enumOf(["timed_out", "unreachable"]), fallback: constant("ordinary_slow_rule") }),
  ),
  move_commit: obj({
    meta: ref("platform_meta"), moveId: ref("uuid"), idempotencyKey: ref("uuid"), source: ref("home_location"), target: ref("home_location"),
    expectedHomeEpoch: ref("epoch"), nextHomeEpoch: ref("epoch"), expectedPlacementRevision: ref("epoch"),
    nextPlacementRevision: ref("epoch"), selectedGeneration: ref("epoch"), rollbackFloorGeneration: ref("epoch"),
    outcome: enumOf(["committed", "already_committed", "stale_cas", "superseded", "aborted"]), committedAtPlatform: nullable(ref("timestamp_ms")),
  }),
  move_abort: obj({
    meta: ref("platform_meta"), moveId: ref("uuid"), idempotencyKey: ref("uuid"), expectedHomeEpoch: ref("epoch"),
    expectedPlacementRevision: ref("epoch"), reason: enumOf(["drain_failed", "target_unavailable", "owner_cancelled", "sleep_budget_elapsed"]),
    outcome: enumOf(["aborted", "already_aborted", "stale_cas", "committed_epoch_preserved"]),
  }),
  move_supersede: obj({
    meta: ref("platform_meta"), winningMoveId: ref("uuid"), supersededMoveId: ref("uuid"),
    expectedHomeEpoch: ref("epoch"), expectedPlacementRevision: ref("epoch"), winningIntent: constant("manual"),
    supersededIntent: enumOf(["manual", "automatic_failover", "sleep_handoff", "go_home_when_idle"]),
    outcome: enumOf(["superseded", "already_superseded", "committed_epoch_preserved"]),
  }),
  portable_manifest_entry: oneOf(
    portableEntry("memory", "memory"), portableEntry("skills", "skills"), portableEntry("non_secret_config", "config"),
    portableEntry("routine_definitions", "routines"), portableEntry("portable_app_data", "apps/portable"),
  ),
  checkpoint_skipped_path: obj({
    category: enumOf(["memory", "skills", "non_secret_config", "routine_definitions", "portable_app_data"]),
    reasonCode: enumOf(["invalid_relative_path", "outside_category", "credential_or_key_material", "browser_profile", "database_or_sidecar", "package_tree", "machine_workspace", "non_regular_file", "symlink_escape"]),
    count: int(1, MAX), pathSha256: ref("sha256_hex"),
  }),
  portable_manifest: obj({
    homeId: ref("uuid"), generation: ref("epoch"), parentGeneration: ref("epoch"), producingHomeEpoch: ref("epoch"),
    manifestSha256: ref("sha256_hex"), entries: arr(ref("portable_manifest_entry"), { min: 1, max: 100_000 }),
    encryption: obj({ encrypted: constant(true), keyScope: constant("owner_agent_home"), credentialMaterialIncluded: constant(false) }),
    contentPolicy: obj({
      memory: constant("included"), skills: constant("included"), nonSecretConfig: constant("included"),
      routineDefinitions: constant("included"), portableAppData: constant("included"), sessionHistoryStateDb: constant("excluded"),
      packages: constant("excluded"), browserSessions: constant("excluded"), machineWorkspace: constant("excluded"), credentials: constant("excluded_all"),
    }),
  }),
  checkpoint_capture: obj({
    meta: ref("executor_meta"), fence: ref("authority_fence"), expectedPlacementRevision: ref("epoch"),
    generation: ref("epoch"), parentGeneration: ref("epoch"), dirty: constant(true),
    reason: enumOf(["cadence_dirty", "idle", "manual", "move_drain"]), manifestSha256: ref("sha256_hex"), includedFiles: int(1, MAX),
    skipped: arr(ref("checkpoint_skipped_path"), { max: 100_000 }),
    consistency: obj({ writersQuiesced: constant(true), sqliteMethod: constant("sqlite_backup"), stableFilesStaged: constant(true) }),
  }),
  portable_checkpoint_commit: oneOf(
    obj({ ...portableCheckpointBase, uploadVerified: constant(true), outcome: enumOf(["committed", "already_committed", "stale_epoch", "stale_revision"]) }),
    obj({ ...portableCheckpointBase, uploadVerified: constant(false), outcome: constant("verification_failed") }),
  ),
  checkpoint_result: oneOf(
    obj({
      checkpointId: ref("uuid"), outcome: constant("committed"), generation: ref("epoch"), selectedGeneration: ref("epoch"),
      placementRevision: ref("epoch"), manifestSha256: ref("sha256_hex"),
    }),
    obj({
      checkpointId: ref("uuid"), outcome: constant("failed_previous_selected"), attemptedGeneration: ref("epoch"),
      selectedGenerationBefore: ref("epoch"), selectedGenerationAfter: ref("epoch"), placementRevisionBefore: ref("epoch"),
      placementRevisionAfter: ref("epoch"), reason: enumOf(["quiesce_failed", "sqlite_backup_failed", "staging_failed", "upload_failed", "verification_failed", "stale_epoch"]),
    }),
  ),
  readiness_report: obj({
    meta: ref("executor_meta"), fence: ref("executor_lease_fence"), reportedAtLocal: ref("timestamp_ms"),
    powerState: enumOf(["awake", "asleep_wakeable", "asleep_not_wakeable", "unknown"]),
    checks: obj({ homeAccessible: bool, runtimeUsable: bool, matrixIntakeWorking: bool }),
  }),
  readiness_observation: oneOf(
    obj({
      ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), homeEpoch: ref("epoch"),
      receivedAtPlatform: ref("timestamp_ms"), lastReadyAtPlatform: nullable(ref("timestamp_ms")), reachable: constant(false),
      powerState: constant("asleep_not_wakeable"), basis: constant("authenticated_agent_service_readiness"),
    }),
    obj({
      ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), homeEpoch: ref("epoch"),
      receivedAtPlatform: ref("timestamp_ms"), lastReadyAtPlatform: nullable(ref("timestamp_ms")), reachable: bool,
      powerState: enumOf(["awake", "asleep_wakeable", "unknown"]), basis: constant("authenticated_agent_service_readiness"),
    }),
  ),
  pending_work_snapshot: obj({
    ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), observedAtPlatform: ref("timestamp_ms"),
    eventLedger: arr(obj({ id: ref("uuid"), state: enumOf(["queued", "taken", "dispatched", "completed", "stopped", "uncertain"]) }), { max: 10_000 }),
    occurrenceLedger: arr(obj({ id: ref("uuid"), state: enumOf(["due", "claimed", "completed", "stopped"]), dueAt: ref("timestamp_ms") }), { max: 10_000 }),
    basis: constant("durable_event_and_occurrence_ledgers"), visibleReplyStateIgnored: constant(true),
  }),
  home_destination_policy: obj({ destination: ref("home_location"), enabled: bool }),
  home_policy: oneOf(
    obj({
      ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), revision: ref("epoch"), backupEnabled: bool,
      neverRunInCloud: constant(false), checkpointCadenceMs: int(60_000, 86_400_000), failoverDelayMs: int(60_000, 86_400_000),
      eligibilitySweepMs: int(30_000, 300_000), fallbackOrder: arr(ref("home_destination_policy"), { min: 1, max: 32, unique: true }),
      returnMode: enumOf(["stay_put", "go_home_when_idle"]),
    }),
    obj({
      ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), revision: ref("epoch"), backupEnabled: bool,
      neverRunInCloud: constant(true), checkpointCadenceMs: int(60_000, 86_400_000), failoverDelayMs: int(60_000, 86_400_000),
      eligibilitySweepMs: int(30_000, 300_000), fallbackOrder: arr(oneOf(
        obj({ destination: obj({ kind: constant("cloud") }), enabled: constant(false) }),
        obj({ destination: obj({ kind: constant("mac"), deviceServiceId: ref("uuid") }), enabled: bool }),
      ), { min: 1, max: 32, unique: true }), returnMode: enumOf(["stay_put", "go_home_when_idle"]),
    }),
  ),
  protected_operation: obj({
    kind: enumOf(["work_admission", "checkpoint", "connector_effect", "device_effect", "matrix_publication"]),
    meta: ref("executor_meta"), fence: ref("authority_fence"), placement: ref("home_location"), requestedAtPlatform: ref("timestamp_ms"),
  }),
  authority_case: obj({
    kind: enumOf(["work_admission", "checkpoint", "connector_effect", "device_effect", "matrix_publication"]),
    presented: obj({ meta: ref("executor_meta"), fence: ref("authority_fence") }), trusted: obj({
      ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), homeEpoch: ref("epoch"),
      executorTerm: ref("epoch"), leaseId: ref("uuid"), leaseExpiresAtPlatform: ref("timestamp_ms"), operation: ref("operation_identity"),
      placement: ref("home_location"), pinnedSignerKeyId: ref("key_id"), signatureValid: bool, nowPlatform: ref("timestamp_ms"),
    }),
    expect: oneOf(
      obj({ outcome: constant("accepted"), reason: constant("current_authority") }),
      obj({ outcome: constant("refused"), reason: enumOf(["wrong_owner", "wrong_agent", "wrong_home", "stale_home_epoch", "stale_executor_term", "wrong_operation", "wrong_lease", "lease_expired", "wrong_signer_location", "unpinned_signer_key", "bad_signature", "signature_expired"]) }),
    ),
  }),
  matrix_publication_enqueue: obj({
    meta: ref("executor_meta"), fence: ref("authority_fence"), expectedPlacementRevision: ref("epoch"),
    moveSerializationRevision: ref("epoch"), outboxId: ref("uuid"), roomId: ref("room_id"),
    transactionId: str(1, 255), payloadSha256: ref("sha256_hex"),
  }),
  matrix_publication_receipt: oneOf(
    obj({ outboxId: ref("uuid"), fence: ref("authority_fence"), moveSerializationRevision: ref("epoch"), state: constant("published"), eventId: ref("event_id"), reason: constant(null) }),
    obj({ outboxId: ref("uuid"), fence: ref("authority_fence"), moveSerializationRevision: ref("epoch"), state: constant("refused"), eventId: constant(null), reason: enumOf(["stale_authority", "move_in_progress", "matrix_error", "effect_unknown"]) }),
    obj({ outboxId: ref("uuid"), fence: ref("authority_fence"), moveSerializationRevision: ref("epoch"), state: constant("sending"), eventId: nullable(ref("event_id")), reason: constant(null) }),
    obj({ outboxId: ref("uuid"), fence: ref("authority_fence"), moveSerializationRevision: ref("epoch"), state: enumOf(["queued", "admitted", "uncertain"]), eventId: nullable(ref("event_id")), reason: nullable(enumOf(["stale_authority", "move_in_progress", "matrix_error", "effect_unknown"])) }),
  ),
  return_report: obj({
    meta: ref("executor_meta"), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"),
    location: ref("home_location"), sourceHomeEpoch: ref("epoch"), eraseEpoch: ref("epoch"), observedPlacementRevision: ref("epoch"), observedMoveId: nullable(ref("uuid")), baseGeneration: ref("epoch"),
    sourceManifestSha256: ref("sha256_hex"), currentManifestSha256: ref("sha256_hex"), divergent: constant(true),
  }),
  conflict_quarantine: obj({
    quarantineId: ref("uuid"), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"),
    sourceLocation: ref("home_location"), sourceHomeEpoch: ref("epoch"), baseGeneration: ref("epoch"),
    sourceManifestSha256: ref("sha256_hex"), currentManifestSha256: ref("sha256_hex"), status: constant("quarantined"),
    autoPromoted: constant(false), autoMerged: constant(false), sessionHistoryIncluded: constant(false),
  }),
  conflict_import: obj({
    meta: ref("platform_meta"), fence: ref("authority_fence"), quarantineId: ref("uuid"), reviewId: ref("uuid"), reviewedBy: ref("user_id"), eraseEpoch: ref("epoch"),
    expectedHomeEpoch: ref("epoch"), expectedPlacementRevision: ref("epoch"), nextPlacementRevision: ref("epoch"),
    parentGeneration: ref("epoch"), generation: ref("epoch"), sourceManifestSha256: ref("sha256_hex"),
    outcome: enumOf(["imported", "refused", "stale_cas"]),
  }),
  erase_location: obj({ location: ref("home_location"), state: enumOf(["erased", "pending_offline"]) }),
  erase_fence: obj({
    erasureId: ref("uuid"), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), eraseEpoch: ref("epoch"),
    issuedAtPlatform: ref("timestamp_ms"), expiresAtPlatform: ref("timestamp_ms"),
  }),
  home_erase_request: obj({
    meta: ref("platform_meta"), eraseFence: ref("erase_fence"), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"),
    homeId: ref("uuid"), expectedPlacementRevision: ref("epoch"), eraseEpoch: ref("epoch"),
    locations: arr(ref("home_location"), { min: 1, max: 32, unique: true }),
    scopes: obj({ workingHome: constant(true), checkpoints: constant(true), snapshots: constant(true), quarantinedConflicts: constant(true), credentials: constant(true) }),
  }),
  home_erase_receipt: obj({
    meta: ref("executor_meta"), eraseFence: ref("erase_fence"), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"),
    eraseEpoch: ref("epoch"), outcome: enumOf(["complete", "pending_offline"]), requestedLocations: arr(ref("home_location"), { min: 1, max: 32, unique: true }),
    coveredLocations: arr(ref("home_location"), { max: 32, unique: true }), locations: arr(ref("erase_location"), { min: 1, max: 32 }),
    resurrection: constant("forbidden"), tombstoneDurable: constant(true),
  }),
  portable_restore_record: obj({
    ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), sourceGeneration: ref("epoch"),
    checkedEraseEpoch: ref("epoch"), browserSessionsOnRestore: constant("excluded"), freshBrowserSignInRequired: constant(true),
  }),
  restore_request: obj({ ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), sourceGeneration: ref("epoch"), observedEraseEpoch: ref("epoch") }),
  erase_tombstone: obj({
    erasureId: ref("uuid"), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), eraseEpoch: ref("epoch"),
    requestedLocations: arr(ref("home_location"), { min: 1, max: 32, unique: true }), erasedLocations: arr(ref("home_location"), { max: 32, unique: true }),
    status: enumOf(["pending_offline", "complete"]), committedAtPlatform: ref("timestamp_ms"),
  }),
  move_arbitration_case: obj({
    current: ref("placement_move"), incoming: ref("placement_move"),
    expect: oneOf(
      obj({ outcome: constant("replay"), reason: enumOf(["same_intent", "already_committed_exact_epoch"]) }),
      obj({ outcome: constant("fresh"), reason: enumOf(["terminal_move_replaced", "committed_history_advanced"]) }),
      obj({ outcome: constant("supersede"), reason: enumOf(["manual_beats_uncommitted_automation", "manual_retargets_uncommitted_manual"]) }),
      obj({ outcome: constant("refused"), reason: enumOf(["committed_epoch_preserved", "committed_epoch_mismatch", "automatic_cannot_supersede", "idempotency_conflict"]) }),
    ),
  }),
  failover_case: obj({
    nowPlatform: ref("timestamp_ms"), lastReadyAtPlatform: nullable(ref("timestamp_ms")), epochCommittedAtPlatform: ref("timestamp_ms"), localClock: ref("timestamp_ms"),
    pendingEvents: int(0, MAX), dueOccurrences: int(0, MAX), homeReachable: bool, homePowerState: enumOf(["awake", "asleep_wakeable", "asleep_not_wakeable", "unknown"]),
    unreachableSincePlatform: ref("timestamp_ms"), wakeAttemptedAtPlatform: nullable(ref("timestamp_ms")),
    currentLocation: ref("home_location"), policy: ref("home_policy"), availableDestinations: arr(ref("home_location"), { max: 32, unique: true }),
    expect: oneOf(
      obj({ outcome: constant("move"), target: ref("home_location"), reason: constant("pending_and_unreachable") }),
      obj({ outcome: constant("wake"), reason: constant("asleep_wakeable"), graceUntilPlatform: ref("timestamp_ms") }),
      obj({ outcome: constant("stay"), reason: enumOf(["no_pending_work", "failover_delay_not_elapsed", "home_ready", "wake_grace_not_elapsed"]) }),
      obj({ outcome: constant("unavailable"), reason: enumOf(["no_enabled_destination", "strictly_local_home_lost", "state_unrecoverable_without_backup"]) }),
    ),
  }),
  idle_return_case: obj({
    idle: bool, currentLocation: ref("home_location"), preferredHome: ref("home_location"), policy: ref("home_policy"),
    expect: oneOf(obj({ outcome: constant("move"), target: ref("home_location"), reason: constant("idle_return_enabled") }), obj({ outcome: constant("refused"), reason: constant("stay_put_policy") }), obj({ outcome: constant("stay"), reason: enumOf(["not_idle", "already_home"]) })),
  }),
  erase_receipt_case: obj({
    request: ref("home_erase_request"), receipt: ref("home_erase_receipt"),
    expect: oneOf(obj({ outcome: constant("accepted"), reason: constant("erase_fence_and_locations_match") }), obj({ outcome: constant("refused"), reason: enumOf(["erase_fence_mismatch", "incomplete_location_coverage"]) })),
  }),
  post_erase_case: obj({
    tombstone: ref("erase_tombstone"), operation: obj({ kind: enumOf(["checkpoint_commit", "conflict_import", "return_report"]), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), eraseEpoch: ref("epoch") }),
    expect: oneOf(obj({ outcome: constant("accepted"), reason: constant("different_home") }), obj({ outcome: constant("refused"), reason: constant("erase_tombstone_fence") })),
  }),
};

const MESSAGES = {
  "home.placement.record": { direction: "platform_internal", schema: ref("placement_record") },
  "home.executor.lease": { direction: "controller_to_computer", schema: ref("executor_lease") },
  "home.mac-executor.key": { direction: "platform_internal", schema: ref("mac_executor_key") },
  "home.mac-executor.key-rotation": { direction: "computer_to_controller", schema: ref("mac_executor_key_rotation") },
  "home.move.request": { direction: "platform_internal", schema: ref("move_request") },
  "home.move.drain": { direction: "controller_to_computer", schema: ref("move_drain") },
  "home.move.commit": { direction: "platform_internal", schema: ref("move_commit") },
  "home.move.abort": { direction: "platform_internal", schema: ref("move_abort") },
  "home.move.supersede": { direction: "platform_internal", schema: ref("move_supersede") },
  "home.checkpoint.manifest": { direction: "computer_to_controller", schema: ref("portable_manifest") },
  "home.checkpoint.capture": { direction: "computer_to_controller", schema: ref("checkpoint_capture") },
  "home.checkpoint.commit": { direction: "platform_internal", schema: ref("portable_checkpoint_commit") },
  "home.checkpoint.result": { direction: "platform_internal", schema: ref("checkpoint_result") },
  "home.readiness.report": { direction: "computer_to_controller", schema: ref("readiness_report") },
  "home.readiness.observation": { direction: "platform_internal", schema: ref("readiness_observation") },
  "home.pending-work.snapshot": { direction: "platform_internal", schema: ref("pending_work_snapshot") },
  "home.policy": { direction: "platform_internal", schema: ref("home_policy") },
  "home.protected-operation": { direction: "platform_internal", schema: ref("protected_operation") },
  "matrix.publication.enqueue": { direction: "computer_to_controller", schema: ref("matrix_publication_enqueue") },
  "matrix.publication.receipt": { direction: "platform_internal", schema: ref("matrix_publication_receipt") },
  "home.return.report": { direction: "computer_to_controller", schema: ref("return_report") },
  "home.conflict.quarantine": { direction: "platform_internal", schema: ref("conflict_quarantine") },
  "home.conflict.import": { direction: "platform_internal", schema: ref("conflict_import") },
  "home.erase.request": { direction: "controller_to_computer", schema: ref("home_erase_request") },
  "home.erase.receipt": { direction: "computer_to_controller", schema: ref("home_erase_receipt") },
  "home.erase.tombstone": { direction: "platform_internal", schema: ref("erase_tombstone") },
  "home.restore.request": { direction: "platform_internal", schema: ref("restore_request") },
  "home.restore.record": { direction: "platform_internal", schema: ref("portable_restore_record") },
  "case.authority_admission": { direction: "conformance", schema: ref("authority_case") },
  "case.move_arbitration": { direction: "conformance", schema: ref("move_arbitration_case") },
  "case.failover": { direction: "conformance", schema: ref("failover_case") },
  "case.idle_return": { direction: "conformance", schema: ref("idle_return_case") },
  "case.erase_receipt": { direction: "conformance", schema: ref("erase_receipt_case") },
  "case.post_erase": { direction: "conformance", schema: ref("post_erase_case") },
};

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, required: true, ...extra });
const INVARIANTS = [
  inv("placement.selected_at_or_above_floor", "home.placement.record", "le", "rollbackFloorGeneration", ["selectedGeneration"]),
  inv("executor_lease.expires_after_issue", "home.executor.lease", "le", "issuedAtPlatform", ["expiresAtPlatform"], { offset: -1 }),
  inv("mac_executor.rotation.expires_after_issue", "home.mac-executor.key-rotation", "le", "meta.issuedAt", ["meta.expiresAt"], { offset: -1 }),
  inv("mac_executor.rotation.expires_within_limit", "home.mac-executor.key-rotation", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("mac_executor.rotation.device_binding", "home.mac-executor.key-rotation", "same", "meta.deviceServiceId", "deviceServiceId"),
  inv("mac_executor.rotation.previous_key_signed", "home.mac-executor.key-rotation", "same", "meta.signerKeyId", "previousKeyId"),
  inv("mac_executor.rotation.next_epoch", "home.mac-executor.key-rotation", "eq", "nextKeyEpoch", ["currentKeyEpoch"], { offset: 1 }),
  inv("mac_executor.rotation.new_key_differs", "home.mac-executor.key-rotation", "not_same", "nextKeyId", "previousKeyId"),
  inv("move.request.expires_within_limit", "home.move.request", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("move.request.source_differs_from_target", "home.move.request", "not_same", "source", "target"),
  inv("move.drain.expires_within_limit", "home.move.drain", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("move.commit.expires_within_limit", "home.move.commit", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("move.commit.source_differs_from_target", "home.move.commit", "not_same", "source", "target"),
  inv("move.abort.expires_within_limit", "home.move.abort", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("move.supersede.expires_within_limit", "home.move.supersede", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("move.commit.epoch_advances", "home.move.commit", "eq", "nextHomeEpoch", ["expectedHomeEpoch"], { offset: 1, when: { path: "outcome", equals: "committed" } }),
  inv("move.commit.revision_advances", "home.move.commit", "eq", "nextPlacementRevision", ["expectedPlacementRevision"], { offset: 1, when: { path: "outcome", equals: "committed" } }),
  inv("move.commit.selected_at_or_above_floor", "home.move.commit", "le", "rollbackFloorGeneration", ["selectedGeneration"], { when: { path: "outcome", equals: "committed" } }),
  inv("move.replay.epoch_exact", "home.move.commit", "eq", "nextHomeEpoch", ["expectedHomeEpoch"], { offset: 1, when: { path: "outcome", equals: "already_committed" } }),
  inv("move.replay.revision_exact", "home.move.commit", "eq", "nextPlacementRevision", ["expectedPlacementRevision"], { offset: 1, when: { path: "outcome", equals: "already_committed" } }),
  inv("manifest.parent_precedes_generation", "home.checkpoint.manifest", "le", "parentGeneration", ["generation"], { offset: -1 }),
  inv("capture.parent_precedes_generation", "home.checkpoint.capture", "le", "parentGeneration", ["generation"], { offset: -1 }),
  inv("checkpoint.capture.expires_within_limit", "home.checkpoint.capture", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("portable_checkpoint.commit.expires_within_limit", "home.checkpoint.commit", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("checkpoint.expected_epoch_matches_fence", "home.checkpoint.commit", "same", "expectedHomeEpoch", "fence.homeEpoch"),
  inv("checkpoint.producing_epoch_matches_fence", "home.checkpoint.commit", "same", "producingHomeEpoch", "fence.homeEpoch"),
  inv("checkpoint.revision_advances", "home.checkpoint.commit", "eq", "nextPlacementRevision", ["expectedPlacementRevision"], { offset: 1, when: { path: "outcome", equals: "committed" } }),
  inv("portable_checkpoint.parent_precedes_generation", "home.checkpoint.commit", "le", "parentGeneration", ["generation"], { offset: -1 }),
  inv("portable_checkpoint.parent_is_selected_generation", "home.checkpoint.commit", "same", "parentGeneration", "selectedGenerationBefore"),
  inv("portable_checkpoint.strictly_advances_selected", "home.checkpoint.commit", "le", "selectedGenerationBefore", ["generation"], { offset: -1 }),
  inv("checkpoint.failure_keeps_selected", "home.checkpoint.result", "same", "selectedGenerationBefore", "selectedGenerationAfter", { when: { path: "outcome", equals: "failed_previous_selected" } }),
  inv("checkpoint.failure_keeps_revision", "home.checkpoint.result", "same", "placementRevisionBefore", "placementRevisionAfter", { when: { path: "outcome", equals: "failed_previous_selected" } }),
  inv("readiness.platform_time_orders_ready", "home.readiness.observation", "le", "lastReadyAtPlatform", ["receivedAtPlatform"]),
  inv("readiness.report.expires_within_limit", "home.readiness.report", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("matrix.publication.expires_within_limit", "matrix.publication.enqueue", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("matrix.publication.serializes_expected_revision", "matrix.publication.enqueue", "same", "moveSerializationRevision", "expectedPlacementRevision"),
  inv("return.report.expires_within_limit", "home.return.report", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("conflict.import.expires_within_limit", "home.conflict.import", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("conflict.import.epoch_matches_fence", "home.conflict.import", "same", "expectedHomeEpoch", "fence.homeEpoch"),
  inv("conflict.import.reviewed_by_owner", "home.conflict.import", "same", "reviewedBy", "fence.ownerUserId"),
  inv("erase.request.expires_within_limit", "home.erase.request", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("erase.receipt.expires_within_limit", "home.erase.receipt", "le", "meta.expiresAt", ["meta.issuedAt"], { offset: 7_200_000 }),
  inv("conflict.import.revision_advances", "home.conflict.import", "eq", "nextPlacementRevision", ["expectedPlacementRevision"], { offset: 1, when: { path: "outcome", equals: "imported" } }),
  inv("conflict.import.parent_precedes_generation", "home.conflict.import", "le", "parentGeneration", ["generation"], { offset: -1, when: { path: "outcome", equals: "imported" } }),
  { id: "erase.complete_has_no_pending_location", message: "home.erase.receipt", op: "count_match", left: "locations", match: { state: "pending_offline" }, count: 0, when: { path: "outcome", equals: "complete" }, required: true },
  inv("erase.complete_covers_requested_locations", "home.erase.receipt", "same", "requestedLocations", "coveredLocations", { when: { path: "outcome", equals: "complete" } }),
  { id: "erase.receipt_reports_every_location", message: "home.erase.receipt", op: "erase_location_coverage", requested: "requestedLocations", covered: "coveredLocations", locations: "locations", location: "location", state: "state", outcome: "outcome", erased: "erased", complete: "complete", required: true },
];

const MACHINES = {
  move: {
    states: ["idle", "requested", "draining", "ready_to_commit", "committed", "aborted", "superseded"], initial: ["idle"], terminal: ["committed", "aborted", "superseded"],
    transitions: [
      ["idle", "requested", "request"], ["requested", "draining", "drain"], ["draining", "ready_to_commit", "quiesced"],
      ["draining", "ready_to_commit", "source_unreachable"], ["ready_to_commit", "committed", "cas_commit"],
      ["requested", "aborted", "abort"], ["draining", "aborted", "abort"], ["ready_to_commit", "aborted", "abort"],
      ["requested", "superseded", "manual_supersedes_automation"], ["draining", "superseded", "manual_supersedes_automation"],
      ["ready_to_commit", "superseded", "manual_supersedes_automation"],
    ],
  },
  sleep_handoff: {
    states: ["idle", "requested", "draining", "ready_to_commit", "committed", "aborted"], initial: ["idle"], terminal: ["committed", "aborted"],
    transitions: [
      ["idle", "requested", "sleep_request"], ["requested", "draining", "best_effort_drain"],
      ["draining", "ready_to_commit", "quiesced"], ["ready_to_commit", "committed", "cas_commit"],
      ["draining", "aborted", "timed_out"], ["draining", "aborted", "source_unreachable"],
    ],
  },
  portable_checkpoint: {
    states: ["dirty", "quiescing", "staging", "uploading", "verifying", "committing", "committed", "previous_selected"], initial: ["dirty"], terminal: ["committed", "previous_selected"],
    transitions: [
      ["dirty", "quiescing", "capture"], ["quiescing", "staging", "writers_quiesced"], ["staging", "uploading", "stable_files_staged"],
      ["uploading", "verifying", "upload_finished"], ["verifying", "committing", "upload_verified"], ["committing", "committed", "epoch_cas"],
      ["quiescing", "previous_selected", "capture_failed"], ["staging", "previous_selected", "capture_failed"],
      ["uploading", "previous_selected", "capture_failed"], ["verifying", "previous_selected", "capture_failed"], ["committing", "previous_selected", "stale_cas"],
    ],
  },
  publication: {
    states: ["queued", "admitted", "sending", "published", "refused", "uncertain"], initial: ["queued"], terminal: ["published", "refused", "uncertain"],
    transitions: [
      ["queued", "admitted", "authority_verified"], ["queued", "refused", "authority_refused"], ["queued", "refused", "move_started"],
      ["admitted", "sending", "serialized_after_move"], ["admitted", "refused", "authority_changed"], ["sending", "published", "matrix_receipt"],
      ["sending", "uncertain", "effect_unknown"],
    ],
  },
  return_conflict: {
    states: ["returned", "quarantined", "reviewed", "importing", "imported", "discarded"], initial: ["returned"], terminal: ["imported", "discarded"],
    transitions: [
      ["returned", "quarantined", "divergence_detected"], ["quarantined", "reviewed", "explicit_review"],
      ["reviewed", "importing", "import_requested"], ["importing", "imported", "new_generation_committed"], ["quarantined", "discarded", "discard"],
    ],
  },
  erase: {
    states: ["active", "requested", "sweeping", "pending_offline", "tombstoned", "complete"], initial: ["active"], terminal: ["complete"],
    transitions: [
      ["active", "requested", "erase_requested"], ["requested", "sweeping", "fence_home"], ["sweeping", "pending_offline", "offline_location"],
      ["sweeping", "tombstoned", "all_locations_erased"], ["pending_offline", "sweeping", "location_returns"],
      ["pending_offline", "tombstoned", "remaining_locations_erased"], ["tombstoned", "complete", "tombstone_committed"],
    ],
  },
};

const owner = "@owner:atum.example";
const agent = T.agentPrincipal;
const homeId = T.generationId;
const macId = "dddddddd-dddd-4ddd-8ddd-dddddddddddd";
const cloud = () => ({ kind: "cloud" });
const mac = () => ({ kind: "mac", deviceServiceId: macId });
const operation = () => ({ kind: "invocation", id: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee" });
const nextKeyId = "D".repeat(43);
const p256Key = "E".repeat(122);
const leaseFence = (overrides = {}) => ({
  ownerUserId: owner, agentPrincipal: agent, homeId, homeEpoch: 4, executorTerm: 12, leaseId: T.leaseId,
  leaseExpiresAtPlatform: T.now + 60_000, ...overrides,
});
const fence = (overrides = {}) => ({ ...leaseFence(), operation: operation(), ...overrides });
const executorMeta = (overrides = {}) => ({ ...meta({ signer: "cloud_workload" }), deviceServiceId: T.computerId, ...overrides });
const failoverEvidence = (overrides = {}) => ({
  pendingWork: { eventLedgerIds: [T.jobId], occurrenceLedgerIds: [], observedAtPlatform: T.now, basis: "durable_event_and_occurrence_ledgers" },
  readiness: {
    homeEpoch: 4, epochCommittedAtPlatform: T.now - 1_800_000, lastReadyAtPlatform: T.now - 900_000,
    observedAtPlatform: T.now, reachable: false, powerState: "unknown", unreachableSincePlatform: T.now - 900_000,
    wakeAttemptedAtPlatform: null, basis: "authenticated_agent_service_readiness",
  },
  ...overrides,
});
const eraseFence = (overrides = {}) => ({
  erasureId: T.migrationId, ownerUserId: owner, agentPrincipal: agent, homeId, eraseEpoch: 5,
  issuedAtPlatform: T.now, expiresAtPlatform: T.now + 60_000, ...overrides,
});
const move = (overrides = {}) => ({
  moveId: T.migrationId, idempotencyKey: T.requestId, intent: "automatic_failover", status: "draining",
  source: cloud(), target: mac(), expectedHomeEpoch: 4, expectedPlacementRevision: 9, requestedAtPlatform: T.now,
  ...overrides,
});
const policy = (overrides = {}) => ({
  ownerUserId: owner, agentPrincipal: agent, revision: 2, backupEnabled: true, neverRunInCloud: false,
  checkpointCadenceMs: 900_000, failoverDelayMs: 900_000, eligibilitySweepMs: 60_000,
  fallbackOrder: [{ destination: cloud(), enabled: true }, { destination: mac(), enabled: true }], returnMode: "stay_put", ...overrides,
});
const manifest = (overrides = {}) => ({
  homeId, generation: 13, parentGeneration: 12, producingHomeEpoch: 4, manifestSha256: T.sha256,
  entries: [
    { category: "memory", path: "memory/facts.json", sha256: "a".repeat(64), bytes: 120, stable: true, fileType: "regular_file", symlinkTraversal: "none" },
    { category: "skills", path: "skills/calendar/SKILL.md", sha256: "b".repeat(64), bytes: 640, stable: true, fileType: "regular_file", symlinkTraversal: "none" },
    { category: "non_secret_config", path: "config/portable.json", sha256: "c".repeat(64), bytes: 80, stable: true, fileType: "regular_file", symlinkTraversal: "none" },
    { category: "routine_definitions", path: "routines/definitions.json", sha256: "d".repeat(64), bytes: 90, stable: true, fileType: "regular_file", symlinkTraversal: "none" },
    { category: "portable_app_data", path: "apps/portable/index.json", sha256: "e".repeat(64), bytes: 210, stable: true, fileType: "regular_file", symlinkTraversal: "none" },
  ],
  contentPolicy: {
    memory: "included", skills: "included", nonSecretConfig: "included", routineDefinitions: "included", portableAppData: "included",
    sessionHistoryStateDb: "excluded", packages: "excluded", browserSessions: "excluded", machineWorkspace: "excluded", credentials: "excluded_all",
  },
  encryption: { encrypted: true, keyScope: "owner_agent_home", credentialMaterialIncluded: false },
  ...overrides,
});

function addedFixtures() {
  const authorityCase = (kind, presented, trusted, expect) => fixture("case.authority_admission", { kind, presented, trusted, expect });
  const trusted = { ownerUserId: owner, agentPrincipal: agent, homeId, homeEpoch: 4, executorTerm: 12, leaseId: T.leaseId, leaseExpiresAtPlatform: T.now + 60_000, operation: operation(), placement: cloud(), pinnedSignerKeyId: T.keyId, signatureValid: true, nowPlatform: T.now };
  const placement = { ownerUserId: owner, agentPrincipal: agent, homeId, location: cloud(), homeEpoch: 4, placementRevision: 9, selectedGeneration: 12, rollbackFloorGeneration: 10, activeMove: null, policyRevision: 2 };
  const checkpointCommit = {
    meta: meta(), fence: fence(), expectedHomeEpoch: 4, expectedPlacementRevision: 9, nextPlacementRevision: 10,
    generation: 13, selectedGenerationBefore: 12, parentGeneration: 12, producingHomeEpoch: 4, eraseEpoch: 1, manifestSha256: T.sha256, uploadVerified: true, outcome: "committed",
  };
  const manifestEntry = (category, path, overrides = {}) => ({ category, path, sha256: "a".repeat(64), bytes: 1, stable: true, fileType: "regular_file", symlinkTraversal: "none", ...overrides });
  const skippedPath = (category, reasonCode, pathSha256) => ({ category, reasonCode, count: 1, pathSha256 });
  const eraseRequestValue = { meta: meta(), eraseFence: eraseFence(), ownerUserId: owner, agentPrincipal: agent, homeId, expectedPlacementRevision: 9, eraseEpoch: 5, locations: [cloud(), mac()], scopes: { workingHome: true, checkpoints: true, snapshots: true, quarantinedConflicts: true, credentials: true } };
  const completeEraseReceipt = { meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId }), eraseFence: eraseFence(), ownerUserId: owner, agentPrincipal: agent, homeId, eraseEpoch: 5, outcome: "complete", requestedLocations: [cloud(), mac()], coveredLocations: [cloud(), mac()], locations: [{ location: cloud(), state: "erased" }, { location: mac(), state: "erased" }], resurrection: "forbidden", tombstoneDurable: true };
  const tombstone = { erasureId: T.migrationId, ownerUserId: owner, agentPrincipal: agent, homeId, eraseEpoch: 5, requestedLocations: [cloud(), mac()], erasedLocations: [cloud(), mac()], status: "complete", committedAtPlatform: T.now };
  return {
    "fixtures/placement.record.cloud.json": fixture("home.placement.record", placement),
    "fixtures/placement.record.mac.json": fixture("home.placement.record", { ...placement, location: mac(), homeEpoch: 5, placementRevision: 10 }),
    "fixtures/reject-placement-committed-active-move.json": fixture("home.placement.record", { ...placement, activeMove: move({ status: "committed" }) }, "reject", "variant"),
    "fixtures/reject-placement-below-floor.json": fixture("home.placement.record", { ...placement, selectedGeneration: 9 }, "reject", "invariant"),
    "fixtures/reject-placement-mac-without-device.json": fixture("home.placement.record", { ...placement, location: { kind: "mac" } }, "reject", "variant"),
    "fixtures/executor.lease.mac.json": fixture("home.executor.lease", { fence: leaseFence(), location: mac(), issuedAtPlatform: T.now, expiresAtPlatform: T.now + 60_000, status: "active" }),
    "fixtures/executor.lease.renewed-same-expiry.json": fixture("home.executor.lease", { fence: leaseFence({ leaseId: T.jobId }), location: mac(), issuedAtPlatform: T.now + 1, expiresAtPlatform: T.now + 60_000, status: "active" }),
    "fixtures/reject-executor-lease-nonpositive-window.json": fixture("home.executor.lease", { fence: leaseFence(), location: mac(), issuedAtPlatform: T.now, expiresAtPlatform: T.now, status: "active" }, "reject", "invariant"),
    "fixtures/mac-executor.key.json": fixture("home.mac-executor.key", { deviceServiceId: macId, keyEpoch: 3, keyId: T.keyId, publicKey: p256Key, status: "active", activatedAtPlatform: T.now - 86_400_000, retiredAtPlatform: null }),
    "fixtures/mac-executor.key-rotation.json": fixture("home.mac-executor.key-rotation", { meta: executorMeta({ signer: "mac_executor", signerKeyId: T.keyId, deviceServiceId: macId }), deviceServiceId: macId, previousKeyId: T.keyId, currentKeyEpoch: 3, nextKeyEpoch: 4, nextKeyId, nextPublicKey: p256Key }),
    "fixtures/reject-mac-executor-rotation-wrong-device.json": fixture("home.mac-executor.key-rotation", { meta: executorMeta({ signer: "mac_executor", signerKeyId: T.keyId, deviceServiceId: T.computerId }), deviceServiceId: macId, previousKeyId: T.keyId, currentKeyEpoch: 3, nextKeyEpoch: 4, nextKeyId, nextPublicKey: p256Key }, "reject", "invariant"),
    "fixtures/reject-mac-executor-rotation-unpinned-key.json": fixture("home.mac-executor.key-rotation", { meta: executorMeta({ signer: "mac_executor", signerKeyId: nextKeyId, deviceServiceId: macId }), deviceServiceId: macId, previousKeyId: T.keyId, currentKeyEpoch: 3, nextKeyEpoch: 4, nextKeyId, nextPublicKey: p256Key }, "reject", "invariant"),
    "fixtures/reject-mac-executor-rotation-skips-epoch.json": fixture("home.mac-executor.key-rotation", { meta: executorMeta({ signer: "mac_executor", signerKeyId: T.keyId, deviceServiceId: macId }), deviceServiceId: macId, previousKeyId: T.keyId, currentKeyEpoch: 3, nextKeyEpoch: 5, nextKeyId, nextPublicKey: p256Key }, "reject", "invariant"),
    "fixtures/reject-mac-executor-rotation-same-key.json": fixture("home.mac-executor.key-rotation", { meta: executorMeta({ signer: "mac_executor", signerKeyId: T.keyId, deviceServiceId: macId }), deviceServiceId: macId, previousKeyId: T.keyId, currentKeyEpoch: 3, nextKeyEpoch: 4, nextKeyId: T.keyId, nextPublicKey: p256Key }, "reject", "invariant"),
    "fixtures/reject-mac-executor-rotation-window.json": fixture("home.mac-executor.key-rotation", { meta: executorMeta({ signer: "mac_executor", signerKeyId: T.keyId, deviceServiceId: macId, expiresAt: T.now + 7_200_001 }), deviceServiceId: macId, previousKeyId: T.keyId, currentKeyEpoch: 3, nextKeyEpoch: 4, nextKeyId, nextPublicKey: p256Key }, "reject", "invariant"),
    "fixtures/reject-mac-executor-rotation-nonpositive-window.json": fixture("home.mac-executor.key-rotation", { meta: executorMeta({ signer: "mac_executor", signerKeyId: T.keyId, deviceServiceId: macId, expiresAt: T.now }), deviceServiceId: macId, previousKeyId: T.keyId, currentKeyEpoch: 3, nextKeyEpoch: 4, nextKeyId, nextPublicKey: p256Key }, "reject", "invariant"),
    "fixtures/move.request.manual.json": fixture("home.move.request", { ...moveBaseValue(), intent: "manual", priority: "manual", trigger: "owner_request" }),
    "fixtures/move.request.automatic.json": fixture("home.move.request", { ...moveBaseValue(), intent: "automatic_failover", priority: "automatic", trigger: "pending_unreachable", evidence: failoverEvidence() }),
    "fixtures/move.request.go-home-idle.json": fixture("home.move.request", { ...moveBaseValue(), intent: "go_home_when_idle", priority: "automatic", trigger: "idle_return" }),
    "fixtures/move.request.sleep.json": fixture("home.move.request", { ...moveBaseValue(), intent: "sleep_handoff", priority: "best_effort", trigger: "sleep_signal" }),
    "fixtures/reject-move-manual-as-automatic.json": fixture("home.move.request", { ...moveBaseValue(), intent: "manual", priority: "automatic", trigger: "owner_request" }, "reject", "variant"),
    "fixtures/reject-move-request-window.json": fixture("home.move.request", { ...moveBaseValue(), meta: meta({ expiresAt: T.now + 7_200_001 }), intent: "automatic_failover", priority: "automatic", trigger: "pending_unreachable", evidence: failoverEvidence() }, "reject", "invariant"),
    "fixtures/reject-move-automatic-no-evidence.json": fixture("home.move.request", { ...moveBaseValue(), intent: "automatic_failover", priority: "automatic", trigger: "pending_unreachable" }, "reject", "variant"),
    "fixtures/reject-move-automatic-no-pending-ledger.json": fixture("home.move.request", { ...moveBaseValue(), intent: "automatic_failover", priority: "automatic", trigger: "pending_unreachable", evidence: failoverEvidence({ pendingWork: { eventLedgerIds: [], occurrenceLedgerIds: [], observedAtPlatform: T.now, basis: "durable_event_and_occurrence_ledgers" } }) }, "reject", "variant"),
    "fixtures/reject-move-same-source-target.json": fixture("home.move.request", { ...moveBaseValue(), target: cloud(), intent: "manual", priority: "manual", trigger: "owner_request" }, "reject", "invariant"),
    "fixtures/move.drain.json": fixture("home.move.drain", { meta: meta(), moveId: T.migrationId, fence: fence(), deadlineAtPlatform: T.now + 30_000, mode: "ordinary", result: "quiesced", fallback: "none" }),
    "fixtures/move.sleep-handoff.deferred.json": fixture("home.move.drain", { meta: meta(), moveId: T.migrationId, fence: fence(), deadlineAtPlatform: T.now + 5_000, mode: "best_effort_sleep", result: "timed_out", fallback: "ordinary_slow_rule" }),
    "fixtures/reject-move-sleep-failure-without-slow-fallback.json": fixture("home.move.drain", { meta: meta(), moveId: T.migrationId, fence: fence(), deadlineAtPlatform: T.now + 5_000, mode: "best_effort_sleep", result: "timed_out", fallback: "none" }, "reject", "variant"),
    "fixtures/reject-move-drain-window.json": fixture("home.move.drain", { meta: meta({ expiresAt: T.now + 7_200_001 }), moveId: T.migrationId, fence: fence(), deadlineAtPlatform: T.now + 30_000, mode: "ordinary", result: "quiesced", fallback: "none" }, "reject", "invariant"),
    "fixtures/move.commit.json": fixture("home.move.commit", { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, source: cloud(), target: mac(), expectedHomeEpoch: 4, nextHomeEpoch: 5, expectedPlacementRevision: 9, nextPlacementRevision: 10, selectedGeneration: 13, rollbackFloorGeneration: 10, outcome: "committed", committedAtPlatform: T.now }),
    "fixtures/reject-move-commit-skips-epoch.json": fixture("home.move.commit", { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, source: cloud(), target: mac(), expectedHomeEpoch: 4, nextHomeEpoch: 6, expectedPlacementRevision: 9, nextPlacementRevision: 10, selectedGeneration: 13, rollbackFloorGeneration: 10, outcome: "committed", committedAtPlatform: T.now }, "reject", "invariant"),
    "fixtures/reject-move-commit-skips-revision.json": fixture("home.move.commit", { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, source: cloud(), target: mac(), expectedHomeEpoch: 4, nextHomeEpoch: 5, expectedPlacementRevision: 9, nextPlacementRevision: 11, selectedGeneration: 13, rollbackFloorGeneration: 10, outcome: "committed", committedAtPlatform: T.now }, "reject", "invariant"),
    "fixtures/reject-move-commit-below-floor.json": fixture("home.move.commit", { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, source: cloud(), target: mac(), expectedHomeEpoch: 4, nextHomeEpoch: 5, expectedPlacementRevision: 9, nextPlacementRevision: 10, selectedGeneration: 9, rollbackFloorGeneration: 10, outcome: "committed", committedAtPlatform: T.now }, "reject", "invariant"),
    "fixtures/reject-move-commit-window.json": fixture("home.move.commit", { meta: meta({ expiresAt: T.now + 7_200_001 }), moveId: T.migrationId, idempotencyKey: T.requestId, source: cloud(), target: mac(), expectedHomeEpoch: 4, nextHomeEpoch: 5, expectedPlacementRevision: 9, nextPlacementRevision: 10, selectedGeneration: 13, rollbackFloorGeneration: 10, outcome: "committed", committedAtPlatform: T.now }, "reject", "invariant"),
    "fixtures/reject-move-commit-same-source-target.json": fixture("home.move.commit", { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, source: cloud(), target: cloud(), expectedHomeEpoch: 4, nextHomeEpoch: 5, expectedPlacementRevision: 9, nextPlacementRevision: 10, selectedGeneration: 13, rollbackFloorGeneration: 10, outcome: "committed", committedAtPlatform: T.now }, "reject", "invariant"),
    "fixtures/reject-move-already-committed-wrong-epoch.json": fixture("home.move.commit", { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, source: cloud(), target: mac(), expectedHomeEpoch: 4, nextHomeEpoch: 6, expectedPlacementRevision: 9, nextPlacementRevision: 11, selectedGeneration: 13, rollbackFloorGeneration: 10, outcome: "already_committed", committedAtPlatform: T.now }, "reject", "invariant"),
    "fixtures/move.abort.json": fixture("home.move.abort", { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, expectedHomeEpoch: 4, expectedPlacementRevision: 9, reason: "drain_failed", outcome: "aborted" }),
    "fixtures/move.abort-committed-preserved.json": fixture("home.move.abort", { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, expectedHomeEpoch: 4, expectedPlacementRevision: 9, reason: "owner_cancelled", outcome: "committed_epoch_preserved" }),
    "fixtures/reject-move-abort-window.json": fixture("home.move.abort", { meta: meta({ expiresAt: T.now + 7_200_001 }), moveId: T.migrationId, idempotencyKey: T.requestId, expectedHomeEpoch: 4, expectedPlacementRevision: 9, reason: "drain_failed", outcome: "aborted" }, "reject", "invariant"),
    "fixtures/move.supersede.manual.json": fixture("home.move.supersede", { meta: meta(), winningMoveId: T.requestId, supersededMoveId: T.migrationId, expectedHomeEpoch: 4, expectedPlacementRevision: 9, winningIntent: "manual", supersededIntent: "automatic_failover", outcome: "superseded" }),
    "fixtures/reject-move-supersede-manual.json": fixture("home.move.supersede", { meta: meta(), winningMoveId: T.requestId, supersededMoveId: T.migrationId, expectedHomeEpoch: 4, expectedPlacementRevision: 9, winningIntent: "automatic_failover", supersededIntent: "manual", outcome: "superseded" }, "reject", "const"),
    "fixtures/reject-move-supersede-window.json": fixture("home.move.supersede", { meta: meta({ expiresAt: T.now + 7_200_001 }), winningMoveId: T.requestId, supersededMoveId: T.migrationId, expectedHomeEpoch: 4, expectedPlacementRevision: 9, winningIntent: "manual", supersededIntent: "automatic_failover", outcome: "superseded" }, "reject", "invariant"),
    "fixtures/checkpoint.manifest.json": fixture("home.checkpoint.manifest", manifest()),
    "fixtures/checkpoint.manifest.ordinary-names.json": fixture("home.checkpoint.manifest", manifest({ entries: [
      manifestEntry("memory", "memory/ghi-chú hôm nay.md"),
      manifestEntry("memory", "memory/secret-santa.md"),
      manifestEntry("skills", "skills/token-counter/SKILL.md"),
      manifestEntry("skills", "skills/calendar/package.json"),
      manifestEntry("skills", "skills/calendar/pnpm-lock.yaml"),
      manifestEntry("non_secret_config", "config/profiles/personal.json"),
    ] })),
    "fixtures/checkpoint.manifest.mixed-capture-result.json": fixture("home.checkpoint.manifest", manifest({ entries: [
      manifestEntry("memory", "memory/ghi-chú hôm nay.md"),
      manifestEntry("skills", "skills/token-counter/SKILL.md"),
    ] })),
    "fixtures/reject-checkpoint-manifest-parent.json": fixture("home.checkpoint.manifest", manifest({ parentGeneration: 13 }), "reject", "invariant"),
    "fixtures/reject-checkpoint-manifest-browser-session.json": fixture("home.checkpoint.manifest", manifest({ contentPolicy: { ...manifest().contentPolicy, browserSessions: "included" } }), "reject", "const"),
    "fixtures/reject-checkpoint-manifest-unencrypted.json": fixture("home.checkpoint.manifest", manifest({ encryption: { encrypted: false, keyScope: "owner_agent_home", credentialMaterialIncluded: false } }), "reject", "const"),
    "fixtures/reject-checkpoint-manifest-credential-material.json": fixture("home.checkpoint.manifest", manifest({ encryption: { encrypted: true, keyScope: "owner_agent_home", credentialMaterialIncluded: true } }), "reject", "const"),
    "fixtures/reject-checkpoint-path-state-db.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/state.db")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-session-db.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/session.db")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-env.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("non_secret_config", "config/.env")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-credential.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("non_secret_config", "config/credentials-prod.json")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-cookies.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/Cookies")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-default-cookies.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/Default/Cookies")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-auth-json.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("non_secret_config", "config/auth.json")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-id-rsa.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("non_secret_config", "config/id_rsa")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-netrc.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("non_secret_config", "config/.netrc")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-npmrc.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("non_secret_config", "config/.npmrc")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-pem.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("non_secret_config", "config/key.pem")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-ssh-ed25519.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("non_secret_config", "config/.ssh/id_ed25519")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-db.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/x.db")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-db-wal.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/state.db-wal")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-db-shm.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/sessions.db-shm")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-browser-profile.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("portable_app_data", "apps/portable/browser/profile/data.json")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-node-modules.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("skills", "skills/calendar/node_modules/pkg/index.js")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-package-tree.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("skills", "skills/calendar/site-packages/pkg/init.py")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-workspace.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("portable_app_data", "apps/portable/workspace/project.txt")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-parent.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/../state.json")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-absolute.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "/memory/facts.json")] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-symlink-escape.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "memory/facts.json", { fileType: "symlink", symlinkTraversal: "escaped" })] }), "reject", "variant"),
    "fixtures/reject-checkpoint-path-wrong-category.json": fixture("home.checkpoint.manifest", manifest({ entries: [manifestEntry("memory", "skills/calendar/SKILL.md")] }), "reject", "variant"),
    "fixtures/checkpoint.capture.json": fixture("home.checkpoint.capture", { meta: executorMeta(), fence: fence(), expectedPlacementRevision: 9, generation: 13, parentGeneration: 12, dirty: true, reason: "cadence_dirty", manifestSha256: T.sha256, includedFiles: 5, skipped: [], consistency: { writersQuiesced: true, sqliteMethod: "sqlite_backup", stableFilesStaged: true } }),
    "fixtures/checkpoint.capture.mixed-skips.json": fixture("home.checkpoint.capture", { meta: executorMeta(), fence: fence(), expectedPlacementRevision: 9, generation: 13, parentGeneration: 12, dirty: true, reason: "manual", manifestSha256: T.sha256, includedFiles: 2, skipped: [skippedPath("memory", "database_or_sidecar", "1".repeat(64)), skippedPath("non_secret_config", "credential_or_key_material", "2".repeat(64)), skippedPath("skills", "package_tree", "3".repeat(64))], consistency: { writersQuiesced: true, sqliteMethod: "sqlite_backup", stableFilesStaged: true } }),
    "fixtures/reject-checkpoint-mid-write.json": fixture("home.checkpoint.capture", { meta: executorMeta(), fence: fence(), expectedPlacementRevision: 9, generation: 13, parentGeneration: 12, dirty: true, reason: "cadence_dirty", manifestSha256: T.sha256, includedFiles: 5, skipped: [], consistency: { writersQuiesced: false, sqliteMethod: "sqlite_backup", stableFilesStaged: true } }, "reject", "const"),
    "fixtures/reject-checkpoint-capture-parent.json": fixture("home.checkpoint.capture", { meta: executorMeta(), fence: fence(), expectedPlacementRevision: 9, generation: 13, parentGeneration: 13, dirty: true, reason: "cadence_dirty", manifestSha256: T.sha256, includedFiles: 5, skipped: [], consistency: { writersQuiesced: true, sqliteMethod: "sqlite_backup", stableFilesStaged: true } }, "reject", "invariant"),
    "fixtures/reject-checkpoint-capture-window.json": fixture("home.checkpoint.capture", { meta: executorMeta({ expiresAt: T.now + 7_200_001 }), fence: fence(), expectedPlacementRevision: 9, generation: 13, parentGeneration: 12, dirty: true, reason: "cadence_dirty", manifestSha256: T.sha256, includedFiles: 5, skipped: [], consistency: { writersQuiesced: true, sqliteMethod: "sqlite_backup", stableFilesStaged: true } }, "reject", "invariant"),
    "fixtures/checkpoint.portable.commit.json": fixture("home.checkpoint.commit", checkpointCommit),
    "fixtures/reject-checkpoint-unverified-upload.json": fixture("home.checkpoint.commit", { ...checkpointCommit, uploadVerified: false }, "reject", "variant"),
    "fixtures/checkpoint.verification-failed.json": fixture("home.checkpoint.commit", { ...checkpointCommit, uploadVerified: false, outcome: "verification_failed", nextPlacementRevision: 9 }),
    "fixtures/reject-checkpoint-stale-epoch.json": fixture("home.checkpoint.commit", { ...checkpointCommit, expectedHomeEpoch: 3 }, "reject", "invariant"),
    "fixtures/reject-checkpoint-wrong-producing-epoch.json": fixture("home.checkpoint.commit", { ...checkpointCommit, producingHomeEpoch: 3 }, "reject", "invariant"),
    "fixtures/reject-checkpoint-skips-placement-revision.json": fixture("home.checkpoint.commit", { ...checkpointCommit, nextPlacementRevision: 11 }, "reject", "invariant"),
    "fixtures/reject-portable-checkpoint-parent.json": fixture("home.checkpoint.commit", { ...checkpointCommit, parentGeneration: 13 }, "reject", "invariant"),
    "fixtures/reject-checkpoint-parent-not-selected.json": fixture("home.checkpoint.commit", { ...checkpointCommit, parentGeneration: 11 }, "reject", "invariant"),
    "fixtures/reject-checkpoint-stale-self-consistent-generation.json": fixture("home.checkpoint.commit", { ...checkpointCommit, generation: 12, parentGeneration: 11, selectedGenerationBefore: 12 }, "reject", "invariant"),
    "fixtures/reject-portable-checkpoint-window.json": fixture("home.checkpoint.commit", { ...checkpointCommit, meta: meta({ expiresAt: T.now + 7_200_001 }) }, "reject", "invariant"),
    "fixtures/checkpoint.result.committed.json": fixture("home.checkpoint.result", { checkpointId: T.jobId, outcome: "committed", generation: 13, selectedGeneration: 13, placementRevision: 10, manifestSha256: T.sha256 }),
    "fixtures/checkpoint.result.failed.json": fixture("home.checkpoint.result", { checkpointId: T.jobId, outcome: "failed_previous_selected", attemptedGeneration: 13, selectedGenerationBefore: 12, selectedGenerationAfter: 12, placementRevisionBefore: 9, placementRevisionAfter: 9, reason: "upload_failed" }),
    "fixtures/reject-failed-checkpoint-selects-attempt.json": fixture("home.checkpoint.result", { checkpointId: T.jobId, outcome: "failed_previous_selected", attemptedGeneration: 13, selectedGenerationBefore: 12, selectedGenerationAfter: 13, placementRevisionBefore: 9, placementRevisionAfter: 9, reason: "upload_failed" }, "reject", "invariant"),
    "fixtures/reject-failed-checkpoint-advances-revision.json": fixture("home.checkpoint.result", { checkpointId: T.jobId, outcome: "failed_previous_selected", attemptedGeneration: 13, selectedGenerationBefore: 12, selectedGenerationAfter: 12, placementRevisionBefore: 9, placementRevisionAfter: 10, reason: "upload_failed" }, "reject", "invariant"),
    "fixtures/readiness.report.mac.json": fixture("home.readiness.report", { meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId }), fence: leaseFence(), reportedAtLocal: T.now - 3_600_000, powerState: "asleep_wakeable", checks: { homeAccessible: true, runtimeUsable: true, matrixIntakeWorking: true } }),
    "fixtures/reject-readiness-unauthenticated-signer.json": fixture("home.readiness.report", { meta: executorMeta({ signer: "platform_controller" }), fence: leaseFence(), reportedAtLocal: T.now, powerState: "awake", checks: { homeAccessible: true, runtimeUsable: true, matrixIntakeWorking: true } }, "reject", "enum"),
    "fixtures/reject-readiness-report-window.json": fixture("home.readiness.report", { meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId, expiresAt: T.now + 7_200_001 }), fence: leaseFence(), reportedAtLocal: T.now, powerState: "awake", checks: { homeAccessible: true, runtimeUsable: true, matrixIntakeWorking: true } }, "reject", "invariant"),
    "fixtures/readiness.observation.json": fixture("home.readiness.observation", { ownerUserId: owner, agentPrincipal: agent, homeId, homeEpoch: 4, receivedAtPlatform: T.now, lastReadyAtPlatform: T.now - 10_000, reachable: true, powerState: "awake", basis: "authenticated_agent_service_readiness" }),
    "fixtures/reject-readiness-future-platform-time.json": fixture("home.readiness.observation", { ownerUserId: owner, agentPrincipal: agent, homeId, homeEpoch: 4, receivedAtPlatform: T.now, lastReadyAtPlatform: T.now + 1, reachable: true, powerState: "awake", basis: "authenticated_agent_service_readiness" }, "reject", "invariant"),
    "fixtures/reject-readiness-reachable-not-wakeable.json": fixture("home.readiness.observation", { ownerUserId: owner, agentPrincipal: agent, homeId, homeEpoch: 4, receivedAtPlatform: T.now, lastReadyAtPlatform: T.now - 1, reachable: true, powerState: "asleep_not_wakeable", basis: "authenticated_agent_service_readiness" }, "reject", "variant"),
    "fixtures/pending-work.routine-offline.json": fixture("home.pending-work.snapshot", { ownerUserId: owner, agentPrincipal: agent, observedAtPlatform: T.now, eventLedger: [], occurrenceLedger: [{ id: T.jobId, state: "due", dueAt: T.now - 60_000 }], basis: "durable_event_and_occurrence_ledgers", visibleReplyStateIgnored: true }),
    "fixtures/reject-pending-work-visible-reply-basis.json": fixture("home.pending-work.snapshot", { ownerUserId: owner, agentPrincipal: agent, observedAtPlatform: T.now, eventLedger: [], occurrenceLedger: [], basis: "visible_reply", visibleReplyStateIgnored: true }, "reject", "const"),
    "fixtures/home.policy.default.json": fixture("home.policy", policy()),
    "fixtures/home.policy.strict-local-no-backup.json": fixture("home.policy", policy({ backupEnabled: false, neverRunInCloud: true, fallbackOrder: [{ destination: cloud(), enabled: false }, { destination: mac(), enabled: true }] })),
    "fixtures/reject-home-policy-slow-sweep.json": fixture("home.policy", policy({ eligibilitySweepMs: 600_000 }), "reject", "variant"),
    "fixtures/reject-home-policy-never-cloud-enabled.json": fixture("home.policy", policy({ neverRunInCloud: true, fallbackOrder: [{ destination: cloud(), enabled: true }, { destination: mac(), enabled: true }] }), "reject", "variant"),
    ...Object.fromEntries(["work_admission", "checkpoint", "connector_effect", "device_effect", "matrix_publication"].map((kind) => [
      `fixtures/protected-operation.${kind}.json`, fixture("home.protected-operation", { kind, meta: executorMeta(), fence: fence(), placement: cloud(), requestedAtPlatform: T.now }),
    ])),
    ...Object.fromEntries(["work_admission", "checkpoint", "connector_effect", "device_effect", "matrix_publication"].flatMap((kind) => {
      const macTrusted = { ...trusted, placement: mac(), pinnedSignerKeyId: T.keyId };
      const macPresented = { meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId }), fence: fence() };
      return [
        [`fixtures/authority.${kind}.accepted.json`, authorityCase(kind, { meta: executorMeta(), fence: fence() }, trusted, { outcome: "accepted", reason: "current_authority" })],
        [`fixtures/authority.${kind}.stale-epoch.json`, authorityCase(kind, { meta: executorMeta(), fence: fence({ homeEpoch: 3 }) }, trusted, { outcome: "refused", reason: "stale_home_epoch" })],
        [`fixtures/authority.${kind}.stale-term.json`, authorityCase(kind, { meta: executorMeta(), fence: fence({ executorTerm: 11 }) }, trusted, { outcome: "refused", reason: "stale_executor_term" })],
        [`fixtures/authority.${kind}.wrong-lease.json`, authorityCase(kind, { meta: executorMeta(), fence: fence({ leaseId: T.jobId }) }, trusted, { outcome: "refused", reason: "wrong_lease" })],
        [`fixtures/authority.${kind}.cloud-signer-on-mac.json`, authorityCase(kind, { meta: executorMeta(), fence: fence() }, macTrusted, { outcome: "refused", reason: "wrong_signer_location" })],
        [`fixtures/authority.${kind}.wrong-mac-location.json`, authorityCase(kind, { ...macPresented, meta: executorMeta({ signer: "mac_executor", deviceServiceId: T.computerId }) }, macTrusted, { outcome: "refused", reason: "wrong_signer_location" })],
      ];
    })),
    "fixtures/authority.expired-platform-lease.json": authorityCase("work_admission", { meta: executorMeta(), fence: fence({ leaseExpiresAtPlatform: T.now }) }, { ...trusted, leaseExpiresAtPlatform: T.now }, { outcome: "refused", reason: "lease_expired" }),
    "fixtures/authority.renewed-lease-same-expiry.json": authorityCase("work_admission", { meta: executorMeta(), fence: fence({ leaseId: T.jobId }) }, { ...trusted, leaseId: T.jobId }, { outcome: "accepted", reason: "current_authority" }),
    "fixtures/authority.unpinned-mac-key.json": authorityCase("work_admission", { meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId, signerKeyId: nextKeyId }), fence: fence() }, { ...trusted, placement: mac() }, { outcome: "refused", reason: "unpinned_signer_key" }),
    "fixtures/authority.bad-signature.json": authorityCase("work_admission", { meta: executorMeta(), fence: fence() }, { ...trusted, signatureValid: false }, { outcome: "refused", reason: "bad_signature" }),
    "fixtures/authority.signature-expired.json": authorityCase("work_admission", { meta: executorMeta({ issuedAt: T.now - 60_000, expiresAt: T.now }), fence: fence() }, trusted, { outcome: "refused", reason: "signature_expired" }),
    "fixtures/matrix.publication.enqueue.json": fixture("matrix.publication.enqueue", { meta: executorMeta(), fence: fence(), expectedPlacementRevision: 9, moveSerializationRevision: 9, outboxId: T.jobId, roomId: "!room:atum.example", transactionId: "agent-home-12", payloadSha256: T.sha256 }),
    "fixtures/matrix.publication.receipt.json": fixture("matrix.publication.receipt", { outboxId: T.jobId, fence: fence(), moveSerializationRevision: 9, state: "published", eventId: "$event:atum.example", reason: null }),
    "fixtures/reject-matrix-publication-window.json": fixture("matrix.publication.enqueue", { meta: executorMeta({ expiresAt: T.now + 7_200_001 }), fence: fence(), expectedPlacementRevision: 9, moveSerializationRevision: 9, outboxId: T.jobId, roomId: "!room:atum.example", transactionId: "agent-home-12", payloadSha256: T.sha256 }, "reject", "invariant"),
    "fixtures/reject-matrix-publication-direct-token.json": fixture("matrix.publication.enqueue", { meta: executorMeta(), fence: fence(), expectedPlacementRevision: 9, moveSerializationRevision: 9, outboxId: T.jobId, roomId: "!room:atum.example", transactionId: "agent-home-12", payloadSha256: T.sha256, accessToken: "forbidden" }, "reject", "forbidden_field"),
    "fixtures/reject-matrix-publication-serialization-revision.json": fixture("matrix.publication.enqueue", { meta: executorMeta(), fence: fence(), expectedPlacementRevision: 9, moveSerializationRevision: 8, outboxId: T.jobId, roomId: "!room:atum.example", transactionId: "agent-home-12", payloadSha256: T.sha256 }, "reject", "invariant"),
    "fixtures/reject-publication-refused-with-event.json": fixture("matrix.publication.receipt", { outboxId: T.jobId, fence: fence(), moveSerializationRevision: 9, state: "refused", eventId: "$event:atum.example", reason: "stale_authority" }, "reject", "variant"),
    "fixtures/reject-publication-sending-with-reason.json": fixture("matrix.publication.receipt", { outboxId: T.jobId, fence: fence(), moveSerializationRevision: 9, state: "sending", eventId: null, reason: "move_in_progress" }, "reject", "variant"),
    "fixtures/home.return.report.json": fixture("home.return.report", { meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId }), ownerUserId: owner, agentPrincipal: agent, homeId, location: mac(), sourceHomeEpoch: 3, eraseEpoch: 1, observedPlacementRevision: 9, observedMoveId: null, baseGeneration: 12, sourceManifestSha256: "a".repeat(64), currentManifestSha256: "b".repeat(64), divergent: true }),
    "fixtures/home.return.mac-woke-during-move.json": fixture("home.return.report", { meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId }), ownerUserId: owner, agentPrincipal: agent, homeId, location: mac(), sourceHomeEpoch: 3, eraseEpoch: 1, observedPlacementRevision: 10, observedMoveId: T.migrationId, baseGeneration: 12, sourceManifestSha256: "a".repeat(64), currentManifestSha256: "b".repeat(64), divergent: true }),
    "fixtures/reject-home-return-window.json": fixture("home.return.report", { meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId, expiresAt: T.now + 7_200_001 }), ownerUserId: owner, agentPrincipal: agent, homeId, location: mac(), sourceHomeEpoch: 3, eraseEpoch: 1, observedPlacementRevision: 9, observedMoveId: null, baseGeneration: 12, sourceManifestSha256: "a".repeat(64), currentManifestSha256: "b".repeat(64), divergent: true }, "reject", "invariant"),
    "fixtures/home.conflict.quarantine.json": fixture("home.conflict.quarantine", { quarantineId: T.migrationId, ownerUserId: owner, agentPrincipal: agent, homeId, sourceLocation: mac(), sourceHomeEpoch: 3, baseGeneration: 12, sourceManifestSha256: "a".repeat(64), currentManifestSha256: "b".repeat(64), status: "quarantined", autoPromoted: false, autoMerged: false, sessionHistoryIncluded: false }),
    "fixtures/reject-conflict-auto-promoted.json": fixture("home.conflict.quarantine", { quarantineId: T.migrationId, ownerUserId: owner, agentPrincipal: agent, homeId, sourceLocation: mac(), sourceHomeEpoch: 3, baseGeneration: 12, sourceManifestSha256: "a".repeat(64), currentManifestSha256: "b".repeat(64), status: "quarantined", autoPromoted: true, autoMerged: false, sessionHistoryIncluded: false }, "reject", "const"),
    "fixtures/home.conflict.import.json": fixture("home.conflict.import", { meta: meta(), fence: fence(), quarantineId: T.migrationId, reviewId: T.requestId, reviewedBy: owner, eraseEpoch: 1, expectedHomeEpoch: 4, expectedPlacementRevision: 9, nextPlacementRevision: 10, parentGeneration: 12, generation: 13, sourceManifestSha256: "a".repeat(64), outcome: "imported" }),
    "fixtures/reject-conflict-import-skips-revision.json": fixture("home.conflict.import", { meta: meta(), fence: fence(), quarantineId: T.migrationId, reviewId: T.requestId, reviewedBy: owner, eraseEpoch: 1, expectedHomeEpoch: 4, expectedPlacementRevision: 9, nextPlacementRevision: 11, parentGeneration: 12, generation: 13, sourceManifestSha256: "a".repeat(64), outcome: "imported" }, "reject", "invariant"),
    "fixtures/reject-conflict-import-parent.json": fixture("home.conflict.import", { meta: meta(), fence: fence(), quarantineId: T.migrationId, reviewId: T.requestId, reviewedBy: owner, eraseEpoch: 1, expectedHomeEpoch: 4, expectedPlacementRevision: 9, nextPlacementRevision: 10, parentGeneration: 13, generation: 13, sourceManifestSha256: "a".repeat(64), outcome: "imported" }, "reject", "invariant"),
    "fixtures/reject-conflict-import-window.json": fixture("home.conflict.import", { meta: meta({ expiresAt: T.now + 7_200_001 }), fence: fence(), quarantineId: T.migrationId, reviewId: T.requestId, reviewedBy: owner, eraseEpoch: 1, expectedHomeEpoch: 4, expectedPlacementRevision: 9, nextPlacementRevision: 10, parentGeneration: 12, generation: 13, sourceManifestSha256: "a".repeat(64), outcome: "imported" }, "reject", "invariant"),
    "fixtures/reject-conflict-import-stale-epoch.json": fixture("home.conflict.import", { meta: meta(), fence: fence(), quarantineId: T.migrationId, reviewId: T.requestId, reviewedBy: owner, eraseEpoch: 1, expectedHomeEpoch: 3, expectedPlacementRevision: 9, nextPlacementRevision: 10, parentGeneration: 12, generation: 13, sourceManifestSha256: "a".repeat(64), outcome: "imported" }, "reject", "invariant"),
    "fixtures/reject-conflict-import-not-owner-reviewed.json": fixture("home.conflict.import", { meta: meta(), fence: fence(), quarantineId: T.migrationId, reviewId: T.requestId, reviewedBy: "@other:atum.example", eraseEpoch: 1, expectedHomeEpoch: 4, expectedPlacementRevision: 9, nextPlacementRevision: 10, parentGeneration: 12, generation: 13, sourceManifestSha256: "a".repeat(64), outcome: "imported" }, "reject", "invariant"),
    "fixtures/home.erase.request.json": fixture("home.erase.request", eraseRequestValue),
    "fixtures/reject-home-erase-window.json": fixture("home.erase.request", { ...eraseRequestValue, meta: meta({ expiresAt: T.now + 7_200_001 }) }, "reject", "invariant"),
    "fixtures/home.erase.receipt.pending-offline.json": fixture("home.erase.receipt", { ...completeEraseReceipt, outcome: "pending_offline", coveredLocations: [cloud()], locations: [{ location: cloud(), state: "erased" }, { location: mac(), state: "pending_offline" }] }),
    "fixtures/home.erase.receipt.complete.json": fixture("home.erase.receipt", completeEraseReceipt),
    "fixtures/reject-erase-complete-with-offline-pending.json": fixture("home.erase.receipt", { ...completeEraseReceipt, locations: [{ location: cloud(), state: "erased" }, { location: mac(), state: "pending_offline" }] }, "reject", "invariant"),
    "fixtures/reject-erase-complete-missing-location.json": fixture("home.erase.receipt", { ...completeEraseReceipt, coveredLocations: [cloud()], locations: [{ location: cloud(), state: "erased" }] }, "reject", "invariant"),
    "fixtures/reject-erase-pending-missing-location.json": fixture("home.erase.receipt", { ...completeEraseReceipt, outcome: "pending_offline", coveredLocations: [cloud()], locations: [{ location: cloud(), state: "erased" }] }, "reject", "invariant"),
    "fixtures/reject-home-erase-receipt-window.json": fixture("home.erase.receipt", { ...completeEraseReceipt, meta: executorMeta({ signer: "mac_executor", deviceServiceId: macId, expiresAt: T.now + 7_200_001 }) }, "reject", "invariant"),
    "fixtures/home.erase.tombstone.json": fixture("home.erase.tombstone", tombstone),
    "fixtures/home.restore.request.json": fixture("home.restore.request", { ownerUserId: owner, agentPrincipal: agent, homeId, sourceGeneration: 13, observedEraseEpoch: 6 }),
    "fixtures/home.restore.record.json": fixture("home.restore.record", { ownerUserId: owner, agentPrincipal: agent, homeId, sourceGeneration: 13, checkedEraseEpoch: 6, browserSessionsOnRestore: "excluded", freshBrowserSignInRequired: true }),
    "fixtures/reject-restore-browser-sessions.json": fixture("home.restore.record", { ownerUserId: owner, agentPrincipal: agent, homeId, sourceGeneration: 13, checkedEraseEpoch: 1, browserSessionsOnRestore: "included", freshBrowserSignInRequired: true }, "reject", "const"),
    "fixtures/erase-receipt.offline-mac-own-fence.json": fixture("case.erase_receipt", { request: eraseRequestValue, receipt: completeEraseReceipt, expect: { outcome: "accepted", reason: "erase_fence_and_locations_match" } }),
    "fixtures/erase-receipt.pending-offline-full-coverage.json": fixture("case.erase_receipt", { request: eraseRequestValue, receipt: { ...completeEraseReceipt, outcome: "pending_offline", coveredLocations: [cloud()], locations: [{ location: cloud(), state: "erased" }, { location: mac(), state: "pending_offline" }] }, expect: { outcome: "accepted", reason: "erase_fence_and_locations_match" } }),
    "fixtures/erase-receipt.wrong-fence.json": fixture("case.erase_receipt", { request: eraseRequestValue, receipt: { ...completeEraseReceipt, eraseFence: eraseFence({ erasureId: T.jobId }) }, expect: { outcome: "refused", reason: "erase_fence_mismatch" } }),
    ...Object.fromEntries(["checkpoint_commit", "conflict_import", "return_report"].map((kind) => [`fixtures/post-erase.reject-${kind}.json`, fixture("case.post_erase", { tombstone, operation: { kind, ownerUserId: owner, agentPrincipal: agent, homeId, eraseEpoch: 5 }, expect: { outcome: "refused", reason: "erase_tombstone_fence" } })])),
    "fixtures/post-erase.reject-declared-newer-epoch.json": fixture("case.post_erase", { tombstone: { ...tombstone, eraseEpoch: 2 }, operation: { kind: "checkpoint_commit", ownerUserId: owner, agentPrincipal: agent, homeId, eraseEpoch: 3 }, expect: { outcome: "refused", reason: "erase_tombstone_fence" } }),
    "fixtures/restore.reject-tombstoned-home.json": fixture("case.post_erase", { tombstone, operation: { kind: "return_report", ownerUserId: owner, agentPrincipal: agent, homeId, eraseEpoch: 4 }, expect: { outcome: "refused", reason: "erase_tombstone_fence" } }),
    "fixtures/move-arbitration.manual-wins.json": fixture("case.move_arbitration", { current: move(), incoming: move({ moveId: T.requestId, idempotencyKey: T.jobId, intent: "manual", status: "requested", target: mac() }), expect: { outcome: "supersede", reason: "manual_beats_uncommitted_automation" } }),
    "fixtures/move-arbitration.manual-retargets-manual.json": fixture("case.move_arbitration", { current: move({ intent: "manual", status: "draining" }), incoming: move({ moveId: T.requestId, idempotencyKey: T.jobId, intent: "manual", status: "requested", target: { kind: "mac", deviceServiceId: T.computerId } }), expect: { outcome: "supersede", reason: "manual_retargets_uncommitted_manual" } }),
    "fixtures/move-arbitration.committed-preserved.json": fixture("case.move_arbitration", { current: move({ status: "committed" }), incoming: move({ moveId: T.requestId, idempotencyKey: T.jobId, intent: "manual", status: "requested" }), expect: { outcome: "refused", reason: "committed_epoch_preserved" } }),
    "fixtures/move-arbitration.mac-cloud-mac-round-trip.json": fixture("case.move_arbitration", { current: move({ intent: "manual", status: "committed", source: mac(), target: cloud() }), incoming: move({ moveId: T.requestId, idempotencyKey: T.jobId, intent: "manual", status: "requested", source: cloud(), target: mac(), expectedHomeEpoch: 5, expectedPlacementRevision: 10 }), expect: { outcome: "fresh", reason: "committed_history_advanced" } }),
    "fixtures/move-arbitration.replay.json": fixture("case.move_arbitration", { current: move({ intent: "manual", status: "requested" }), incoming: move({ intent: "manual", status: "requested" }), expect: { outcome: "replay", reason: "same_intent" } }),
    "fixtures/move-arbitration.already-committed-exact.json": fixture("case.move_arbitration", { current: move({ intent: "manual", status: "committed" }), incoming: move({ intent: "manual", status: "requested" }), expect: { outcome: "replay", reason: "already_committed_exact_epoch" } }),
    "fixtures/move-arbitration.reject-committed-other-epoch.json": fixture("case.move_arbitration", { current: move({ intent: "manual", status: "committed" }), incoming: move({ intent: "manual", status: "requested", expectedHomeEpoch: 5 }), expect: { outcome: "refused", reason: "committed_epoch_mismatch" } }),
    "fixtures/move-arbitration.aborted-fresh.json": fixture("case.move_arbitration", { current: move({ status: "aborted" }), incoming: move({ intent: "manual", status: "requested" }), expect: { outcome: "fresh", reason: "terminal_move_replaced" } }),
    "fixtures/move-arbitration.superseded-fresh.json": fixture("case.move_arbitration", { current: move({ status: "superseded" }), incoming: move({ intent: "automatic_failover", status: "requested" }), expect: { outcome: "fresh", reason: "terminal_move_replaced" } }),
    "fixtures/failover.pending-unreachable.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 900_000, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now + 86_400_000, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "unknown", unreachableSincePlatform: T.now - 900_000, wakeAttemptedAtPlatform: null, currentLocation: cloud(), policy: policy(), availableDestinations: [cloud(), mac()], expect: { outcome: "move", target: mac(), reason: "pending_and_unreachable" } }),
    "fixtures/failover.routine-due-offline.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 900_000, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now - 86_400_000, pendingEvents: 0, dueOccurrences: 1, homeReachable: false, homePowerState: "asleep_not_wakeable", unreachableSincePlatform: T.now - 900_000, wakeAttemptedAtPlatform: null, currentLocation: cloud(), policy: policy(), availableDestinations: [cloud(), mac()], expect: { outcome: "move", target: mac(), reason: "pending_and_unreachable" } }),
    "fixtures/failover.clock-skew-too-soon.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 899_999, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now + 86_400_000, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "unknown", unreachableSincePlatform: T.now - 899_999, wakeAttemptedAtPlatform: null, currentLocation: cloud(), policy: policy(), availableDestinations: [mac()], expect: { outcome: "stay", reason: "failover_delay_not_elapsed" } }),
    "fixtures/failover.fresh-takeover-delay.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: null, epochCommittedAtPlatform: T.now - 1, localClock: T.now, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "unknown", unreachableSincePlatform: T.now - 1, wakeAttemptedAtPlatform: null, currentLocation: mac(), policy: policy(), availableDestinations: [cloud()], expect: { outcome: "stay", reason: "failover_delay_not_elapsed" } }),
    "fixtures/failover.chain-bounce-impossible.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 1_800_000, epochCommittedAtPlatform: T.now - 30_000, localClock: T.now, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "unknown", unreachableSincePlatform: T.now - 30_000, wakeAttemptedAtPlatform: null, currentLocation: mac(), policy: policy(), availableDestinations: [cloud()], expect: { outcome: "stay", reason: "failover_delay_not_elapsed" } }),
    "fixtures/failover.no-pending-work.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 1_800_000, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now, pendingEvents: 0, dueOccurrences: 0, homeReachable: false, homePowerState: "unknown", unreachableSincePlatform: T.now - 1_800_000, wakeAttemptedAtPlatform: null, currentLocation: cloud(), policy: policy(), availableDestinations: [mac()], expect: { outcome: "stay", reason: "no_pending_work" } }),
    "fixtures/failover.home-ready.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 1_800_000, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now, pendingEvents: 1, dueOccurrences: 0, homeReachable: true, homePowerState: "awake", unreachableSincePlatform: T.now - 1_800_000, wakeAttemptedAtPlatform: null, currentLocation: cloud(), policy: policy(), availableDestinations: [mac()], expect: { outcome: "stay", reason: "home_ready" } }),
    "fixtures/failover.skips-unavailable-destination.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 1_800_000, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "unknown", unreachableSincePlatform: T.now - 1_800_000, wakeAttemptedAtPlatform: null, currentLocation: cloud(), policy: policy({ fallbackOrder: [{ destination: mac(), enabled: true }, { destination: { kind: "mac", deviceServiceId: T.computerId }, enabled: true }] }), availableDestinations: [{ kind: "mac", deviceServiceId: T.computerId }], expect: { outcome: "move", target: { kind: "mac", deviceServiceId: T.computerId }, reason: "pending_and_unreachable" } }),
    "fixtures/failover.asleep-wake-attempt.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 1_800_000, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "asleep_wakeable", unreachableSincePlatform: T.now - 1_800_000, wakeAttemptedAtPlatform: null, currentLocation: cloud(), policy: policy(), availableDestinations: [mac()], expect: { outcome: "wake", reason: "asleep_wakeable", graceUntilPlatform: T.now + 60_000 } }),
    "fixtures/failover.old-wake-new-unreachable-episode.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 1_800_000, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "asleep_wakeable", unreachableSincePlatform: T.now - 120_000, wakeAttemptedAtPlatform: T.now - 1_800_000, currentLocation: cloud(), policy: policy(), availableDestinations: [mac()], expect: { outcome: "wake", reason: "asleep_wakeable", graceUntilPlatform: T.now + 60_000 } }),
    "fixtures/failover.wake-grace.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: T.now - 1_800_000, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "asleep_wakeable", unreachableSincePlatform: T.now - 120_000, wakeAttemptedAtPlatform: T.now - 30_000, currentLocation: cloud(), policy: policy(), availableDestinations: [mac()], expect: { outcome: "stay", reason: "wake_grace_not_elapsed" } }),
    "fixtures/failover.strict-local-no-backup-lost.json": fixture("case.failover", { nowPlatform: T.now, lastReadyAtPlatform: null, epochCommittedAtPlatform: T.now - 1_800_000, localClock: T.now, pendingEvents: 1, dueOccurrences: 0, homeReachable: false, homePowerState: "unknown", unreachableSincePlatform: T.now - 1_800_000, wakeAttemptedAtPlatform: null, currentLocation: mac(), policy: policy({ backupEnabled: false, neverRunInCloud: true, fallbackOrder: [{ destination: cloud(), enabled: false }, { destination: mac(), enabled: false }] }), availableDestinations: [cloud()], expect: { outcome: "unavailable", reason: "state_unrecoverable_without_backup" } }),
    "fixtures/idle-return.move.json": fixture("case.idle_return", { idle: true, currentLocation: cloud(), preferredHome: mac(), policy: policy({ returnMode: "go_home_when_idle" }), expect: { outcome: "move", target: mac(), reason: "idle_return_enabled" } }),
    "fixtures/idle-return.reject-stay-put.json": fixture("case.idle_return", { idle: true, currentLocation: cloud(), preferredHome: mac(), policy: policy(), expect: { outcome: "refused", reason: "stay_put_policy" } }),
    "fixtures/move.sequence.json": machineFixture("move", { steps: [{ from: "idle", to: "requested", event: "request" }, { from: "requested", to: "draining", event: "drain" }, { from: "draining", to: "ready_to_commit", event: "quiesced" }, { from: "ready_to_commit", to: "committed", event: "cas_commit" }] }),
    "fixtures/reject-move-after-commit.sequence.json": machineFixture("move", { steps: [{ from: "idle", to: "requested", event: "request" }, { from: "requested", to: "draining", event: "drain" }, { from: "draining", to: "ready_to_commit", event: "quiesced" }, { from: "ready_to_commit", to: "committed", event: "cas_commit" }, { from: "committed", to: "requested", event: "request" }] }, "reject", "transition"),
    "fixtures/sleep-handoff.abort-to-slow-rule.sequence.json": machineFixture("sleep_handoff", { steps: [{ from: "idle", to: "requested", event: "sleep_request" }, { from: "requested", to: "draining", event: "best_effort_drain" }, { from: "draining", to: "aborted", event: "timed_out" }] }),
    "fixtures/sleep-handoff.unreachable-aborts.sequence.json": machineFixture("sleep_handoff", { steps: [{ from: "idle", to: "requested", event: "sleep_request" }, { from: "requested", to: "draining", event: "best_effort_drain" }, { from: "draining", to: "aborted", event: "source_unreachable" }] }),
    "fixtures/reject-sleep-handoff-unreachable-commit.sequence.json": machineFixture("sleep_handoff", { steps: [{ from: "idle", to: "requested", event: "sleep_request" }, { from: "requested", to: "draining", event: "best_effort_drain" }, { from: "draining", to: "ready_to_commit", event: "source_unreachable" }] }, "reject", "transition"),
    "fixtures/portable-checkpoint.sequence.json": machineFixture("portable_checkpoint", { steps: [{ from: "dirty", to: "quiescing", event: "capture" }, { from: "quiescing", to: "staging", event: "writers_quiesced" }, { from: "staging", to: "uploading", event: "stable_files_staged" }, { from: "uploading", to: "verifying", event: "upload_finished" }, { from: "verifying", to: "committing", event: "upload_verified" }, { from: "committing", to: "committed", event: "epoch_cas" }] }),
    "fixtures/reject-checkpoint-commit-before-verify.sequence.json": machineFixture("portable_checkpoint", { steps: [{ from: "dirty", to: "quiescing", event: "capture" }, { from: "quiescing", to: "committing", event: "epoch_cas" }] }, "reject", "transition"),
    "fixtures/publication.sequence.json": machineFixture("publication", { steps: [{ from: "queued", to: "admitted", event: "authority_verified" }, { from: "admitted", to: "sending", event: "serialized_after_move" }, { from: "sending", to: "published", event: "matrix_receipt" }] }),
    "fixtures/reject-publication-bypass-relay.sequence.json": machineFixture("publication", { steps: [{ from: "queued", to: "published", event: "matrix_receipt" }] }, "reject", "transition"),
    "fixtures/return-conflict.sequence.json": machineFixture("return_conflict", { steps: [{ from: "returned", to: "quarantined", event: "divergence_detected" }, { from: "quarantined", to: "reviewed", event: "explicit_review" }, { from: "reviewed", to: "importing", event: "import_requested" }, { from: "importing", to: "imported", event: "new_generation_committed" }] }),
    "fixtures/reject-return-auto-promote.sequence.json": machineFixture("return_conflict", { steps: [{ from: "returned", to: "imported", event: "new_generation_committed" }] }, "reject", "transition"),
    "fixtures/erase.sequence.json": machineFixture("erase", { steps: [{ from: "active", to: "requested", event: "erase_requested" }, { from: "requested", to: "sweeping", event: "fence_home" }, { from: "sweeping", to: "pending_offline", event: "offline_location" }, { from: "pending_offline", to: "tombstoned", event: "remaining_locations_erased" }, { from: "tombstoned", to: "complete", event: "tombstone_committed" }] }),
    "fixtures/reject-erase-resurrection.sequence.json": machineFixture("erase", { steps: [{ from: "active", to: "requested", event: "erase_requested" }, { from: "requested", to: "sweeping", event: "fence_home" }, { from: "sweeping", to: "tombstoned", event: "all_locations_erased" }, { from: "tombstoned", to: "complete", event: "tombstone_committed" }, { from: "complete", to: "active", event: "restore" }] }, "reject", "transition"),
  };
}

function moveBaseValue() {
  return { meta: meta(), moveId: T.migrationId, idempotencyKey: T.requestId, homeId, ownerUserId: owner, agentPrincipal: agent, source: cloud(), target: mac(), expectedHomeEpoch: 4, expectedPlacementRevision: 9, requestedAtPlatform: T.now };
}

function carriedFixtures(basePack, baseContract) {
  return Object.fromEntries(baseContract.fixtures.map((entry) => {
    const { file, message, machine, expect, violation } = entry;
    return [file, {
      ...(message ? { message } : { machine }), expect, ...(violation ? { violation } : {}),
      value: JSON.parse(basePack.files.get(file).toString("utf8")),
    }];
  }));
}

export function buildAgentHome21({ base }) {
  const previous = base(BASE);
  const previousContract = previous.contract ?? JSON.parse(previous.files.get("contract.json").toString("utf8"));
  const { pack_files: _files, fixtures: _fixtures, version: _version, ...baseContract } = previousContract;
  const contract = {
    ...baseContract,
    version: "2.1",
    base: {
      contract: "atum.agent-home/2", path: BASE, kind: "pack", sha256: previous.digest,
      rule: "additive portable-placement minor; every v2 fixture remains byte-identical",
    },
    row: "Portable one-home placement, interval checkpoints, slow failover and server-side effect fencing",
    placementAuthority: {
      owner: "platform", writableHomesPerAgent: 1, defaultLocation: "cloud", authorityLease: "short executor term under home epoch",
      revisionRule: "checkpoints advance placementRevision and selectedGeneration; only authority-changing move commits advance homeEpoch",
      activeMoveRule: "a committed move is immutable history; placement.activeMove clears on commit, and a later epoch/revision may start a new move",
      legacyReconciliation: "the v2 placement record and import-once generation lineage remain canonical; this minor widens location and executor authentication",
      messageAuthority: "home.placement.update and home.mount.request remain cloud-controller-only; home.placement.record is the widened platform-owned portable authority",
    },
    checkpointPolicy: {
      defaultCadenceMs: 900_000, encrypted: true, captureWhen: ["dirty interval", "idle", "manual move drain"],
      portable: ["memory", "skills", "non-secret config", "routine definitions", "portable app data"],
      excluded: ["session history state.db", "packages", "browser sessions", "machine workspace", "credentials"],
      pathRule: "NFC Unicode relative paths with spaces are allowed; exact credential, key, browser-profile, database/sidecar and excluded-tree patterns are skipped before manifest construction",
      skippedCaptureRule: "capture records only category, reasonCode, count and pathSha256 for excluded paths; a manifest that lists an excluded path is invalid",
      consistency: "quiesce writers, SQLite backup, stable-file staging, upload verification, then current-epoch CAS",
    },
    failoverPolicy: {
      defaultDelayMs: 900_000, defaultSweepMs: 60_000, requiresPendingWork: true,
      unreachableBasis: "no recent platform-timestamped authenticated agent-service readiness covering home, runtime and Matrix intake",
      delayOrigin: "max(lastReadyAtPlatform, epochCommittedAtPlatform)", asleepIsDistinct: true,
      wakeRule: "asleep_wakeable triggers one wake attempt bound to the current unreachableSincePlatform episode and an eligibility-sweep grace period before takeover",
      postTakeoverDefault: "stay_put",
    },
    policyDefaults: {
      backupEnabled: true, neverRunInCloud: false, checkpointCadenceMs: 900_000, failoverDelayMs: 900_000,
      eligibilitySweepMs: 60_000, returnMode: "stay_put",
    },
    fixedInvariants: {
      epochCAS: ["move.commit.epoch_advances", "move.commit.revision_advances", "checkpoint.expected_epoch_matches_fence", "checkpoint.revision_advances"],
      expiryFencing: ["executor_lease.expires_after_issue", "mac_executor.rotation.expires_within_limit", "move.request.expires_within_limit"],
      uncertainty: ["checkpoint.failure_keeps_selected", "checkpoint.failure_keeps_revision", "erase.complete_has_no_pending_location"],
      noSecretCopies: ["portable_manifest closed category path grammar", "credentialMaterialIncluded=false", "credentials=excluded_all"],
    },
    executorAuthentication: {
      cloud: "cloud_workload is admitted only on a cloud-held placement with the platform-pinned workload key",
      mac: {
        signer: "mac_executor", algorithm: "P-256", binding: "the active pinned key is bound to exactly one deviceServiceId and keyEpoch",
        admission: "signerKeyId must equal the active pinned key; the signature must verify; meta.deviceServiceId must equal placement.location.deviceServiceId",
        rotation: "the previous active pinned key signs the bounded rotation frame; previousKeyId equals signerKeyId; nextKeyEpoch increments exactly once; nextKeyId differs; the prior key is retired atomically",
        expiry: "every executor frame has expiresAt after issuedAt, at most two hours later, and is refused unless nowPlatform is before expiresAt",
        renewal: "every renewal issues a new leaseId; the presented expiry must exactly match the platform-trusted expiry",
      },
      wakingRule: "a waking home is quarantined until it reads placement and reacquires current authority",
    },
    matrixPublication: {
      path: "authority-enforcing relay/outbox", serialization: "publication admission and send are serialized against move commit",
      directAgentSend: "forbidden",
    },
    eraseSemantics: {
      covers: ["working home", "sealed checkpoints", "snapshots", "quarantined conflicts", "credentials"],
      offlineDevices: "durable pending deletion until erased", resurrection: "forbidden by erase epoch tombstone",
      receiptCoverage: "complete and pending_offline receipts report every requested location as erased or pending; complete coveredLocations equals the reported location set",
      restore: "a tombstone refuses every operation and restore for its homeId regardless of a declared epoch; re-creating an agent allocates a new homeId; browser sessions excluded",
    },
    signing: {
      ...baseContract.signing,
      signers: {
        ...baseContract.signing.signers,
        "home.readiness.report": ["cloud_workload", "mac_executor"],
        "home.mac-executor.key-rotation": ["mac_executor"],
        "home.checkpoint.capture": ["cloud_workload", "mac_executor"],
        "home.move.request": ["platform_controller"],
        "home.move.drain": ["platform_controller"],
        "home.move.commit": ["platform_controller"],
        "home.move.abort": ["platform_controller"],
        "home.move.supersede": ["platform_controller"],
        "home.checkpoint.commit": ["platform_controller"],
        "matrix.publication.enqueue": ["cloud_workload", "mac_executor"],
        "home.return.report": ["mac_executor"],
        "home.conflict.import": ["platform_controller"],
        "home.erase.request": ["platform_controller"],
        "home.erase.receipt": ["cloud_workload", "mac_executor"],
      },
    },
    types: { ...baseContract.types, ...TYPES },
    messages: { ...baseContract.messages, ...MESSAGES },
    invariants: [...baseContract.invariants, ...INVARIANTS],
    state_machines: { ...baseContract.state_machines, ...MACHINES },
  };
  return {
    dir: DIR, contract, carriesBase: BASE,
    fixtures: { ...carriedFixtures(previous, previousContract), ...addedFixtures() },
    readme: readme("atum.agent-home", "2.1", `
This additive minor makes the single v2 placement record portable: its one writable home is either
the cloud or one exact Mac \`deviceServiceId\`. The platform owns placement, policy and time. Short
executor leases sit below \`homeEpoch\`; checkpoint commits advance \`placementRevision\` and the
selected generation, while only an authority-changing move advances \`homeEpoch\`.

Manual, automatic, sleep and idle-return moves share one idempotent CAS state machine. Manual intent
may supersede any uncommitted move, including re-targeting another manual move. A commit clears
\`activeMove\`; the committed request remains immutable history for exact idempotent replay, while a
request at the later committed epoch and revision starts a fresh move. Stale epochs remain refused.
Aborted and superseded moves also permit a fresh request. Sleep hand-off is best-effort: timeout or unreachable source
aborts it before the ordinary slow rule can start. Automatic requests carry durable ledger references and
platform-timed unreachable evidence. Takeover delay begins at the later of last readiness or the epoch's
commit, so a newly moved home cannot bounce immediately. An asleep/wakeable home gets one wake attempt
bound to the current unreachable episode and a one-sweep grace period; an old episode's attempt does
not count. Automatic move admission applies the same power-state and wake rule. Local clocks and visible
replies are not authority.

Encrypted portable checkpoints contain memory, skills, non-secret config, routine definitions and portable app
data under a closed, category-specific relative path grammar. NFC Unicode names and spaces are admitted.
Regular files only are admitted; absolute or parent paths, control characters and symlink traversal are
rejected. Exact name/extension rules exclude browser stores, credential/key material, SQLite files and
sidecars; excluded trees include browser profiles, \`node_modules\`, package trees and \`workspace/\`.
Names merely containing words such as \`secret\` or \`token\`, \`package.json\`, lockfiles and ordinary
\`config/\` subdirectories remain portable. Capture skips excluded candidates and records only category,
reason code, count and a path hash; it never records the sensitive name. A manifest that lists an
excluded path is invalid, and \`credentialMaterialIncluded\` is always false.
Writers quiesce, SQLite is copied with its backup API, stable files are staged, upload bytes are
verified and only then may a current-epoch CAS select the monotonic generation. Failure leaves the
previous generation selected.

Every work admission, checkpoint, connector/device effect and Matrix publication carries the exact
owner, agent, home epoch, executor term, platform-trusted lease id/expiry and invocation/job identity.
The signer and pinned key must match the current placement: cloud workload only for cloud, or a Mac
executor key bound to the exact \`deviceServiceId\`. Mac rotation is signed by the previous pinned key,
increments its key epoch once, installs a distinct key and obeys the two-hour signed-message bound.
Every lease renewal has a new \`leaseId\`, so admission intentionally requires an exact match to the
platform-trusted expiry.
Matrix sends pass through the
authority-enforcing relay/outbox serialized with moves. A returning stale home is quarantined; it is
never auto-promoted or merged. Only an explicit reviewed import creates a new generation.

Erase covers every home's checkpoints, snapshots and quarantine copies. Offline Macs remain pending
deletion under a durable tombstone, and an erased home cannot be restored. Browser sessions remain
excluded from restore. A tombstone refuses every later checkpoint, import, return or restore for its
\`homeId\`, regardless of an epoch declared by the caller; re-creating an agent allocates a new \`homeId\`.
Offline erase receipts use the erase request's own fence, and both complete and pending receipts report
every requested location as erased or pending. For complete receipts the location records equal the
covered set. The v2 import-once lineage and every v2 fixture remain
byte-identical. \`home.placement.update\` and \`home.mount.request\` remain cloud-only; the widened portable
authority is \`home.placement.record\`.
`),
  };
}
