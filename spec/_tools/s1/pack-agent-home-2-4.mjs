// atum.agent-home/2.4 r1 — owner placement, cloud portability, and Mac connection application seams.
import {
  T, arr, bool, constant, enumOf, fixture, int, machineFixture, nullable, obj, oneOf, readme, ref, str,
} from "./cloud-computer-common.mjs";

const DIR = "spec/agent-home/v2.4";
const BASE = "spec/agent-home/v2.3";
const MODEL_CHOICE = "spec/model-choice/v1.3";
const PROFILE = "atum.agent-home/2.4";
const MAX_SAFE = 9_007_199_254_740_991;
const ATUM_MANAGED_CONNECTION_REF = "conn_atummanaged000001";
const CATALOG_CLOCK_SKEW_MS = 300_000;
const CATALOG_FRESHNESS_MAX_MS = 300_000;

const FEATURE_LOSS_CODES = [
  "google_protected_route",
  "protected_private_skill",
  "cloud_browser_session",
  "cloud_computer",
  "drive_publication",
  "routine_execution",
  "push_delivery",
  "changes_since_last_checkpoint_lost",
  "model_source_changes_to_atum",
  "local_tools_unavailable",
  "local_files_unavailable",
  "local_browser_sessions_unavailable",
  "conversation_overrides_cleared",
];
const PREFLIGHT_BLOCK_REASONS = [
  "unknown_export_class",
  "target_unavailable",
  "connection_unavailable",
  "catalog_stale",
  "not_eligible",
  "cloud_controller_version_unsupported",
];
const OWNER_REFUSAL_REASONS = [
  "another_move_in_progress",
  "stale",
  "not_eligible",
  "preflight_required",
  "preflight_expired",
  "feature_losses_changed",
  "cloud_controller_version_unsupported",
  "catalog_stale",
  "idempotency_conflict",
  "committed_epoch_preserved",
  "surface_mismatch",
];
const MOVE_FAILURE_REASONS = [
  "preflight_stale",
  "target_unavailable",
  "source_unreachable",
  "drain_failed",
  "archive_export_failed",
  "archive_conversion_failed",
  "archive_import_failed",
  "integrity_check_failed",
  "placement_conflict",
  "model_unavailable",
  "owner_cancelled",
  "superseded",
  "sleep_budget_elapsed",
  "destination_unreachable",
];
const PRECOMMIT_FAILURE_REASONS = MOVE_FAILURE_REASONS.filter(
  (reason) => !["superseded", "destination_unreachable"].includes(reason),
);
const MAC_APPLICATION_UNAVAILABLE_REASONS = [
  "sign_in_expired",
  "connection_unavailable",
  "connection_needs_attention",
  "model_unavailable",
  "effort_unavailable",
  "catalog_stale",
];
const CONNECTION_LABELS = [
  "Atum",
  "ChatGPT",
  "OpenAI API",
  "Anthropic API",
  "Google API",
  "OpenRouter API",
  "Local model",
];

function carriedFixtures(basePack, baseContract) {
  return Object.fromEntries(baseContract.fixtures.map((entry) => {
    const { file, message, machine, expect, violation } = entry;
    return [file, {
      ...(message ? { message } : { machine }), expect, ...(violation ? { violation } : {}),
      value: JSON.parse(basePack.files.get(file).toString("utf8")),
    }];
  }));
}

const platformMeta = (overrides = {}) => ({
  requestId: T.requestId, commandId: T.commandId, signer: "platform_controller", signerKeyId: T.keyId,
  sequence: 12, issuedAt: T.now, expiresAt: T.now + 15_000, nonce: T.nonce, signature: T.signature,
  ...overrides,
});
const ownerMeta = (surface = "phone", overrides = {}) => ({
  requestId: T.requestId, commandId: T.commandId, signer: "owner_client", signerKeyId: T.keyId,
  sequence: 12, issuedAt: T.now, expiresAt: T.now + 15_000, nonce: T.nonce, signature: T.signature,
  surface, authenticatedChannel: surface, ...overrides,
});
const workloadMeta = (overrides = {}) => ({
  requestId: T.requestId, commandId: T.commandId, signer: "cloud_workload", signerKeyId: T.keyId,
  sequence: 12, issuedAt: T.now, expiresAt: T.now + 15_000, nonce: T.nonce, signature: T.signature,
  ...overrides,
});
const macMeta = (deviceServiceId = T.computerId, overrides = {}) => ({
  requestId: T.requestId, commandId: T.commandId, signer: "mac_executor", signerKeyId: T.keyId,
  deviceServiceId, sequence: 12, issuedAt: T.now, expiresAt: T.now + 15_000,
  nonce: T.nonce, signature: T.signature, ...overrides,
});
const cloud = () => ({ kind: "cloud" });
const mac = (deviceServiceId = T.computerId) => ({ kind: "mac", deviceServiceId });
const fence = (overrides = {}) => ({
  ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId,
  homeEpoch: 4, executorTerm: 12, leaseId: T.leaseId, leaseExpiresAtPlatform: T.now + 60_000,
  ...overrides,
});
const opaqueConnection = (suffix = "codexplan00000001") => `conn_${suffix}`;
const modelChoice = (destination = mac(), overrides = {}) => ({
  destination: destination.kind === "cloud" ? "cloud" : `mac:${destination.deviceServiceId}`,
  ...(destination.kind === "mac" ? { deviceServiceId: destination.deviceServiceId } : {}),
  source: destination.kind === "cloud" ? "atum" : "chatgpt_plan",
  connectionRef: destination.kind === "cloud" ? opaqueConnection("atummanaged000001") : opaqueConnection(),
  model: destination.kind === "cloud" ? "nguyet-thuc" : "gpt-5.6-luna",
  effort: "medium",
  ...overrides,
});
const lineage = (source = cloud(), overrides = {}) => ({
  ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId,
  source, homeEpoch: 4, placementRevision: 10, generation: 12, parentGeneration: 11,
  manifestSha256: T.sha256, ...overrides,
});
const sorted = (values) => [...values].sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));

export function buildAgentHome24({ base }) {
  const previous = base(BASE);
  const modelChoicePack = base(MODEL_CHOICE);
  const previousContract = previous.contract ?? JSON.parse(previous.files.get("contract.json").toString("utf8"));
  const { pack_files: _files, fixtures: _fixtures, version: _version, ...baseContract } = previousContract;

  const signed = {
    requestId: ref("uuid"), commandId: ref("uuid"), signerKeyId: ref("key_id"), sequence: ref("sequence"),
    issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"), nonce: ref("b64u_sha256"), signature: ref("sig64"),
  };
  const ownerBinding = { ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), deviceServiceId: ref("uuid") };
  const progressBase = {
    profile: constant(PROFILE), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), moveId: ref("uuid"),
    sequence: ref("sequence"), source: ref("home_location"), target: ref("home_location"),
    updatedAtPlatform: ref("timestamp_ms"),
  };
  const projectionBinding = {
    profile: constant(PROFILE), ...ownerBinding, homeId: ref("uuid"), homeEpoch: ref("epoch"),
    activeMoveId: nullable(ref("uuid")), placementRevision: ref("epoch"),
    choiceRevision: int(0, MAX_SAFE), catalogRevision: ref("epoch"),
    choice: ref("placement_model_choice"), applicationBoundary: constant("next_turn_boundary"),
    preferencePersistence: constant("persisted"),
  };

  const contract = {
    ...baseContract,
    version: "2.4",
    base: {
      contract: "atum.agent-home/2.3", path: BASE, kind: "pack", sha256: previous.digest,
      rule: "additive placement, portability and Mac connection minor; every 2.3 fixture remains byte-identical",
    },
    row: "Owner cloud/Mac placement, trusted cloud archive conversion, and sanitized Mac connection application",
    dependencies: [
      ...baseContract.dependencies,
      { contract: "atum.model-choice/1.3", path: MODEL_CHOICE, sha256: modelChoicePack.digest },
    ],
    directions: {
      ...baseContract.directions,
      controller_to_owner_v24: {
        forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant",
          "grantToken", "workloadKey", "workloadKeyId", "accountId", "providerAccountId", "*token*", "*secret*", "*accountId*"],
      },
      controller_to_mac_v24: {
        forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant",
          "grantToken", "workloadKey", "workloadKeyId", "accountId", "providerAccountId", "*token*", "*secret*", "*accountId*"],
      },
      owner_to_controller_v24: {
        forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant",
          "grantToken", "workloadKey", "workloadKeyId", "accountId", "providerAccountId", "*token*", "*secret*", "*accountId*"],
      },
      mac_to_controller_v24: {
        forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant",
          "grantToken", "workloadKey", "workloadKeyId", "accountId", "providerAccountId", "*token*", "*secret*", "*accountId*"],
      },
      cloud_to_controller_v24: {
        forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant",
          "grantToken", "workloadKey", "workloadKeyId", "accountId", "providerAccountId", "*token*", "*secret*", "*accountId*"],
      },
      executor_to_controller_v24: {
        forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant",
          "grantToken", "workloadKey", "workloadKeyId", "accountId", "providerAccountId", "*token*", "*secret*", "*accountId*"],
      },
      controller_internal_v24: {
        forbidden_fields: ["accessToken", "refreshToken", "privateKey", "leaseToken", "credential", "modelGrant",
          "grantToken", "workloadKey", "workloadKeyId", "accountId", "providerAccountId", "*token*", "*secret*", "*accountId*"],
      },
    },
    signing: {
      ...baseContract.signing,
      signers: {
        ...baseContract.signing.signers,
        "owner.home.snapshot": ["platform_controller"],
        "owner.home.move.preflight-request": ["owner_client"],
        "owner.home.move.request": ["owner_client"],
        "owner.home.move.cancel": ["owner_client"],
        "owner.home.move.preflight": ["platform_controller"],
        "owner.home.move.refusal": ["platform_controller"],
        "owner.home.move.progress": ["platform_controller"],
        "owner.home.model-choice.write": ["owner_client"],
        "owner.home.model-choice.receipt": ["platform_controller"],
        "owner.home.model-choice.refusal": ["platform_controller"],
        "home.connection-catalog.ingest": ["mac_executor"],
        "home.connection-catalog.receipt": ["platform_controller"],
        "home.cloud-archive.export": ["cloud_workload"],
        "home.cloud-archive.export-receipt": ["platform_controller"],
        "home.archive.convert": ["platform_controller"],
        "home.archive.convert-receipt": ["platform_controller"],
        "home.archive.import": ["platform_controller"],
        "home.archive.import-receipt": ["cloud_workload", "mac_executor"],
        "home.model-choice.application": ["mac_executor"],
      },
    },
    placementConnection: {
      negotiation: "owner.home.snapshot.moveCapability advertises exact profile 2.4 before Move is offered",
      ownerAudience: ["phone", "desktop"],
      ownerActions: ["read", "request_preflight", "request_move", "cancel_move", "observe_move"],
      ownerCas: "request and cancel compare homeEpoch plus activeMove.moveId; placementRevision is not an owner CAS because checkpoints advance it",
      progress: ["finishing_current_work", "moving", "waiting_for_destination", "reconciling", "ready", "failed"],
      progressOrdering: "sequence is monotonic per move; clients ignore a progress record whose sequence is lower than the highest seen",
      preflight: {
        request: "owner-signed target, chosen model and catalog revision; surface must equal the authenticated channel",
        losses: "sorted unique closed-code set recomputed by the platform at request and again immediately before commit",
        expiry: "platform time only; nowPlatform >= expiresAtPlatform is expired",
        staleCatalog: "a stale catalog may be displayed but cannot back a preflight",
        lossOrder: "ascending Unicode code point order, unique",
      },
      manualUnreachable: "without acceptCheckpointLoss=true the move stays finishing_current_work until drain fails source_unreachable and the old home remains authoritative; with the exact loss and checkpoint time accepted, an explicit forced move may proceed",
      automaticTakeover: "unchanged from D1: durable pending work plus the existing 15-minute unreachable rule; 2.4 adds no automatic trigger or destination",
      idempotency: "scope is owner+agent+operation+idempotencyKey; exact retry replays, changed body conflicts, and a retry after failed uses a new key; the move request maps the owner key unchanged to home.move.request.idempotencyKey",
      manualConflict: "a later manual move may supersede an uncommitted manual move; the losing phone or desktop observes failed/superseded",
      cancelAfterCommit: "cancel at ready_to_commit or after commit returns committed_epoch_preserved",
      availabilityReasons: {
        target_unavailable: "preflight or pre-commit eligibility failed before authority changed",
        destination_unreachable: "move committed, target remains authoritative, but it did not become serving",
      },
    },
    cloudPortability: {
      lineage: "placementRevision is the revision after the move-drain checkpoint selected lineage.generation and before move commit; move commit consumes that revision and advances it once",
      crossMessageEqualities: "export, conversion, import, adapter receipts and move commit share moveId; conversion sourceArchiveSha256 equals export receipt; lineage.generation equals move commit selectedGeneration",
      conversionSource: "home.archive.convert accepts cloud lineage only",
      cloudOutputSealing: "an import targeting cloud uses cloud_home_store_controller_workload",
      workloadKeysExposed: false,
      recovery: "abort before commit leaves the old home authoritative and resumable; after commit a returning stale source is quarantined by home.return.report and epoch fencing",
    },
    modelApplication: {
      preferenceWrite: "owner.home.model-choice.write is authoritative for the current-home default in 2.4; atum.model-choice/1.3 remains byte-frozen and its destination record is the persistence predecessor, but a 2.4 write with connectionRef takes precedence",
      connectionRef: "opaque random reference scoped to the bound owner/agent/device; never derived from an account identifier",
      reportCas: "homeEpoch plus activeMoveId, exact stored choice, nondecreasing choiceRevision and catalogRevision",
      macStatuses: ["applied", "unavailable"],
      platformPendingStatuses: ["waiting_for_home", "turn_in_progress", "catalog_refresh_required"],
      unavailablePolicy: "for any pending or unavailable Mac projection, turns are held and the billing source never changes to Atum",
      nextTurn: "application occurs only at the next turn boundary and never mutates an admitted or running turn",
      roomOverrides: "all legacy per-conversation model overrides for the moved agent are cleared on commit; preflight discloses conversation_overrides_cleared when any exist; the home default applies afterward",
      cloudConnection: {
        connectionRef: ATUM_MANAGED_CONNECTION_REF,
        source: "atum",
        catalog: "the existing managed model catalog and atum.model-choice/1.3 served offers",
        servedLineupRows: ["nguyet-thuc", "nhat-thuc"],
        clientOnlyComingSoonRow: "thai-cuc",
        audiences: ["phone", "desktop"],
      },
    },
    catalogRules: {
      ingest: "Mac-signed and exact-replay fenced; the Mac never assigns catalogRevision",
      receipt: "the platform assigns catalogRevision; it increments only when connection/model contentSha256 changes, while a null-to-moveId republish of identical content keeps the revision",
      labels: CONNECTION_LABELS,
      freshness: "freshUntilPlatform is compared only with platform time; equality is stale; stale catalogs may display but may not back preflight",
      clockClamp: { maxSkewMs: CATALOG_CLOCK_SKEW_MS, maxFreshnessMs: CATALOG_FRESHNESS_MAX_MS },
    },
    featureLossCodes: FEATURE_LOSS_CODES,
    preflightBlockedReasons: PREFLIGHT_BLOCK_REASONS,
    ownerRefusalReasons: OWNER_REFUSAL_REASONS,
    moveFailureReasons: MOVE_FAILURE_REASONS,
    progressReasonStates: {
      precommit_aborted: PRECOMMIT_FAILURE_REASONS,
      superseded: ["superseded"],
      postcommit_authoritative_target_not_serving: ["destination_unreachable"],
    },
    types: {
      ...baseContract.types,
      owner_surface_v24: enumOf(["phone", "desktop"]),
      owner_client_meta_v24: obj({ ...signed, signer: constant("owner_client"), surface: ref("owner_surface_v24"), authenticatedChannel: ref("owner_surface_v24") }),
      mac_executor_meta_v24: obj({ ...signed, signer: constant("mac_executor"), deviceServiceId: ref("uuid") }),
      feature_loss_code_v24: enumOf(FEATURE_LOSS_CODES),
      feature_loss_set_v24: arr(ref("feature_loss_code_v24"), { max: FEATURE_LOSS_CODES.length, unique: true }),
      preflight_block_reason_v24: enumOf(PREFLIGHT_BLOCK_REASONS),
      owner_refusal_reason_v24: enumOf(OWNER_REFUSAL_REASONS),
      move_failure_reason_v24: enumOf(MOVE_FAILURE_REASONS),
      model_ref_v24: str(1, 200, "[A-Za-z0-9][A-Za-z0-9._/-]*"),
      model_effort_v24: enumOf(["low", "medium", "high", "max"]),
      managed_effort_v24: enumOf(["low", "medium", "high"]),
      connection_ref_v24: str(21, 69, "conn_[A-Za-z0-9_-]{16,64}"),
      connection_label_v24: enumOf(CONNECTION_LABELS),
      own_key_source_v24: str(9, 80, "own_key:[a-z0-9][a-z0-9_-]*"),
      model_source_v24: oneOf(constant("atum"), constant("chatgpt_plan"), ref("own_key_source_v24")),
      mac_destination_v24: str(40, 40, "mac:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"),
      placement_model_choice: oneOf(
        obj({ destination: constant("cloud"), source: constant("atum"), connectionRef: constant(ATUM_MANAGED_CONNECTION_REF), model: ref("model_ref_v24"), effort: ref("managed_effort_v24") }),
        obj({ destination: ref("mac_destination_v24"), deviceServiceId: ref("uuid"), source: constant("atum"), connectionRef: ref("connection_ref_v24"), model: ref("model_ref_v24"), effort: ref("managed_effort_v24") }),
        obj({ destination: ref("mac_destination_v24"), deviceServiceId: ref("uuid"), source: constant("chatgpt_plan"), connectionRef: ref("connection_ref_v24"), model: ref("model_ref_v24"), effort: ref("model_effort_v24") }),
        obj({ destination: ref("mac_destination_v24"), deviceServiceId: ref("uuid"), source: ref("own_key_source_v24"), connectionRef: ref("connection_ref_v24"), model: ref("model_ref_v24"), effort: ref("model_effort_v24") }),
      ),
      owner_active_move_v24: obj({
        moveId: ref("uuid"), status: enumOf(["requested", "draining", "ready_to_commit"]),
        source: ref("home_location"), target: ref("home_location"),
      }),
      owner_placement_v24: obj({
        ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"),
        location: ref("home_location"), homeEpoch: ref("epoch"),
        activeMove: nullable(ref("owner_active_move_v24")),
      }),
      owner_reachability_v24: oneOf(
        obj({ state: constant("reachable"), lastSeenAtPlatform: ref("timestamp_ms") }),
        obj({ state: constant("asleep"), lastSeenAtPlatform: ref("timestamp_ms") }),
        obj({ state: constant("offline"), lastSeenAtPlatform: nullable(ref("timestamp_ms")) }),
      ),
      move_capability_v24: oneOf(
        obj({ state: constant("available"), profile: constant(PROFILE) }),
        obj({ state: constant("unavailable"), reason: enumOf(["client_update_required", "platform_not_ready"]) }),
      ),
      eligible_named_device_v24: oneOf(
        obj({ deviceServiceId: ref("uuid"), displayName: str(1, 120), eligibility: constant("ready") }),
        obj({ deviceServiceId: ref("uuid"), displayName: str(1, 120), eligibility: constant("unavailable"),
          reason: enumOf(["offline", "not_enrolled", "version_unsupported", "home_conflict", "catalog_unavailable"]) }),
      ),
      owner_placement_snapshot_v24: obj({
        meta: ref("platform_meta"), profile: constant(PROFILE), ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"),
        placement: ref("owner_placement_v24"), currentHomeReachability: ref("owner_reachability_v24"),
        eligibleDevices: arr(ref("eligible_named_device_v24"), { max: 64 }),
        moveCapability: ref("move_capability_v24"), observedAtPlatform: ref("timestamp_ms"),
      }),
      owner_preflight_request_v24: obj({
        meta: ref("owner_client_meta_v24"), idempotencyKey: ref("uuid"), agentPrincipal: ref("uuid"),
        target: ref("home_location"), chosenModel: ref("placement_model_choice"), catalogRevision: int(0, MAX_SAFE),
        expectedHomeEpoch: ref("epoch"), expectedActiveMoveId: nullable(ref("uuid")),
      }),
      preflight_common_v24: obj({
        meta: ref("platform_meta"), requestId: ref("uuid"), preflightId: ref("uuid"), preflightRevision: ref("epoch"),
        ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), source: ref("home_location"), target: ref("home_location"),
        chosenModel: ref("placement_model_choice"), catalogRevision: int(0, MAX_SAFE),
        expectedHomeEpoch: ref("epoch"), expectedActiveMoveId: nullable(ref("uuid")),
        featureInventoryRevision: ref("epoch"), evaluatedAtPlatform: ref("timestamp_ms"), expiresAtPlatform: ref("timestamp_ms"),
        sourceReachability: ref("owner_reachability_v24"), lastCheckpointAtPlatform: nullable(ref("timestamp_ms")),
        checkpointLoss: ref("checkpoint_loss_disclosure_v24"),
        conversationOverrideCount: int(0, MAX_SAFE), featureLosses: ref("feature_loss_set_v24"),
      }),
      checkpoint_loss_disclosure_v24: oneOf(
        obj({ state: constant("not_required") }),
        obj({ state: constant("disclosed"), lossCode: constant("changes_since_last_checkpoint_lost"),
          lastCheckpointAtPlatform: ref("timestamp_ms") }),
      ),
      owner_move_preflight_v24: oneOf(
        obj({ common: ref("preflight_common_v24"), outcome: constant("ready"), reason: constant(null) }),
        obj({ common: ref("preflight_common_v24"), outcome: constant("blocked"), reason: ref("preflight_block_reason_v24") }),
      ),
      accepted_preflight_v24: obj({
        preflightId: ref("uuid"), preflightRevision: ref("epoch"), expiresAtPlatform: ref("timestamp_ms"),
        featureInventoryRevision: ref("epoch"), catalogRevision: int(0, MAX_SAFE),
        chosenModel: ref("placement_model_choice"), featureLosses: ref("feature_loss_set_v24"),
        lastCheckpointAtPlatform: nullable(ref("timestamp_ms")), conversationOverrideCount: int(0, MAX_SAFE),
        checkpointLoss: ref("checkpoint_loss_disclosure_v24"),
      }),
      accepted_preflight_forced_v24: obj({
        preflightId: ref("uuid"), preflightRevision: ref("epoch"), expiresAtPlatform: ref("timestamp_ms"),
        featureInventoryRevision: ref("epoch"), catalogRevision: int(0, MAX_SAFE),
        chosenModel: ref("placement_model_choice"), featureLosses: ref("feature_loss_set_v24"),
        lastCheckpointAtPlatform: ref("timestamp_ms"), conversationOverrideCount: int(0, MAX_SAFE),
        checkpointLoss: obj({ state: constant("disclosed"),
          lossCode: constant("changes_since_last_checkpoint_lost"), lastCheckpointAtPlatform: ref("timestamp_ms") }),
      }),
      owner_move_request_v24: oneOf(
        obj({ meta: ref("owner_client_meta_v24"), moveId: ref("uuid"), idempotencyKey: ref("uuid"),
          agentPrincipal: ref("uuid"), target: ref("home_location"), expectedHomeEpoch: ref("epoch"),
          expectedActiveMoveId: nullable(ref("uuid")), acceptedPreflight: ref("accepted_preflight_v24"),
          acceptCheckpointLoss: constant(false) }),
        obj({ meta: ref("owner_client_meta_v24"), moveId: ref("uuid"), idempotencyKey: ref("uuid"),
          agentPrincipal: ref("uuid"), target: ref("home_location"), expectedHomeEpoch: ref("epoch"),
          expectedActiveMoveId: nullable(ref("uuid")), acceptedPreflight: ref("accepted_preflight_forced_v24"),
          acceptCheckpointLoss: constant(true) }),
      ),
      owner_move_cancel_v24: obj({
        meta: ref("owner_client_meta_v24"), cancelId: ref("uuid"), idempotencyKey: ref("uuid"),
        agentPrincipal: ref("uuid"), moveId: ref("uuid"), expectedHomeEpoch: ref("epoch"),
        expectedActiveMoveId: ref("uuid"),
      }),
      owner_move_refusal_v24: obj({
        meta: ref("platform_meta"), operation: enumOf(["request", "cancel"]), requestId: ref("uuid"),
        moveId: nullable(ref("uuid")), outcome: constant("refused"), reason: ref("owner_refusal_reason_v24"),
        currentHomeEpoch: ref("epoch"), currentActiveMoveId: nullable(ref("uuid")),
      }),
      owner_model_choice_write_v24: obj({
        meta: ref("owner_client_meta_v24"), idempotencyKey: ref("uuid"), agentPrincipal: ref("uuid"),
        currentHome: ref("home_location"), expectedHomeId: ref("uuid"), expectedHomeEpoch: ref("epoch"),
        expectedActiveMoveId: nullable(ref("uuid")), expectedChoiceRevision: int(0, MAX_SAFE),
        choice: ref("placement_model_choice"),
      }),
      owner_model_choice_receipt_v24: obj({
        meta: ref("platform_meta"), requestId: ref("uuid"), idempotencyKey: ref("uuid"),
        choiceRevision: ref("epoch"), choice: ref("placement_model_choice"),
        outcome: enumOf(["applied", "replay"]), applicationBoundary: constant("next_turn_boundary"),
      }),
      owner_model_choice_refusal_v24: obj({
        meta: ref("platform_meta"), requestId: ref("uuid"), idempotencyKey: ref("uuid"),
        outcome: constant("refused"), reason: enumOf(["stale_home", "active_move_changed",
          "stale_choice_revision", "catalog_stale", "connection_unavailable", "model_unavailable",
          "idempotency_conflict", "destination_not_current", "surface_mismatch"]),
        currentHome: ref("home_location"), currentHomeEpoch: ref("epoch"),
        currentActiveMoveId: nullable(ref("uuid")), currentChoiceRevision: int(0, MAX_SAFE),
      }),
      progress_model_application_v24: enumOf(["not_selected", "pending_next_turn", "applied", "unavailable"]),
      owner_move_progress_v24: oneOf(
        obj({ ...progressBase, state: constant("finishing_current_work"), baseMoveStatus: enumOf(["requested", "draining"]),
          reason: constant(null), authoritativeHome: ref("home_location") }),
        obj({ ...progressBase, state: constant("moving"), baseMoveStatus: constant("ready_to_commit"),
          reason: constant(null), authoritativeHome: ref("home_location") }),
        obj({ ...progressBase, state: constant("waiting_for_destination"), baseMoveStatus: constant("committed"),
          reason: constant("destination_not_serving"), authoritativeHome: ref("home_location") }),
        obj({ ...progressBase, state: constant("reconciling"), baseMoveStatus: enumOf(["requested", "draining", "ready_to_commit", "committed"]),
          reason: constant("effect_unknown"), authoritativeHome: ref("home_location") }),
        obj({ ...progressBase, target: obj({ kind: constant("cloud") }), state: constant("ready"),
          baseMoveStatus: constant("committed"), reason: constant(null), authoritativeHome: obj({ kind: constant("cloud") }),
          servingSigner: constant("cloud_workload"), modelApplication: ref("progress_model_application_v24"),
          conversationOverridesCleared: bool }),
        obj({ ...progressBase, target: obj({ kind: constant("mac"), deviceServiceId: ref("uuid") }),
          state: constant("ready"), baseMoveStatus: constant("committed"), reason: constant(null),
          authoritativeHome: obj({ kind: constant("mac"), deviceServiceId: ref("uuid") }),
          servingSigner: constant("mac_executor"), modelApplication: ref("progress_model_application_v24"),
          conversationOverridesCleared: bool }),
        obj({ ...progressBase, state: constant("failed"), baseMoveStatus: constant("aborted"),
          reason: enumOf(PRECOMMIT_FAILURE_REASONS), currentAuthoritativeHome: ref("home_location"), oldHomeResumed: bool }),
        obj({ ...progressBase, state: constant("failed"), baseMoveStatus: constant("superseded"),
          reason: constant("superseded"), currentAuthoritativeHome: ref("home_location"), oldHomeResumed: constant(true) }),
        obj({ ...progressBase, state: constant("failed"), baseMoveStatus: constant("committed"),
          reason: constant("destination_unreachable"), currentAuthoritativeHome: ref("home_location"),
          oldHomeResumed: constant(false) }),
      ),
      portable_placement_lineage_v24: obj({
        ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"),
        source: ref("home_location"), homeEpoch: ref("epoch"), placementRevision: ref("epoch"),
        generation: ref("epoch"), parentGeneration: ref("epoch"), manifestSha256: ref("sha256_hex"),
      }),
      cloud_portable_lineage_v24: obj({
        ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"),
        source: obj({ kind: constant("cloud") }), homeEpoch: ref("epoch"), placementRevision: ref("epoch"),
        generation: ref("epoch"), parentGeneration: ref("epoch"), manifestSha256: ref("sha256_hex"),
      }),
      cloud_archive_export_v24: obj({
        meta: ref("workload_meta"), fence: ref("executor_lease_fence"), moveId: ref("uuid"),
        expectedActiveMoveId: ref("uuid"), lineage: ref("cloud_portable_lineage_v24"),
        exportAdapter: constant("cloud_home_store_v1"), sourceArchiveSha256: ref("sha256_hex"),
        sourceSealing: constant("controller_workload_key_custody"), workloadKeysExposed: constant(false),
      }),
      archive_export_receipt_v24: obj({
        meta: ref("platform_meta"), moveId: ref("uuid"), sourceArchiveSha256: ref("sha256_hex"),
        lineage: ref("cloud_portable_lineage_v24"), outcome: enumOf(["exported", "replay", "refused"]),
        reason: nullable(enumOf(["stale_home", "active_move_changed", "source_archive_unavailable", "idempotency_conflict"])),
      }),
      controller_archive_conversion_v24: obj({
        meta: ref("platform_meta"), moveId: ref("uuid"), lineage: ref("cloud_portable_lineage_v24"),
        conversionAdapter: constant("trusted_controller_portable_archive_v1"), sourceArchiveSha256: ref("sha256_hex"),
        portableArchiveSha256: ref("sha256_hex"), portableManifestSha256: ref("sha256_hex"),
        outputSealing: constant("owner_agent_home"), workloadKeysExposed: constant(false), verified: constant(true),
      }),
      archive_conversion_receipt_v24: obj({
        meta: ref("platform_meta"), moveId: ref("uuid"), sourceArchiveSha256: ref("sha256_hex"),
        portableArchiveSha256: nullable(ref("sha256_hex")), lineage: ref("cloud_portable_lineage_v24"),
        outcome: enumOf(["converted", "replay", "refused"]),
        reason: nullable(enumOf(["lineage_mismatch", "integrity_check_failed", "idempotency_conflict"])),
      }),
      portable_archive_import_v24: obj({
        meta: ref("platform_meta"), moveId: ref("uuid"), lineage: ref("portable_placement_lineage_v24"),
        target: ref("home_location"), importAdapter: constant("portable_home_import_v1"),
        portableArchiveSha256: ref("sha256_hex"), portableManifestSha256: ref("sha256_hex"),
        outputSealing: enumOf(["owner_agent_home", "cloud_home_store_controller_workload"]),
        credentialMaterialIncluded: constant(false),
      }),
      archive_import_receipt_v24: obj({
        meta: ref("executor_meta"), moveId: ref("uuid"), target: ref("home_location"),
        lineage: ref("portable_placement_lineage_v24"), portableArchiveSha256: ref("sha256_hex"),
        portableManifestSha256: ref("sha256_hex"),
        outcome: enumOf(["imported", "replay", "refused"]),
        reason: nullable(enumOf(["stale_home", "active_move_changed", "integrity_check_failed", "idempotency_conflict"])),
      }),
      sanitized_mac_model_v24: obj({
        model: ref("model_ref_v24"), modelLabel: str(1, 120, "[A-Za-z0-9][A-Za-z0-9 ._+/-]{0,119}"),
        efforts: arr(ref("model_effort_v24"), { min: 1, max: 4, unique: true }),
        defaultEffort: ref("model_effort_v24"),
      }),
      sanitized_mac_connection_v24: obj({
        connectionRef: ref("connection_ref_v24"), source: ref("model_source_v24"),
        providerLabel: ref("connection_label_v24"), state: enumOf(["available", "needs_attention"]),
        models: arr(ref("sanitized_mac_model_v24"), { min: 1, max: 256 }),
      }),
      catalog_ingest_v24: obj({
        meta: ref("mac_executor_meta_v24"), publishId: ref("uuid"), idempotencyKey: ref("uuid"),
        deviceServiceId: ref("uuid"),
        ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), homeId: ref("uuid"), homeEpoch: ref("epoch"),
        activeMoveId: nullable(ref("uuid")), clientCatalogRevision: ref("epoch"),
        contentSha256: ref("sha256_hex"),
        generatedAtPlatformEstimate: ref("timestamp_ms"), freshUntilPlatform: ref("timestamp_ms"),
        connections: arr(ref("sanitized_mac_connection_v24"), { max: 64 }),
      }),
      catalog_ingest_receipt_v24: obj({
        meta: ref("platform_meta"), publishId: ref("uuid"), deviceServiceId: ref("uuid"),
        previousCatalogRevision: ref("epoch"), catalogRevision: ref("epoch"), contentSha256: ref("sha256_hex"),
        contentChanged: bool, receivedAtPlatform: ref("timestamp_ms"),
        effectiveGeneratedAtPlatform: ref("timestamp_ms"), effectiveFreshUntilPlatform: ref("timestamp_ms"),
        outcome: enumOf(["accepted", "replay", "refused"]),
        reason: nullable(enumOf(["stale_home", "active_move_changed", "stale_catalog_revision", "idempotency_conflict"])),
      }),
      catalog_move_republish_case_v24: obj({
        ingest: ref("catalog_ingest_v24"), receipt: ref("catalog_ingest_receipt_v24"),
        chosenConnectionRef: ref("connection_ref_v24"), chosenModel: ref("model_ref_v24"),
        expect: obj({ outcome: constant("commit_allowed"), reason: constant("catalog_content_unchanged") }),
      }),
      mac_connection_catalog_v24: oneOf(
        obj({ profile: constant(PROFILE), ...ownerBinding, homeId: ref("uuid"), homeEpoch: ref("epoch"),
          catalogRevision: ref("epoch"), receivedAtPlatform: ref("timestamp_ms"), freshUntilPlatform: ref("timestamp_ms"),
          freshness: constant("fresh"), connections: arr(ref("sanitized_mac_connection_v24"), { min: 1, max: 64 }) }),
        obj({ profile: constant(PROFILE), ...ownerBinding, homeId: ref("uuid"), homeEpoch: ref("epoch"),
          catalogRevision: ref("epoch"), receivedAtPlatform: ref("timestamp_ms"), freshUntilPlatform: ref("timestamp_ms"),
          freshness: constant("stale"), connections: arr(ref("sanitized_mac_connection_v24"), { max: 64 }) }),
        obj({ profile: constant(PROFILE), ...ownerBinding, homeId: ref("uuid"), homeEpoch: ref("epoch"),
          catalogRevision: ref("epoch"), receivedAtPlatform: ref("timestamp_ms"), freshUntilPlatform: ref("timestamp_ms"),
          freshness: constant("unavailable"), connections: constant([]),
          reason: enumOf(["home_offline", "catalog_unreachable", "catalog_not_published"]) }),
      ),
      model_application_projection_v24: oneOf(
        obj({ ...projectionBinding, status: constant("pending"),
          reason: enumOf(["waiting_for_home", "turn_in_progress", "catalog_refresh_required"]),
          turnDisposition: constant("held"), billingSourceChange: constant("forbidden"),
          appliedAtPlatform: constant(null), appliedTurnSequence: constant(null) }),
        obj({ ...projectionBinding, status: constant("applied"), reason: constant(null),
          activeMoveId: constant(null),
          turnDisposition: constant("ready"), billingSourceChange: constant("none"),
          appliedAtPlatform: ref("timestamp_ms"), appliedTurnSequence: ref("epoch") }),
        obj({ ...projectionBinding, status: constant("unavailable"), reason: enumOf(MAC_APPLICATION_UNAVAILABLE_REASONS),
          turnDisposition: constant("held"), billingSourceChange: constant("forbidden"),
          appliedAtPlatform: constant(null), appliedTurnSequence: constant(null) }),
      ),
      home_model_application_report_v24: obj({
        meta: ref("mac_executor_meta_v24"), applicationId: ref("uuid"), idempotencyKey: ref("uuid"),
        fence: ref("executor_lease_fence"), expectedHomeId: ref("uuid"),
        expectedHomeEpoch: ref("epoch"), expectedActiveMoveId: nullable(ref("uuid")),
        choiceRevision: int(0, MAX_SAFE), catalogRevision: ref("epoch"), storedChoice: ref("placement_model_choice"),
        reportedStatus: oneOf(
          obj({ status: constant("applied"), appliedAtPlatform: ref("timestamp_ms"), appliedTurnSequence: ref("epoch") }),
          obj({ status: constant("unavailable"), reason: enumOf(MAC_APPLICATION_UNAVAILABLE_REASONS) }),
        ),
      }),
      application_admission_case_v24: obj({
        report: ref("home_model_application_report_v24"),
        current: obj({ ownerUserId: ref("user_id"), agentPrincipal: ref("uuid"), deviceServiceId: ref("uuid"),
          homeId: ref("uuid"), homeEpoch: ref("epoch"), activeMoveId: nullable(ref("uuid")),
          choiceRevision: int(0, MAX_SAFE), catalogRevision: ref("epoch"), storedChoice: ref("placement_model_choice") }),
        expect: oneOf(
          obj({ outcome: constant("accepted"), reason: constant("current_choice_and_home") }),
          obj({ outcome: constant("refused"), reason: enumOf(["wrong_device", "stale_home", "active_move_changed",
            "stale_choice_revision", "stale_catalog_revision", "choice_mismatch"]) }),
        ),
      }),
      preflight_acceptance_case_v24: obj({
        phase: enumOf(["request", "commit"]), nowPlatform: ref("timestamp_ms"),
        preflight: ref("owner_move_preflight_v24"), request: ref("owner_move_request_v24"),
        currentFeatureInventoryRevision: ref("epoch"), currentCatalogRevision: int(0, MAX_SAFE),
        recomputedFeatureLosses: ref("feature_loss_set_v24"),
        expect: oneOf(
          obj({ outcome: constant("accepted"), reason: constant("preflight_current") }),
          obj({ outcome: constant("refused"), reason: enumOf(["preflight_not_ready", "preflight_expired",
            "preflight_stale", "catalog_stale", "feature_losses_changed", "binding_mismatch"]) }),
        ),
      }),
      preflight_rule_case_v24: oneOf(
        obj({ rule: constant("unreachable_checkpoint_loss"), sourceState: enumOf(["asleep", "offline"]),
          lossCode: constant("changes_since_last_checkpoint_lost"), lastCheckpointAtPlatform: ref("timestamp_ms") }),
        obj({ rule: constant("mac_to_cloud_disclosures"), target: obj({ kind: constant("cloud") }),
          codes: constant(["local_browser_sessions_unavailable", "local_files_unavailable",
            "local_tools_unavailable", "model_source_changes_to_atum"]) }),
        obj({ rule: constant("conversation_override_disclosure"), count: int(1, MAX_SAFE),
          lossCode: constant("conversation_overrides_cleared") }),
        obj({ rule: constant("checkpoint_loss_acceptance"), acceptCheckpointLoss: constant(true),
          lossCode: constant("changes_since_last_checkpoint_lost"), lastCheckpointAtPlatform: ref("timestamp_ms") }),
        obj({ rule: constant("cloud_catalog_revision"), target: obj({ kind: constant("cloud") }),
          catalogRevision: constant(0) }),
      ),
      move_recovery_case_v24: obj({
        currentPlacement: ref("placement_record"), source: ref("home_location"), sourceHomeEpoch: ref("epoch"),
        moveStatus: enumOf(["aborted", "committed"]), expect: oneOf(
          obj({ outcome: constant("resumable"), reason: constant("old_home_still_authoritative") }),
          obj({ outcome: constant("quarantine"), reason: constant("committed_epoch_fences_source") }),
        ),
      }),
      offline_execution_case_v24: obj({
        home: obj({ kind: constant("mac"), deviceServiceId: ref("uuid") }), reachable: constant(false),
        pendingWork: constant(true), policy: constant("wait_for_home"), paidCloudFallback: constant(false),
        expect: obj({ outcome: constant("held"), reason: constant("waiting_for_home") }),
      }),
      archive_pipeline_case_v24: oneOf(
        obj({
          direction: constant("cloud_to_mac"),
          export: ref("cloud_archive_export_v24"), exportReceipt: ref("archive_export_receipt_v24"),
          conversion: ref("controller_archive_conversion_v24"), conversionReceipt: ref("archive_conversion_receipt_v24"),
          import: ref("portable_archive_import_v24"), importReceipt: ref("archive_import_receipt_v24"),
          commit: obj({ moveId: ref("uuid"), source: ref("home_location"), target: ref("home_location"),
            selectedGeneration: ref("epoch"), expectedPlacementRevision: ref("epoch"), nextPlacementRevision: ref("epoch") }),
          ordering: constant(["source_checkpoint", "cloud_export", "controller_conversion", "target_import",
            "target_receipt", "move_commit"]),
          expect: oneOf(
            obj({ outcome: constant("accepted"), reason: constant("lineage_equalities_hold") }),
            obj({ outcome: constant("refused"), reason: enumOf(["move_mismatch", "archive_mismatch",
              "lineage_mismatch", "generation_mismatch", "revision_mismatch", "target_mismatch", "receipt_mismatch"]) }),
          ),
        }),
        obj({
          direction: constant("mac_to_cloud"), import: ref("portable_archive_import_v24"),
          importReceipt: ref("archive_import_receipt_v24"),
          commit: obj({ moveId: ref("uuid"), source: ref("home_location"), target: ref("home_location"),
            selectedGeneration: ref("epoch"), expectedPlacementRevision: ref("epoch"), nextPlacementRevision: ref("epoch") }),
          ordering: constant(["source_checkpoint", "platform_import", "cloud_receipt", "move_commit"]),
          expect: oneOf(
            obj({ outcome: constant("accepted"), reason: constant("lineage_equalities_hold") }),
            obj({ outcome: constant("refused"), reason: enumOf(["move_mismatch", "archive_mismatch",
              "lineage_mismatch", "generation_mismatch", "revision_mismatch", "target_mismatch", "receipt_mismatch"]) }),
          ),
        }),
      ),
    },
    messages: {
      ...baseContract.messages,
      "owner.home.snapshot": { direction: "controller_to_owner_v24", schema: ref("owner_placement_snapshot_v24") },
      "owner.home.move.preflight-request": { direction: "owner_to_controller_v24", schema: ref("owner_preflight_request_v24") },
      "owner.home.move.preflight": { direction: "controller_to_owner_v24", schema: ref("owner_move_preflight_v24") },
      "owner.home.move.request": { direction: "owner_to_controller_v24", schema: ref("owner_move_request_v24") },
      "owner.home.move.cancel": { direction: "owner_to_controller_v24", schema: ref("owner_move_cancel_v24") },
      "owner.home.move.refusal": { direction: "controller_to_owner_v24", schema: ref("owner_move_refusal_v24") },
      "owner.home.move.progress": { direction: "controller_to_owner_v24", schema: ref("owner_move_progress_v24") },
      "owner.home.model-choice.write": { direction: "owner_to_controller_v24", schema: ref("owner_model_choice_write_v24") },
      "owner.home.model-choice.receipt": { direction: "controller_to_owner_v24", schema: ref("owner_model_choice_receipt_v24") },
      "owner.home.model-choice.refusal": { direction: "controller_to_owner_v24", schema: ref("owner_model_choice_refusal_v24") },
      "home.connection-catalog.ingest": { direction: "mac_to_controller_v24", schema: ref("catalog_ingest_v24") },
      "home.connection-catalog.receipt": { direction: "controller_to_mac_v24", schema: ref("catalog_ingest_receipt_v24") },
      "home.connection-catalog": { direction: "controller_to_owner_v24", schema: ref("mac_connection_catalog_v24") },
      "case.catalog-move-republish-v24": { direction: "conformance", schema: ref("catalog_move_republish_case_v24") },
      "home.model-choice.projection": { direction: "controller_to_owner_v24", schema: ref("model_application_projection_v24") },
      "home.model-choice.application": { direction: "mac_to_controller_v24", schema: ref("home_model_application_report_v24") },
      "home.cloud-archive.export": { direction: "cloud_to_controller_v24", schema: ref("cloud_archive_export_v24") },
      "home.cloud-archive.export-receipt": { direction: "controller_internal_v24", schema: ref("archive_export_receipt_v24") },
      "home.archive.convert": { direction: "controller_internal_v24", schema: ref("controller_archive_conversion_v24") },
      "home.archive.convert-receipt": { direction: "controller_internal_v24", schema: ref("archive_conversion_receipt_v24") },
      "home.archive.import": { direction: "controller_internal_v24", schema: ref("portable_archive_import_v24") },
      "home.archive.import-receipt": { direction: "executor_to_controller_v24", schema: ref("archive_import_receipt_v24") },
      "case.preflight-acceptance-v24": { direction: "conformance", schema: ref("preflight_acceptance_case_v24") },
      "case.preflight-rule-v24": { direction: "conformance", schema: ref("preflight_rule_case_v24") },
      "case.model-application-admission-v24": { direction: "conformance", schema: ref("application_admission_case_v24") },
      "case.move-recovery-v24": { direction: "conformance", schema: ref("move_recovery_case_v24") },
      "case.offline-execution-v24": { direction: "conformance", schema: ref("offline_execution_case_v24") },
      "case.archive-pipeline-v24": { direction: "conformance", schema: ref("archive_pipeline_case_v24") },
    },
    invariants: [
      ...baseContract.invariants,
      ...["owner.home.move.preflight-request", "owner.home.move.request", "owner.home.move.cancel"].map((message) => ({
        id: `${message}.surface_authenticated`, message, op: "same", left: "meta.surface", right: "meta.authenticatedChannel", required: true,
      })),
      { id: "owner-model-write.surface_authenticated", message: "owner.home.model-choice.write", op: "same",
        left: "meta.surface", right: "meta.authenticatedChannel", required: true },
      { id: "owner-model-write.model_device", message: "owner.home.model-choice.write", op: "same",
        left: "currentHome.deviceServiceId", right: "choice.deviceServiceId", required: false },
      { id: "preflight.source_differs_target", message: "owner.home.move.preflight", op: "not_same",
        left: "common.source", right: "common.target", required: true },
      { id: "preflight.expires_after_evaluation", message: "owner.home.move.preflight", op: "le",
        left: "common.evaluatedAtPlatform", right: ["common.expiresAtPlatform"], required: true, offset: -1 },
      { id: "preflight.losses_codepoint_sorted", message: "owner.home.move.preflight", op: "sorted_unique",
        left: "common.featureLosses", required: true },
      { id: "owner-request.losses_codepoint_sorted", message: "owner.home.move.request", op: "sorted_unique",
        left: "acceptedPreflight.featureLosses", required: true },
      { id: "preflight-request.model_device", message: "owner.home.move.preflight-request", op: "same",
        left: "target.deviceServiceId", right: "chosenModel.deviceServiceId", required: false },
      { id: "preflight-request.cloud_catalog_zero", message: "owner.home.move.preflight-request", op: "eq",
        left: "catalogRevision", right: [], required: true,
        when: { path: "target.kind", equals: "cloud" } },
      { id: "preflight.model_device", message: "owner.home.move.preflight", op: "same",
        left: "common.target.deviceServiceId", right: "common.chosenModel.deviceServiceId", required: false },
      { id: "preflight.cloud_catalog_zero", message: "owner.home.move.preflight", op: "eq",
        left: "common.catalogRevision", right: [], required: true,
        when: { path: "common.target.kind", equals: "cloud" } },
      { id: "owner-request.model_device", message: "owner.home.move.request", op: "same",
        left: "target.deviceServiceId", right: "acceptedPreflight.chosenModel.deviceServiceId", required: false },
      { id: "owner-request.cloud_catalog_zero", message: "owner.home.move.request", op: "eq",
        left: "acceptedPreflight.catalogRevision", right: [], required: true,
        when: { path: "target.kind", equals: "cloud" } },
      { id: "progress.source_differs_target", message: "owner.home.move.progress", op: "not_same",
        left: "source", right: "target", required: true },
      { id: "progress.finishing_authority_source", message: "owner.home.move.progress", op: "same",
        left: "authoritativeHome", right: "source", required: true,
        when: { path: "state", equals: "finishing_current_work" } },
      { id: "progress.moving_authority_source", message: "owner.home.move.progress", op: "same",
        left: "authoritativeHome", right: "source", required: true,
        when: { path: "state", equals: "moving" } },
      { id: "progress.waiting_authority_target", message: "owner.home.move.progress", op: "same",
        left: "authoritativeHome", right: "target", required: true,
        when: { path: "state", equals: "waiting_for_destination" } },
      { id: "progress.ready_authority_target", message: "owner.home.move.progress", op: "same",
        left: "authoritativeHome", right: "target", required: true,
        when: { path: "state", equals: "ready" } },
      { id: "progress.failed_resumed_authority_source", message: "owner.home.move.progress", op: "same",
        left: "currentAuthoritativeHome", right: "source", required: true,
        when: { path: "oldHomeResumed", equals: true } },
      { id: "progress.failed_not_resumed_authority_target", message: "owner.home.move.progress", op: "same",
        left: "currentAuthoritativeHome", right: "target", required: true,
        when: { path: "oldHomeResumed", equals: false } },
      { id: "catalog-ingest.device_binding", message: "home.connection-catalog.ingest", op: "same",
        left: "meta.deviceServiceId", right: "deviceServiceId", required: true },
      { id: "catalog-receipt.same_content_revision", message: "home.connection-catalog.receipt", op: "eq",
        left: "catalogRevision", right: ["previousCatalogRevision"], required: true,
        when: { path: "contentChanged", equals: false } },
      { id: "catalog-receipt.changed_content_revision", message: "home.connection-catalog.receipt", op: "eq",
        left: "catalogRevision", right: ["previousCatalogRevision"], required: true, offset: 1,
        when: { path: "contentChanged", equals: true } },
      { id: "catalog-receipt.generated_upper_clamp", message: "home.connection-catalog.receipt", op: "le",
        left: "effectiveGeneratedAtPlatform", right: ["receivedAtPlatform"], required: true,
        offset: CATALOG_CLOCK_SKEW_MS },
      { id: "catalog-receipt.received_upper_clamp", message: "home.connection-catalog.receipt", op: "le",
        left: "receivedAtPlatform", right: ["effectiveGeneratedAtPlatform"], required: true,
        offset: CATALOG_CLOCK_SKEW_MS },
      { id: "catalog-receipt.freshness_upper_clamp", message: "home.connection-catalog.receipt", op: "le",
        left: "effectiveFreshUntilPlatform", right: ["receivedAtPlatform"], required: true,
        offset: CATALOG_FRESHNESS_MAX_MS },
      { id: "catalog-move-republish.content_same", message: "case.catalog-move-republish-v24", op: "same",
        left: "ingest.contentSha256", right: "receipt.contentSha256", required: true },
      { id: "model-application.fence_home", message: "home.model-choice.application", op: "same",
        left: "fence.homeId", right: "expectedHomeId", required: true },
      { id: "model-application.fence_epoch", message: "home.model-choice.application", op: "eq",
        left: "fence.homeEpoch", right: ["expectedHomeEpoch"], required: true },
      { id: "model-application.device_binding", message: "home.model-choice.application", op: "same",
        left: "meta.deviceServiceId", right: "storedChoice.deviceServiceId", required: true },
      { id: "model-projection.device_binding", message: "home.model-choice.projection", op: "same",
        left: "deviceServiceId", right: "choice.deviceServiceId", required: true },
      { id: "archive-convert.manifest_lineage", message: "home.archive.convert", op: "same",
        left: "lineage.manifestSha256", right: "portableManifestSha256", required: true },
      { id: "archive-import.manifest_lineage", message: "home.archive.import", op: "same",
        left: "lineage.manifestSha256", right: "portableManifestSha256", required: true },
      { id: "archive-pipeline.equalities", message: "case.archive-pipeline-v24",
        op: "agent_home_archive_pipeline_v24" },
    ],
    state_machines: {
      ...baseContract.state_machines,
      move_v24: {
        ...baseContract.state_machines.move,
        transitions: [
          ...baseContract.state_machines.move.transitions,
          ["draining", "ready_to_commit", "source_unreachable_forced"],
        ],
      },
      owner_move_progress: {
        states: ["finishing_current_work", "moving", "waiting_for_destination", "reconciling", "ready", "failed"],
        initial: ["finishing_current_work"], terminal: ["ready", "failed"],
        transitions: [
          ["finishing_current_work", "moving", "source_quiesced"],
          ["finishing_current_work", "moving", "source_unreachable_forced"],
          ["finishing_current_work", "failed", "source_failed"],
          ["finishing_current_work", "reconciling", "effect_unknown"],
          ["moving", "waiting_for_destination", "cas_committed"],
          ["moving", "failed", "move_failed"],
          ["moving", "reconciling", "effect_unknown"],
          ["waiting_for_destination", "ready", "destination_ready"],
          ["waiting_for_destination", "failed", "destination_failed"],
          ["waiting_for_destination", "reconciling", "effect_unknown"],
          ["reconciling", "moving", "reconciled_precommit"],
          ["reconciling", "waiting_for_destination", "reconciled_committed"],
          ["reconciling", "ready", "destination_ready"],
          ["reconciling", "failed", "move_failed"],
        ],
      },
    },
  };

  const macChoice = modelChoice();
  const cloudChoice = modelChoice(cloud());
  const macConnection = {
    connectionRef: opaqueConnection(), source: "chatgpt_plan", providerLabel: "ChatGPT", state: "available",
    models: [{ model: "gpt-5.6-luna", modelLabel: "GPT-5.6 Luna", efforts: ["low", "medium", "high", "max"], defaultEffort: "medium" }],
  };
  const currentOwnerPlacement = {
    ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal,
    homeId: T.generationId, location: cloud(), homeEpoch: 4, activeMove: null,
  };
  const snapshot = {
    meta: platformMeta(), profile: PROFILE, ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal,
    placement: currentOwnerPlacement,
    currentHomeReachability: { state: "reachable", lastSeenAtPlatform: T.now },
    eligibleDevices: [{ deviceServiceId: T.computerId, displayName: "Mac mini", eligibility: "ready" }],
    moveCapability: { state: "available", profile: PROFILE }, observedAtPlatform: T.now,
  };
  const preflightRequest = {
    meta: ownerMeta(), idempotencyKey: T.installerId, agentPrincipal: T.agentPrincipal,
    target: mac(), chosenModel: macChoice, catalogRevision: 4,
    expectedHomeEpoch: 4, expectedActiveMoveId: null,
  };
  const preflightCommon = (overrides = {}) => ({
    meta: platformMeta(), requestId: T.requestId, preflightId: T.migrationId, preflightRevision: 3,
    ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, source: cloud(), target: mac(),
    chosenModel: macChoice, catalogRevision: 4, expectedHomeEpoch: 4, expectedActiveMoveId: null,
    featureInventoryRevision: 7, evaluatedAtPlatform: T.now, expiresAtPlatform: T.now + 300_000,
    sourceReachability: { state: "reachable", lastSeenAtPlatform: T.now },
    lastCheckpointAtPlatform: T.now - 60_000, conversationOverrideCount: 0, featureLosses: [],
    checkpointLoss: { state: "not_required" },
    ...overrides,
  });
  const preflight = (common = preflightCommon(), outcome = "ready", reason = null) => ({ common, outcome, reason });
  const acceptedPreflight = (common = preflightCommon()) => ({
    preflightId: T.migrationId, preflightRevision: 3, expiresAtPlatform: common.expiresAtPlatform,
    featureInventoryRevision: common.featureInventoryRevision, catalogRevision: common.catalogRevision,
    chosenModel: common.chosenModel, featureLosses: common.featureLosses,
    lastCheckpointAtPlatform: common.lastCheckpointAtPlatform,
    conversationOverrideCount: common.conversationOverrideCount,
    checkpointLoss: common.checkpointLoss,
  });
  const ownerRequest = (common = preflightCommon(), overrides = {}) => ({
    meta: ownerMeta(), moveId: T.migrationId, idempotencyKey: T.installerId,
    agentPrincipal: T.agentPrincipal, target: common.target, expectedHomeEpoch: common.expectedHomeEpoch,
    expectedActiveMoveId: common.expectedActiveMoveId, acceptedPreflight: acceptedPreflight(common),
    acceptCheckpointLoss: false, ...overrides,
  });
  const baseMoveRequest = (source, target, expectedHomeEpoch, expectedPlacementRevision) => ({
    meta: platformMeta(), moveId: T.migrationId, idempotencyKey: T.installerId, homeId: T.generationId,
    ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, source, target,
    expectedHomeEpoch, expectedPlacementRevision, requestedAtPlatform: T.now,
    intent: "manual", priority: "manual", trigger: "owner_request",
  });
  const baseMoveCommit = (source, target, expectedHomeEpoch, expectedPlacementRevision, selectedGeneration) => ({
    meta: platformMeta(), moveId: T.migrationId, idempotencyKey: T.installerId, source, target,
    expectedHomeEpoch, nextHomeEpoch: expectedHomeEpoch + 1,
    expectedPlacementRevision, nextPlacementRevision: expectedPlacementRevision + 1,
    selectedGeneration, rollbackFloorGeneration: 8, outcome: "committed", committedAtPlatform: T.now,
  });
  const progress = (state, sequence, fields = {}) => ({
    profile: PROFILE, ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal,
    moveId: T.migrationId, sequence, source: cloud(), target: mac(), updatedAtPlatform: T.now,
    state, ...fields,
  });
  const exportMessage = {
    meta: workloadMeta(), fence: fence(), moveId: T.migrationId, expectedActiveMoveId: T.migrationId,
    lineage: lineage(), exportAdapter: "cloud_home_store_v1", sourceArchiveSha256: "e".repeat(64),
    sourceSealing: "controller_workload_key_custody", workloadKeysExposed: false,
  };
  const exportReceipt = {
    meta: platformMeta(), moveId: T.migrationId, sourceArchiveSha256: "e".repeat(64), lineage: lineage(),
    outcome: "exported", reason: null,
  };
  const conversion = {
    meta: platformMeta(), moveId: T.migrationId, lineage: lineage(),
    conversionAdapter: "trusted_controller_portable_archive_v1", sourceArchiveSha256: "e".repeat(64),
    portableArchiveSha256: "f".repeat(64), portableManifestSha256: T.sha256,
    outputSealing: "owner_agent_home", workloadKeysExposed: false, verified: true,
  };
  const conversionReceipt = {
    meta: platformMeta(), moveId: T.migrationId, sourceArchiveSha256: "e".repeat(64),
    portableArchiveSha256: "f".repeat(64), lineage: lineage(), outcome: "converted", reason: null,
  };
  const imported = (target = mac(), sourceLineage = lineage()) => ({
    meta: platformMeta(), moveId: T.migrationId, lineage: sourceLineage, target,
    importAdapter: "portable_home_import_v1", portableArchiveSha256: "f".repeat(64),
    portableManifestSha256: sourceLineage.manifestSha256,
    outputSealing: target.kind === "cloud" ? "cloud_home_store_controller_workload" : "owner_agent_home",
    credentialMaterialIncluded: false,
  });
  const importReceipt = (target = mac(), sourceLineage = lineage()) => ({
    meta: macMeta(target.kind === "mac" ? target.deviceServiceId : T.computerId),
    moveId: T.migrationId, target, lineage: sourceLineage, portableArchiveSha256: "f".repeat(64),
    portableManifestSha256: sourceLineage.manifestSha256,
    outcome: "imported", reason: null,
  });
  const catalog = (freshness = "fresh", connections = [macConnection], extras = {}) => ({
    profile: PROFILE, ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal,
    deviceServiceId: T.computerId, homeId: T.generationId, homeEpoch: 5,
    catalogRevision: 4, receivedAtPlatform: T.now, freshUntilPlatform: T.now + 60_000,
    freshness, connections, ...extras,
  });
  const projection = (status, reason = null, overrides = {}) => ({
    profile: PROFILE, ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal,
    deviceServiceId: T.computerId, homeId: T.generationId, homeEpoch: 5, activeMoveId: null,
    placementRevision: 11, choiceRevision: 6, catalogRevision: 4, choice: macChoice,
    applicationBoundary: "next_turn_boundary", preferencePersistence: "persisted",
    status, reason, turnDisposition: status === "applied" ? "ready" : "held",
    billingSourceChange: status === "applied" ? "none" : "forbidden",
    appliedAtPlatform: status === "applied" ? T.now : null,
    appliedTurnSequence: status === "applied" ? 13 : null, ...overrides,
  });
  const applicationReport = (overrides = {}) => ({
    meta: macMeta(), applicationId: T.jobId, idempotencyKey: T.installerId,
    fence: fence({ homeEpoch: 5 }), expectedHomeId: T.generationId,
    expectedHomeEpoch: 5, expectedActiveMoveId: null,
    choiceRevision: 6, catalogRevision: 4, storedChoice: macChoice,
    reportedStatus: { status: "applied", appliedAtPlatform: T.now, appliedTurnSequence: 13 },
    ...overrides,
  });
  const currentApplication = {
    ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, deviceServiceId: T.computerId,
    homeId: T.generationId, homeEpoch: 5, activeMoveId: null, choiceRevision: 6,
    catalogRevision: 4, storedChoice: macChoice,
  };

  const fixtures = {
    ...carriedFixtures(previous, previousContract),
    "fixtures/placement.cloud-to-mac.request.json": fixture("home.move.request", baseMoveRequest(cloud(), mac(), 4, 9)),
    "fixtures/placement.cloud-to-mac.commit.json": fixture("home.move.commit", baseMoveCommit(cloud(), mac(), 4, 10, 12)),
    "fixtures/placement.mac-to-cloud.request.json": fixture("home.move.request", baseMoveRequest(mac(), cloud(), 5, 11)),
    "fixtures/placement.mac-to-cloud.commit.json": fixture("home.move.commit", baseMoveCommit(mac(), cloud(), 5, 12, 13)),
    "fixtures/placement.mac-to-mac.request.json": fixture("home.move.request", baseMoveRequest(mac(), mac(T.diskId), 6, 13)),
    "fixtures/placement.mac-to-mac.commit.json": fixture("home.move.commit", baseMoveCommit(mac(), mac(T.diskId), 6, 14, 14)),
    "fixtures/reject-placement.cloud-to-cloud.request.json": fixture("home.move.request", baseMoveRequest(cloud(), cloud(), 4, 9), "reject", "invariant"),

    "fixtures/owner.placement.snapshot.json": fixture("owner.home.snapshot", snapshot),
    "fixtures/owner.placement.snapshot.asleep.json": fixture("owner.home.snapshot", {
      ...snapshot, placement: { ...snapshot.placement, location: mac() },
      currentHomeReachability: { state: "asleep", lastSeenAtPlatform: T.now - 60_000 },
    }),
    "fixtures/owner.placement.snapshot.offline.json": fixture("owner.home.snapshot", {
      ...snapshot, placement: { ...snapshot.placement, location: mac() },
      currentHomeReachability: { state: "offline", lastSeenAtPlatform: T.now - 900_000 },
    }),
    "fixtures/owner.placement.snapshot.move-unavailable.json": fixture("owner.home.snapshot", {
      ...snapshot, moveCapability: { state: "unavailable", reason: "client_update_required" },
    }),
    "fixtures/reject-owner.placement.snapshot.internal-fields.json": fixture("owner.home.snapshot", {
      ...snapshot, placement: { ...snapshot.placement, policyRevision: 2 },
    }, "reject", "unknown_field"),

    "fixtures/owner.move.preflight-request.json": fixture("owner.home.move.preflight-request", preflightRequest),
    "fixtures/reject-owner.move.preflight-request.surface.json": fixture("owner.home.move.preflight-request", {
      ...preflightRequest, meta: ownerMeta("phone", { authenticatedChannel: "desktop" }),
    }, "reject", "invariant"),
    "fixtures/reject-owner.move.preflight-request.client-inventory-revision.json": fixture(
      "owner.home.move.preflight-request",
      { ...preflightRequest, featureInventoryRevision: 7 },
      "reject",
      "unknown_field",
    ),
    "fixtures/reject-owner.move.preflight-request.model-device.json": fixture(
      "owner.home.move.preflight-request",
      { ...preflightRequest, chosenModel: { ...preflightRequest.chosenModel, deviceServiceId: T.diskId,
        destination: `mac:${T.diskId}` } },
      "reject",
      "invariant",
    ),
    "fixtures/reject-owner.move.preflight-request.cloud-catalog.json": fixture(
      "owner.home.move.preflight-request",
      { ...preflightRequest, target: cloud(), chosenModel: cloudChoice, catalogRevision: 5 },
      "reject",
      "invariant",
    ),
    "fixtures/owner.move.preflight.actual-losses.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      featureLosses: ["cloud_browser_session"],
    }))),
    "fixtures/owner.move.preflight.no-losses.json": fixture("owner.home.move.preflight", preflight()),
    "fixtures/owner.move.preflight.blocked-unknown-export.json": fixture("owner.home.move.preflight", preflight(preflightCommon(), "blocked", "unknown_export_class")),
    ...Object.fromEntries(PREFLIGHT_BLOCK_REASONS.map((reason, index) => [
      `fixtures/owner.move.preflight.blocked.${reason}.json`,
      fixture("owner.home.move.preflight", preflight(preflightCommon({ preflightRevision: 10 + index }), "blocked", reason)),
    ])),
    "fixtures/owner.move.preflight.unreachable-forced.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      source: mac(), target: cloud(), chosenModel: cloudChoice, catalogRevision: 0,
      sourceReachability: { state: "offline", lastSeenAtPlatform: T.now - 900_000 },
      lastCheckpointAtPlatform: T.now - 1_800_000,
      checkpointLoss: { state: "disclosed", lossCode: "changes_since_last_checkpoint_lost",
        lastCheckpointAtPlatform: T.now - 1_800_000 },
      featureLosses: sorted(["changes_since_last_checkpoint_lost", "local_browser_sessions_unavailable",
        "local_files_unavailable", "local_tools_unavailable", "model_source_changes_to_atum"]),
    }))),
    "fixtures/owner.move.preflight.mac-to-cloud-losses.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      source: mac(), target: cloud(), chosenModel: cloudChoice, catalogRevision: 0,
      featureLosses: sorted(["local_browser_sessions_unavailable", "local_files_unavailable",
        "local_tools_unavailable", "model_source_changes_to_atum"]),
    }))),
    "fixtures/owner.move.preflight.conversation-overrides.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      conversationOverrideCount: 2, featureLosses: ["conversation_overrides_cleared"],
    }))),
    "fixtures/reject-owner.move.preflight.unknown-loss.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      featureLosses: ["everything_on_cloud"],
    })), "reject", "variant"),
    "fixtures/reject-owner.move.preflight.loss-order.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      featureLosses: ["routine_execution", "cloud_browser_session"],
    })), "reject", "invariant"),
    "fixtures/reject-owner.move.preflight.model-device.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      chosenModel: { ...macChoice, deviceServiceId: T.diskId, destination: `mac:${T.diskId}` },
    })), "reject", "invariant"),
    "fixtures/reject-owner.move.preflight.cloud-catalog.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      source: mac(), target: cloud(), chosenModel: cloudChoice, catalogRevision: 5,
      featureLosses: sorted(["local_browser_sessions_unavailable", "local_files_unavailable",
        "local_tools_unavailable", "model_source_changes_to_atum"]),
    })), "reject", "invariant"),
    "fixtures/reject-owner.move.preflight.same-target.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      source: mac(), target: mac(),
    })), "reject", "invariant"),
    "fixtures/reject-owner.move.preflight.expiry.json": fixture("owner.home.move.preflight", preflight(preflightCommon({
      expiresAtPlatform: T.now,
    })), "reject", "invariant"),

    "fixtures/owner.move.request.phone.json": fixture("owner.home.move.request", ownerRequest()),
    "fixtures/owner.move.request.desktop-back-to-cloud.json": fixture("owner.home.move.request", ownerRequest(preflightCommon({
      source: mac(), target: cloud(), chosenModel: cloudChoice, catalogRevision: 0,
      featureLosses: sorted(["local_browser_sessions_unavailable", "local_files_unavailable",
        "local_tools_unavailable", "model_source_changes_to_atum"]),
    }), { meta: ownerMeta("desktop") })),
    "fixtures/owner.move.request.forced-checkpoint-loss.json": fixture("owner.home.move.request", ownerRequest(preflightCommon({
      source: mac(), target: cloud(), chosenModel: cloudChoice, catalogRevision: 0,
      sourceReachability: { state: "offline", lastSeenAtPlatform: T.now - 900_000 },
      lastCheckpointAtPlatform: T.now - 1_800_000,
      checkpointLoss: { state: "disclosed", lossCode: "changes_since_last_checkpoint_lost",
        lastCheckpointAtPlatform: T.now - 1_800_000 },
      featureLosses: sorted(["changes_since_last_checkpoint_lost", "model_source_changes_to_atum"]),
    }), { acceptCheckpointLoss: true })),
    "fixtures/owner.move.request.unreachable-no-force.json": fixture("owner.home.move.request", ownerRequest(preflightCommon({
      source: mac(), target: cloud(), chosenModel: cloudChoice, catalogRevision: 0,
      sourceReachability: { state: "offline", lastSeenAtPlatform: T.now - 900_000 },
      lastCheckpointAtPlatform: T.now - 1_800_000,
      checkpointLoss: { state: "disclosed", lossCode: "changes_since_last_checkpoint_lost",
        lastCheckpointAtPlatform: T.now - 1_800_000 },
      featureLosses: sorted(["changes_since_last_checkpoint_lost", "model_source_changes_to_atum"]),
    }), { acceptCheckpointLoss: false })),
    "fixtures/reject-owner.move.request.surface.json": fixture("owner.home.move.request", {
      ...ownerRequest(), meta: ownerMeta("phone", { authenticatedChannel: "desktop" }),
    }, "reject", "invariant"),
    "fixtures/reject-owner.move.request.conversation-mode.json": fixture("owner.home.move.request", {
      ...ownerRequest(), conversationId: "!room:atum.example",
    }, "reject", "variant"),
    "fixtures/reject-owner.move.request.loss-order.json": fixture("owner.home.move.request", {
      ...ownerRequest(), acceptedPreflight: {
        ...ownerRequest().acceptedPreflight,
        featureLosses: ["routine_execution", "cloud_browser_session"],
      },
    }, "reject", "invariant"),
    "fixtures/reject-owner.move.request.model-device.json": fixture("owner.home.move.request", {
      ...ownerRequest(), acceptedPreflight: {
        ...ownerRequest().acceptedPreflight,
        chosenModel: { ...macChoice, deviceServiceId: T.diskId, destination: `mac:${T.diskId}` },
      },
    }, "reject", "invariant"),
    "fixtures/reject-owner.move.request.forced-unbound.json": fixture("owner.home.move.request", {
      ...ownerRequest(), acceptCheckpointLoss: true,
    }, "reject", "variant"),
    "fixtures/reject-owner.move.request.cloud-catalog.json": fixture("owner.home.move.request", {
      ...ownerRequest(preflightCommon({
        source: mac(), target: cloud(), chosenModel: cloudChoice, catalogRevision: 5,
        featureLosses: sorted(["local_browser_sessions_unavailable", "local_files_unavailable",
          "local_tools_unavailable", "model_source_changes_to_atum"]),
      })),
    }, "reject", "invariant"),
    "fixtures/owner.move.cancel.json": fixture("owner.home.move.cancel", {
      meta: ownerMeta(), cancelId: T.jobId, idempotencyKey: T.commandId, agentPrincipal: T.agentPrincipal,
      moveId: T.migrationId, expectedHomeEpoch: 4, expectedActiveMoveId: T.migrationId,
    }),
    "fixtures/reject-owner.move.cancel.surface.json": fixture("owner.home.move.cancel", {
      meta: ownerMeta("desktop", { authenticatedChannel: "phone" }), cancelId: T.jobId,
      idempotencyKey: T.commandId, agentPrincipal: T.agentPrincipal, moveId: T.migrationId,
      expectedHomeEpoch: 4, expectedActiveMoveId: T.migrationId,
    }, "reject", "invariant"),

    ...Object.fromEntries(OWNER_REFUSAL_REASONS.map((reason, index) => [
      `fixtures/owner.move.refusal.${reason}.json`,
      fixture("owner.home.move.refusal", {
        meta: platformMeta({ sequence: 30 + index }), operation: reason === "committed_epoch_preserved" ? "cancel" : "request",
        requestId: T.requestId, moveId: T.migrationId, outcome: "refused", reason,
        currentHomeEpoch: 5, currentActiveMoveId: reason === "committed_epoch_preserved" ? null : T.migrationId,
      }),
    ])),
    "fixtures/reject-owner.move.refusal.open-reason.json": fixture("owner.home.move.refusal", {
      meta: platformMeta(), operation: "request", requestId: T.requestId, moveId: T.migrationId,
      outcome: "refused", reason: "unknown", currentHomeEpoch: 4, currentActiveMoveId: null,
    }, "reject", "enum"),

    "fixtures/owner.model-choice.write.mac.json": fixture("owner.home.model-choice.write", {
      meta: ownerMeta(), idempotencyKey: T.installerId, agentPrincipal: T.agentPrincipal,
      currentHome: mac(), expectedHomeId: T.generationId, expectedHomeEpoch: 5,
      expectedActiveMoveId: null, expectedChoiceRevision: 6, choice: macChoice,
    }),
    "fixtures/owner.model-choice.write.cloud.json": fixture("owner.home.model-choice.write", {
      meta: ownerMeta("desktop"), idempotencyKey: T.installerId, agentPrincipal: T.agentPrincipal,
      currentHome: cloud(), expectedHomeId: T.generationId, expectedHomeEpoch: 6,
      expectedActiveMoveId: null, expectedChoiceRevision: 7, choice: cloudChoice,
    }),
    "fixtures/owner.model-choice.receipt.json": fixture("owner.home.model-choice.receipt", {
      meta: platformMeta(), requestId: T.requestId, idempotencyKey: T.installerId,
      choiceRevision: 7, choice: macChoice, outcome: "applied", applicationBoundary: "next_turn_boundary",
    }),
    "fixtures/owner.model-choice.receipt.replay.json": fixture("owner.home.model-choice.receipt", {
      meta: platformMeta({ sequence: 51 }), requestId: T.requestId, idempotencyKey: T.installerId,
      choiceRevision: 7, choice: macChoice, outcome: "replay", applicationBoundary: "next_turn_boundary",
    }),
    ...Object.fromEntries(["stale_home", "active_move_changed", "stale_choice_revision", "catalog_stale",
      "connection_unavailable", "model_unavailable", "idempotency_conflict", "destination_not_current",
      "surface_mismatch"].map((reason, index) => [
      `fixtures/owner.model-choice.refusal.${reason}.json`,
      fixture("owner.home.model-choice.refusal", {
        meta: platformMeta({ sequence: 130 + index }), requestId: T.requestId,
        idempotencyKey: T.installerId, outcome: "refused", reason, currentHome: mac(),
        currentHomeEpoch: 5, currentActiveMoveId: null, currentChoiceRevision: 6,
      }),
    ])),
    "fixtures/reject-owner.model-choice.write.surface.json": fixture("owner.home.model-choice.write", {
      meta: ownerMeta("phone", { authenticatedChannel: "desktop" }), idempotencyKey: T.installerId,
      agentPrincipal: T.agentPrincipal, currentHome: mac(), expectedHomeId: T.generationId,
      expectedHomeEpoch: 5, expectedActiveMoveId: null, expectedChoiceRevision: 6, choice: macChoice,
    }, "reject", "invariant"),
    "fixtures/reject-owner.model-choice.write.device.json": fixture("owner.home.model-choice.write", {
      meta: ownerMeta(), idempotencyKey: T.installerId, agentPrincipal: T.agentPrincipal,
      currentHome: mac(), expectedHomeId: T.generationId, expectedHomeEpoch: 5,
      expectedActiveMoveId: null, expectedChoiceRevision: 6,
      choice: { ...macChoice, deviceServiceId: T.diskId, destination: `mac:${T.diskId}` },
    }, "reject", "invariant"),
    "fixtures/reject-owner.model-choice.write.cloud-connection.json": fixture("owner.home.model-choice.write", {
      meta: ownerMeta(), idempotencyKey: T.installerId, agentPrincipal: T.agentPrincipal,
      currentHome: cloud(), expectedHomeId: T.generationId, expectedHomeEpoch: 6,
      expectedActiveMoveId: null, expectedChoiceRevision: 7,
      choice: { ...cloudChoice, connectionRef: opaqueConnection("wrongmanaged000001") },
    }, "reject", "variant"),

    "fixtures/owner.move.progress.finishing.json": fixture("owner.home.move.progress", progress("finishing_current_work", 1, {
      baseMoveStatus: "draining", reason: null, authoritativeHome: cloud(),
    })),
    "fixtures/owner.move.progress.moving.json": fixture("owner.home.move.progress", progress("moving", 2, {
      baseMoveStatus: "ready_to_commit", reason: null, authoritativeHome: cloud(),
    })),
    "fixtures/owner.move.progress.waiting.json": fixture("owner.home.move.progress", progress("waiting_for_destination", 3, {
      baseMoveStatus: "committed", reason: "destination_not_serving", authoritativeHome: mac(),
    })),
    "fixtures/owner.move.progress.reconciling.json": fixture("owner.home.move.progress", progress("reconciling", 4, {
      baseMoveStatus: "committed", reason: "effect_unknown", authoritativeHome: mac(),
    })),
    "fixtures/owner.move.progress.ready.json": fixture("owner.home.move.progress", progress("ready", 5, {
      baseMoveStatus: "committed", reason: null, authoritativeHome: mac(), servingSigner: "mac_executor",
      modelApplication: "pending_next_turn", conversationOverridesCleared: true,
    })),
    "fixtures/owner.move.progress.ready-cloud.json": fixture("owner.home.move.progress", {
      ...progress("ready", 5, { baseMoveStatus: "committed", reason: null, authoritativeHome: cloud(),
        servingSigner: "cloud_workload", modelApplication: "applied", conversationOverridesCleared: true }),
      source: mac(), target: cloud(),
    }),
    "fixtures/owner.move.progress.failed.json": fixture("owner.home.move.progress", progress("failed", 2, {
      baseMoveStatus: "aborted", reason: "source_unreachable", currentAuthoritativeHome: cloud(), oldHomeResumed: true,
    })),
    "fixtures/owner.move.progress.unreachable-no-force.json": fixture("owner.home.move.progress", {
      ...progress("failed", 2, { baseMoveStatus: "aborted", reason: "source_unreachable",
        currentAuthoritativeHome: mac(), oldHomeResumed: true }),
      source: mac(), target: cloud(),
    }),
    "fixtures/owner.move.progress.superseded.json": fixture("owner.home.move.progress", progress("failed", 2, {
      baseMoveStatus: "superseded", reason: "superseded", currentAuthoritativeHome: cloud(), oldHomeResumed: true,
    })),
    "fixtures/owner.move.progress.sleep-budget.json": fixture("owner.home.move.progress", progress("failed", 2, {
      baseMoveStatus: "aborted", reason: "sleep_budget_elapsed", currentAuthoritativeHome: cloud(), oldHomeResumed: true,
    })),
    ...Object.fromEntries(MOVE_FAILURE_REASONS.map((reason, index) => [
      `fixtures/owner.move.progress.failed.${reason}.json`,
      fixture("owner.home.move.progress", progress("failed", 20 + index, {
        baseMoveStatus: reason === "superseded" ? "superseded"
          : reason === "destination_unreachable" ? "committed" : "aborted",
        reason, currentAuthoritativeHome: reason === "destination_unreachable" ? mac() : cloud(),
        oldHomeResumed: reason !== "destination_unreachable",
      })),
    ])),
    "fixtures/owner.move-progress.sequence.json": machineFixture("owner_move_progress", { steps: [
      { from: "finishing_current_work", to: "moving", event: "source_quiesced" },
      { from: "moving", to: "waiting_for_destination", event: "cas_committed" },
      { from: "waiting_for_destination", to: "ready", event: "destination_ready" },
    ] }),
    "fixtures/move-v24.forced-unreachable.sequence.json": machineFixture("move_v24", { steps: [
      { from: "idle", to: "requested", event: "request" },
      { from: "requested", to: "draining", event: "drain" },
      { from: "draining", to: "ready_to_commit", event: "source_unreachable_forced" },
      { from: "ready_to_commit", to: "committed", event: "cas_commit" },
    ] }),
    "fixtures/reject-move-v24.unaccepted-unreachable-commit.sequence.json": machineFixture("move_v24", { steps: [
      { from: "idle", to: "requested", event: "request" },
      { from: "requested", to: "draining", event: "drain" },
      { from: "draining", to: "committed", event: "source_unreachable_unaccepted" },
    ] }, "reject", "transition"),
    "fixtures/owner.move-progress.forced-unreachable.sequence.json": machineFixture("owner_move_progress", { steps: [
      { from: "finishing_current_work", to: "moving", event: "source_unreachable_forced" },
      { from: "moving", to: "waiting_for_destination", event: "cas_committed" },
      { from: "waiting_for_destination", to: "ready", event: "destination_ready" },
    ] }),
    "fixtures/owner.move-progress.reconcile.sequence.json": machineFixture("owner_move_progress", { steps: [
      { from: "finishing_current_work", to: "reconciling", event: "effect_unknown" },
      { from: "reconciling", to: "waiting_for_destination", event: "reconciled_committed" },
      { from: "waiting_for_destination", to: "ready", event: "destination_ready" },
    ] }),
    "fixtures/reject-owner.move-progress-skip.sequence.json": machineFixture("owner_move_progress", { steps: [
      { from: "finishing_current_work", to: "ready", event: "destination_ready" },
    ] }, "reject", "transition"),
    "fixtures/reject-owner.move.progress.open-reason.json": fixture("owner.home.move.progress", progress("failed", 9, {
      baseMoveStatus: "aborted", reason: "something_went_wrong", currentAuthoritativeHome: cloud(), oldHomeResumed: true,
    }), "reject", "variant"),
    "fixtures/reject-owner.move.progress.superseded-aborted.json": fixture("owner.home.move.progress", progress("failed", 9, {
      baseMoveStatus: "aborted", reason: "superseded", currentAuthoritativeHome: cloud(), oldHomeResumed: true,
    }), "reject", "variant"),
    "fixtures/reject-owner.move.progress.resumed-target.json": fixture("owner.home.move.progress", progress("failed", 9, {
      baseMoveStatus: "aborted", reason: "owner_cancelled", currentAuthoritativeHome: mac(), oldHomeResumed: true,
    }), "reject", "invariant"),
    "fixtures/reject-owner.move.progress.not-resumed-source.json": fixture("owner.home.move.progress", progress("failed", 9, {
      baseMoveStatus: "aborted", reason: "owner_cancelled", currentAuthoritativeHome: cloud(), oldHomeResumed: false,
    }), "reject", "invariant"),
    "fixtures/reject-owner.move.progress.cancelled-superseded.json": fixture("owner.home.move.progress", progress("failed", 9, {
      baseMoveStatus: "superseded", reason: "owner_cancelled", currentAuthoritativeHome: cloud(), oldHomeResumed: true,
    }), "reject", "variant"),
    "fixtures/reject-owner.move.progress.unrelated-authority.json": fixture("owner.home.move.progress", progress("failed", 9, {
      baseMoveStatus: "aborted", reason: "owner_cancelled", currentAuthoritativeHome: mac(T.diskId), oldHomeResumed: true,
    }), "reject", "invariant"),
    "fixtures/reject-owner.move.progress.finishing-target.json": fixture("owner.home.move.progress", progress("finishing_current_work", 9, {
      baseMoveStatus: "draining", reason: null, authoritativeHome: mac(),
    }), "reject", "invariant"),
    "fixtures/reject-owner.move.progress.moving-target.json": fixture("owner.home.move.progress", progress("moving", 9, {
      baseMoveStatus: "ready_to_commit", reason: null, authoritativeHome: mac(),
    }), "reject", "invariant"),
    "fixtures/reject-owner.move.progress.source-target-same.json": fixture("owner.home.move.progress", {
      ...progress("finishing_current_work", 9, {
        baseMoveStatus: "draining", reason: null, authoritativeHome: cloud(),
      }), target: cloud(),
    }, "reject", "invariant"),
    "fixtures/reject-owner.move.progress.waiting-source.json": fixture("owner.home.move.progress", progress("waiting_for_destination", 9, {
      baseMoveStatus: "committed", reason: "destination_not_serving", authoritativeHome: cloud(),
    }), "reject", "invariant"),
    "fixtures/reject-owner.move.progress.ready-cloud-mac-signer.json": fixture("owner.home.move.progress", {
      ...progress("ready", 9, { baseMoveStatus: "committed", reason: null, authoritativeHome: cloud(),
        servingSigner: "mac_executor", modelApplication: "applied", conversationOverridesCleared: true }),
      source: mac(), target: cloud(),
    }, "reject", "variant"),
    "fixtures/reject-owner.move.progress.ready-mac-cloud-signer.json": fixture("owner.home.move.progress", progress("ready", 9, {
      baseMoveStatus: "committed", reason: null, authoritativeHome: mac(),
      servingSigner: "cloud_workload", modelApplication: "applied", conversationOverridesCleared: true,
    }), "reject", "variant"),
    "fixtures/reject-owner.move.progress.ready-other-mac.json": fixture("owner.home.move.progress", progress("ready", 9, {
      baseMoveStatus: "committed", reason: null, authoritativeHome: mac(T.diskId),
      servingSigner: "mac_executor", modelApplication: "applied", conversationOverridesCleared: true,
    }), "reject", "invariant"),

    "fixtures/cloud.archive.export.json": fixture("home.cloud-archive.export", exportMessage),
    "fixtures/cloud.archive.export-receipt.json": fixture("home.cloud-archive.export-receipt", exportReceipt),
    ...Object.fromEntries(["stale_home", "active_move_changed", "source_archive_unavailable", "idempotency_conflict"].map((reason, index) => [
      `fixtures/cloud.archive.export-receipt.refused.${reason}.json`,
      fixture("home.cloud-archive.export-receipt", {
        ...exportReceipt, meta: platformMeta({ sequence: 70 + index }), outcome: "refused", reason,
      }),
    ])),
    "fixtures/controller.archive.convert.json": fixture("home.archive.convert", conversion),
    "fixtures/controller.archive.convert-receipt.json": fixture("home.archive.convert-receipt", conversionReceipt),
    ...Object.fromEntries(["lineage_mismatch", "integrity_check_failed", "idempotency_conflict"].map((reason, index) => [
      `fixtures/controller.archive.convert-receipt.refused.${reason}.json`,
      fixture("home.archive.convert-receipt", {
        ...conversionReceipt, meta: platformMeta({ sequence: 80 + index }),
        portableArchiveSha256: null, outcome: "refused", reason,
      }),
    ])),
    "fixtures/portable.archive.import.mac.json": fixture("home.archive.import", imported()),
    "fixtures/portable.archive.import.cloud.json": fixture("home.archive.import", imported(cloud(), lineage(mac(), {
      homeEpoch: 5, placementRevision: 12, generation: 13, parentGeneration: 12,
    }))),
    "fixtures/portable.archive.import-receipt.mac.json": fixture("home.archive.import-receipt", importReceipt()),
    "fixtures/portable.archive.import-receipt.cloud.json": fixture("home.archive.import-receipt", {
      ...importReceipt(cloud(), lineage(mac(), {
        homeEpoch: 5, placementRevision: 12, generation: 13, parentGeneration: 12,
      })),
      meta: { ...workloadMeta(), deviceServiceId: T.computerId },
    }),
    ...Object.fromEntries(["stale_home", "active_move_changed", "integrity_check_failed", "idempotency_conflict"].map((reason, index) => [
      `fixtures/portable.archive.import-receipt.refused.${reason}.json`,
      fixture("home.archive.import-receipt", {
        ...importReceipt(), meta: macMeta(T.computerId, { sequence: 90 + index }), outcome: "refused", reason,
      }),
    ])),
    "fixtures/reject-cloud.archive.export.workload-key.json": fixture("home.cloud-archive.export", {
      ...exportMessage, workloadKey: "forbidden",
    }, "reject", "forbidden_field"),
    "fixtures/reject-controller.archive.convert.mac-source.json": fixture("home.archive.convert", {
      ...conversion, lineage: lineage(mac()),
    }, "reject", "const"),
    "fixtures/reject-controller.archive.convert.manifest.json": fixture("home.archive.convert", {
      ...conversion, portableManifestSha256: "e".repeat(64),
    }, "reject", "invariant"),
    "fixtures/reject-portable.archive.import.manifest.json": fixture("home.archive.import", {
      ...imported(), portableManifestSha256: "e".repeat(64),
    }, "reject", "invariant"),
    "fixtures/archive.pipeline.json": fixture("case.archive-pipeline-v24", {
      direction: "cloud_to_mac", export: exportMessage, exportReceipt, conversion, conversionReceipt,
      import: imported(), importReceipt: importReceipt(),
      commit: { moveId: T.migrationId, source: cloud(), target: mac(), selectedGeneration: 12,
        expectedPlacementRevision: 10, nextPlacementRevision: 11 },
      ordering: ["source_checkpoint", "cloud_export", "controller_conversion", "target_import",
        "target_receipt", "move_commit"],
      expect: { outcome: "accepted", reason: "lineage_equalities_hold" },
    }),
    "fixtures/archive.pipeline.generation-mismatch.json": fixture("case.archive-pipeline-v24", {
      direction: "cloud_to_mac", export: exportMessage, exportReceipt, conversion, conversionReceipt,
      import: imported(), importReceipt: importReceipt(),
      commit: { moveId: T.migrationId, source: cloud(), target: mac(), selectedGeneration: 13,
        expectedPlacementRevision: 10, nextPlacementRevision: 11 },
      ordering: ["source_checkpoint", "cloud_export", "controller_conversion", "target_import",
        "target_receipt", "move_commit"],
      expect: { outcome: "refused", reason: "generation_mismatch" },
    }, "reject", "invariant"),
    "fixtures/archive.pipeline.reverse-mac-cloud.json": fixture("case.archive-pipeline-v24", {
      direction: "mac_to_cloud",
      import: imported(cloud(), lineage(mac(), {
        homeEpoch: 5, placementRevision: 12, generation: 13, parentGeneration: 12,
      })),
      importReceipt: {
        ...importReceipt(cloud(), lineage(mac(), {
          homeEpoch: 5, placementRevision: 12, generation: 13, parentGeneration: 12,
        })), meta: { ...workloadMeta(), deviceServiceId: T.computerId },
      },
      commit: { moveId: T.migrationId, source: mac(), target: cloud(), selectedGeneration: 13,
        expectedPlacementRevision: 12, nextPlacementRevision: 13 },
      ordering: ["source_checkpoint", "platform_import", "cloud_receipt", "move_commit"],
      expect: { outcome: "accepted", reason: "lineage_equalities_hold" },
    }),
    ...Object.fromEntries([
      ["conversion-home-epoch", { conversion: { ...conversion, lineage: { ...conversion.lineage, homeEpoch: 99 } } }],
      ["import-placement-revision", { import: { ...imported(), lineage: { ...imported().lineage, placementRevision: 99 } } }],
      ["import-agent", { import: { ...imported(), lineage: { ...imported().lineage, agentPrincipal: T.sessionId } } }],
      ["import-manifest", { import: { ...imported(), portableManifestSha256: "a".repeat(64),
        lineage: { ...imported().lineage, manifestSha256: "a".repeat(64) } } }],
      ["export-receipt-generation", { exportReceipt: { ...exportReceipt,
        lineage: { ...exportReceipt.lineage, generation: 99 } } }],
      ["conversion-receipt-lineage", { conversionReceipt: { ...conversionReceipt,
        lineage: { ...conversionReceipt.lineage, homeEpoch: 99 } } }],
      ["import-receipt-lineage", { importReceipt: { ...importReceipt(),
        lineage: { ...importReceipt().lineage, agentPrincipal: T.sessionId } } }],
    ].map(([name, mutation]) => [
      `fixtures/archive.pipeline.reject-${name}.json`,
      fixture("case.archive-pipeline-v24", {
        direction: "cloud_to_mac", export: exportMessage, exportReceipt, conversion, conversionReceipt,
        import: imported(), importReceipt: importReceipt(),
        commit: { moveId: T.migrationId, source: cloud(), target: mac(), selectedGeneration: 12,
          expectedPlacementRevision: 10, nextPlacementRevision: 11 },
        ordering: ["source_checkpoint", "cloud_export", "controller_conversion", "target_import",
          "target_receipt", "move_commit"],
        ...mutation, expect: { outcome: "refused", reason: "lineage_mismatch" },
      }, "reject", "invariant"),
    ])),
    "fixtures/archive.pipeline.reject-target.json": fixture("case.archive-pipeline-v24", {
      direction: "cloud_to_mac", export: exportMessage, exportReceipt, conversion, conversionReceipt,
      import: { ...imported(), target: mac(T.diskId) },
      importReceipt: { ...importReceipt(), target: mac(T.diskId), meta: macMeta(T.diskId) },
      commit: { moveId: T.migrationId, source: cloud(), target: mac(), selectedGeneration: 12,
        expectedPlacementRevision: 10, nextPlacementRevision: 11 },
      ordering: ["source_checkpoint", "cloud_export", "controller_conversion", "target_import",
        "target_receipt", "move_commit"],
      expect: { outcome: "refused", reason: "target_mismatch" },
    }, "reject", "invariant"),
    "fixtures/reject-archive.pipeline.missing-import-receipt.json": fixture("case.archive-pipeline-v24", {
      direction: "cloud_to_mac", export: exportMessage, exportReceipt, conversion, conversionReceipt,
      import: imported(),
      commit: { moveId: T.migrationId, source: cloud(), target: mac(), selectedGeneration: 12,
        expectedPlacementRevision: 10, nextPlacementRevision: 11 },
      ordering: ["source_checkpoint", "cloud_export", "controller_conversion", "target_import",
        "target_receipt", "move_commit"],
      expect: { outcome: "accepted", reason: "lineage_equalities_hold" },
    }, "reject", "variant"),
    "fixtures/reject-archive.pipeline.reverse-order.json": fixture("case.archive-pipeline-v24", {
      direction: "mac_to_cloud",
      import: imported(cloud(), lineage(mac(), {
        homeEpoch: 5, placementRevision: 12, generation: 13, parentGeneration: 12,
      })),
      importReceipt: {
        ...importReceipt(cloud(), lineage(mac(), {
          homeEpoch: 5, placementRevision: 12, generation: 13, parentGeneration: 12,
        })), meta: { ...workloadMeta(), deviceServiceId: T.computerId },
      },
      commit: { moveId: T.migrationId, source: mac(), target: cloud(), selectedGeneration: 13,
        expectedPlacementRevision: 12, nextPlacementRevision: 13 },
      ordering: ["source_checkpoint", "cloud_receipt", "platform_import", "move_commit"],
      expect: { outcome: "accepted", reason: "lineage_equalities_hold" },
    }, "reject", "variant"),

    "fixtures/mac.connection-catalog.ingest.json": fixture("home.connection-catalog.ingest", {
      meta: macMeta(), publishId: T.jobId, idempotencyKey: T.installerId,
      deviceServiceId: T.computerId,
      ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId, homeEpoch: 5,
      activeMoveId: null, clientCatalogRevision: 3, generatedAtPlatformEstimate: T.now,
      freshUntilPlatform: T.now + 60_000, contentSha256: T.sha256, connections: [macConnection],
    }),
    "fixtures/mac.connection-catalog.receipt.json": fixture("home.connection-catalog.receipt", {
      meta: platformMeta(), publishId: T.jobId, deviceServiceId: T.computerId, catalogRevision: 4,
      previousCatalogRevision: 3, contentSha256: T.sha256, contentChanged: true,
      receivedAtPlatform: T.now, effectiveGeneratedAtPlatform: T.now,
      effectiveFreshUntilPlatform: T.now + 60_000, outcome: "accepted", reason: null,
    }),
    "fixtures/mac.connection-catalog.receipt.replay.json": fixture("home.connection-catalog.receipt", {
      meta: platformMeta({ sequence: 101 }), publishId: T.jobId, deviceServiceId: T.computerId,
      previousCatalogRevision: 4, catalogRevision: 4, contentSha256: T.sha256, contentChanged: false,
      receivedAtPlatform: T.now, effectiveGeneratedAtPlatform: T.now,
      effectiveFreshUntilPlatform: T.now + 60_000, outcome: "replay", reason: null,
    }),
    "fixtures/mac.connection-catalog.receipt.move-republish.json": fixture("home.connection-catalog.receipt", {
      meta: platformMeta({ sequence: 102 }), publishId: T.jobId, deviceServiceId: T.computerId,
      previousCatalogRevision: 4, catalogRevision: 4, contentSha256: T.sha256, contentChanged: false,
      receivedAtPlatform: T.now + 1_000, effectiveGeneratedAtPlatform: T.now + 1_000,
      effectiveFreshUntilPlatform: T.now + 61_000, outcome: "accepted", reason: null,
    }),
    "fixtures/mac.connection-catalog.ingest.move-republish.json": fixture("home.connection-catalog.ingest", {
      meta: macMeta(), publishId: T.jobId, idempotencyKey: T.installerId, deviceServiceId: T.computerId,
      ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId, homeEpoch: 5,
      activeMoveId: T.migrationId, clientCatalogRevision: 3, contentSha256: T.sha256,
      generatedAtPlatformEstimate: T.now + 1_000, freshUntilPlatform: T.now + 61_000,
      connections: [macConnection],
    }),
    "fixtures/catalog.move-republish.commit.json": fixture("case.catalog-move-republish-v24", {
      ingest: {
        meta: macMeta(), publishId: T.jobId, idempotencyKey: T.installerId, deviceServiceId: T.computerId,
        ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId, homeEpoch: 5,
        activeMoveId: T.migrationId, clientCatalogRevision: 3, contentSha256: T.sha256,
        generatedAtPlatformEstimate: T.now + 1_000, freshUntilPlatform: T.now + 61_000,
        connections: [macConnection],
      },
      receipt: {
        meta: platformMeta({ sequence: 102 }), publishId: T.jobId, deviceServiceId: T.computerId,
        previousCatalogRevision: 4, catalogRevision: 4, contentSha256: T.sha256, contentChanged: false,
        receivedAtPlatform: T.now + 1_000, effectiveGeneratedAtPlatform: T.now + 1_000,
        effectiveFreshUntilPlatform: T.now + 61_000, outcome: "accepted", reason: null,
      },
      chosenConnectionRef: opaqueConnection(), chosenModel: "gpt-5.6-luna",
      expect: { outcome: "commit_allowed", reason: "catalog_content_unchanged" },
    }),
    "fixtures/reject-catalog.move-republish.content.json": fixture("case.catalog-move-republish-v24", {
      ingest: {
        meta: macMeta(), publishId: T.jobId, idempotencyKey: T.installerId, deviceServiceId: T.computerId,
        ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId, homeEpoch: 5,
        activeMoveId: T.migrationId, clientCatalogRevision: 3, contentSha256: T.sha256,
        generatedAtPlatformEstimate: T.now + 1_000, freshUntilPlatform: T.now + 61_000,
        connections: [macConnection],
      },
      receipt: {
        meta: platformMeta({ sequence: 102 }), publishId: T.jobId, deviceServiceId: T.computerId,
        previousCatalogRevision: 4, catalogRevision: 4, contentSha256: "e".repeat(64), contentChanged: false,
        receivedAtPlatform: T.now + 1_000, effectiveGeneratedAtPlatform: T.now + 1_000,
        effectiveFreshUntilPlatform: T.now + 61_000, outcome: "accepted", reason: null,
      },
      chosenConnectionRef: opaqueConnection(), chosenModel: "gpt-5.6-luna",
      expect: { outcome: "commit_allowed", reason: "catalog_content_unchanged" },
    }, "reject", "invariant"),
    ...Object.fromEntries(["stale_home", "active_move_changed", "stale_catalog_revision", "idempotency_conflict"].map((reason, index) => [
      `fixtures/mac.connection-catalog.receipt.refused.${reason}.json`,
      fixture("home.connection-catalog.receipt", {
        meta: platformMeta({ sequence: 110 + index }), publishId: T.jobId, deviceServiceId: T.computerId,
        previousCatalogRevision: 4, catalogRevision: 4, contentSha256: T.sha256, contentChanged: false,
        receivedAtPlatform: T.now, effectiveGeneratedAtPlatform: T.now,
        effectiveFreshUntilPlatform: T.now + 60_000, outcome: "refused", reason,
      }),
    ])),
    "fixtures/reject-mac.connection-catalog.receipt.same-content-bump.json": fixture("home.connection-catalog.receipt", {
      meta: platformMeta(), publishId: T.jobId, deviceServiceId: T.computerId,
      previousCatalogRevision: 4, catalogRevision: 5, contentSha256: T.sha256, contentChanged: false,
      receivedAtPlatform: T.now, effectiveGeneratedAtPlatform: T.now,
      effectiveFreshUntilPlatform: T.now + 60_000, outcome: "accepted", reason: null,
    }, "reject", "invariant"),
    "fixtures/reject-mac.connection-catalog.receipt.changed-no-bump.json": fixture("home.connection-catalog.receipt", {
      meta: platformMeta(), publishId: T.jobId, deviceServiceId: T.computerId,
      previousCatalogRevision: 4, catalogRevision: 4, contentSha256: "e".repeat(64), contentChanged: true,
      receivedAtPlatform: T.now, effectiveGeneratedAtPlatform: T.now,
      effectiveFreshUntilPlatform: T.now + 60_000, outcome: "accepted", reason: null,
    }, "reject", "invariant"),
    "fixtures/reject-mac.connection-catalog.receipt.generated-skew.json": fixture("home.connection-catalog.receipt", {
      meta: platformMeta(), publishId: T.jobId, deviceServiceId: T.computerId,
      previousCatalogRevision: 4, catalogRevision: 4, contentSha256: T.sha256, contentChanged: false,
      receivedAtPlatform: T.now, effectiveGeneratedAtPlatform: T.now + CATALOG_CLOCK_SKEW_MS + 1,
      effectiveFreshUntilPlatform: T.now + 60_000, outcome: "accepted", reason: null,
    }, "reject", "invariant"),
    "fixtures/reject-mac.connection-catalog.receipt.generated-past-skew.json": fixture("home.connection-catalog.receipt", {
      meta: platformMeta(), publishId: T.jobId, deviceServiceId: T.computerId,
      previousCatalogRevision: 4, catalogRevision: 4, contentSha256: T.sha256, contentChanged: false,
      receivedAtPlatform: T.now, effectiveGeneratedAtPlatform: T.now - CATALOG_CLOCK_SKEW_MS - 1,
      effectiveFreshUntilPlatform: T.now + 60_000, outcome: "accepted", reason: null,
    }, "reject", "invariant"),
    "fixtures/reject-mac.connection-catalog.receipt.freshness-clamp.json": fixture("home.connection-catalog.receipt", {
      meta: platformMeta(), publishId: T.jobId, deviceServiceId: T.computerId,
      previousCatalogRevision: 4, catalogRevision: 4, contentSha256: T.sha256, contentChanged: false,
      receivedAtPlatform: T.now, effectiveGeneratedAtPlatform: T.now,
      effectiveFreshUntilPlatform: T.now + CATALOG_FRESHNESS_MAX_MS + 1, outcome: "accepted", reason: null,
    }, "reject", "invariant"),
    "fixtures/mac.connection-catalog.fresh.json": fixture("home.connection-catalog", catalog()),
    "fixtures/mac.connection-catalog.stale.json": fixture("home.connection-catalog", catalog("stale", [macConnection], {
      freshUntilPlatform: T.now,
    })),
    "fixtures/mac.connection-catalog.needs-attention.json": fixture("home.connection-catalog", catalog("fresh", [{
      ...macConnection, state: "needs_attention",
    }])),
    "fixtures/mac.connection-catalog.own-key.json": fixture("home.connection-catalog", catalog("fresh", [{
      connectionRef: opaqueConnection("ownopenai00000001"), source: "own_key:openai", providerLabel: "OpenAI API",
      state: "available", models: [{ model: "gpt-5.6-luna", modelLabel: "GPT-5.6 Luna",
        efforts: ["low", "medium", "high", "max"], defaultEffort: "medium" }],
    }])),
    "fixtures/mac.connection-catalog.two-plan-connections.json": fixture("home.connection-catalog", catalog("fresh", [
      macConnection, { ...macConnection, connectionRef: opaqueConnection("codexplan00000002") },
    ])),
    "fixtures/mac.connection-catalog.unavailable.json": fixture("home.connection-catalog", catalog("unavailable", [], {
      freshUntilPlatform: T.now, reason: "home_offline",
    })),
    "fixtures/reject-mac.connection-catalog.account-label.json": fixture("home.connection-catalog", catalog("fresh", [{
      ...macConnection, providerLabel: "ChatGPT (jane@example.com)",
    }]), "reject", "variant"),
    "fixtures/reject-mac.connection-catalog.account-ref.json": fixture("home.connection-catalog", catalog("fresh", [{
      ...macConnection, connectionRef: "acct_1234567890abcdef",
    }]), "reject", "variant"),

    "fixtures/model-choice.projection.pending-offline.json": fixture("home.model-choice.projection", projection("pending", "waiting_for_home")),
    "fixtures/model-choice.projection.pending-turn.json": fixture("home.model-choice.projection", projection("pending", "turn_in_progress")),
    "fixtures/model-choice.projection.pending-catalog.json": fixture("home.model-choice.projection", projection("pending", "catalog_refresh_required")),
    "fixtures/model-choice.projection.applied.json": fixture("home.model-choice.projection", projection("applied")),
    ...Object.fromEntries(MAC_APPLICATION_UNAVAILABLE_REASONS.map((reason, index) => [
      `fixtures/model-choice.projection.unavailable.${reason}.json`,
      fixture("home.model-choice.projection", projection("unavailable", reason, { choiceRevision: 10 + index })),
    ])),
    "fixtures/model-choice.projection.unavailable.json": fixture("home.model-choice.projection", projection("unavailable", "model_unavailable")),
    "fixtures/reject-model-choice.projection.paid-fallback.json": fixture("home.model-choice.projection", {
      ...projection("unavailable", "sign_in_expired"), billingSourceChange: "atum",
    }, "reject", "variant"),
    "fixtures/reject-model-choice.projection.mid-turn.json": fixture("home.model-choice.projection", {
      ...projection("applied"), applicationBoundary: "immediate",
    }, "reject", "variant"),
    "fixtures/reject-model-choice.projection.device-binding.json": fixture("home.model-choice.projection", {
      ...projection("applied"), choice: { ...macChoice, deviceServiceId: T.diskId,
        destination: `mac:${T.diskId}` },
    }, "reject", "invariant"),
    "fixtures/reject-model-choice.projection.applied-active-move.json": fixture("home.model-choice.projection", {
      ...projection("applied"), activeMoveId: T.migrationId,
    }, "reject", "variant"),

    "fixtures/model-choice.application.report.json": fixture("home.model-choice.application", applicationReport()),
    "fixtures/model-choice.application.unavailable.json": fixture("home.model-choice.application", applicationReport({
      reportedStatus: { status: "unavailable", reason: "sign_in_expired" },
    })),
    "fixtures/reject-model-choice.application.platform-pending.json": fixture("home.model-choice.application", applicationReport({
      reportedStatus: { status: "pending", reason: "waiting_for_home" },
    }), "reject", "variant"),
    "fixtures/reject-model-choice.application.stale-self-fence.json": fixture("home.model-choice.application", applicationReport({
      fence: fence({ homeEpoch: 4 }),
    }), "reject", "invariant"),
    "fixtures/reject-model-choice.application.home.json": fixture("home.model-choice.application", applicationReport({
      expectedHomeId: T.sessionId,
    }), "reject", "invariant"),
    "fixtures/reject-model-choice.application.device-binding.json": fixture("home.model-choice.application", applicationReport({
      storedChoice: { ...macChoice, deviceServiceId: T.diskId, destination: `mac:${T.diskId}` },
    }), "reject", "invariant"),
    "fixtures/reject-mac.connection-catalog.ingest-device.json": fixture("home.connection-catalog.ingest", {
      meta: macMeta(), publishId: T.jobId, idempotencyKey: T.installerId, deviceServiceId: T.diskId,
      ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId, homeEpoch: 5,
      activeMoveId: null, clientCatalogRevision: 3, contentSha256: T.sha256, generatedAtPlatformEstimate: T.now,
      freshUntilPlatform: T.now + 60_000, connections: [macConnection],
    }, "reject", "invariant"),
    "fixtures/model-choice.application.current-home.json": fixture("case.model-application-admission-v24", {
      report: applicationReport(), current: currentApplication,
      expect: { outcome: "accepted", reason: "current_choice_and_home" },
    }),
    "fixtures/model-choice.application.stale-home.json": fixture("case.model-application-admission-v24", {
      report: applicationReport({ expectedHomeEpoch: 4, fence: fence({ homeEpoch: 4 }) }), current: currentApplication,
      expect: { outcome: "refused", reason: "stale_home" },
    }),
    "fixtures/model-choice.application.stale-choice.json": fixture("case.model-application-admission-v24", {
      report: applicationReport({ choiceRevision: 5 }), current: currentApplication,
      expect: { outcome: "refused", reason: "stale_choice_revision" },
    }),
    "fixtures/model-choice.application.stale-catalog.json": fixture("case.model-application-admission-v24", {
      report: applicationReport({ catalogRevision: 3 }), current: currentApplication,
      expect: { outcome: "refused", reason: "stale_catalog_revision" },
    }),
    "fixtures/model-choice.application.choice-mismatch.json": fixture("case.model-application-admission-v24", {
      report: applicationReport({ storedChoice: { ...macChoice, connectionRef: opaqueConnection("codexplan00000002") } }),
      current: currentApplication, expect: { outcome: "refused", reason: "choice_mismatch" },
    }),
    "fixtures/model-choice.application.active-move-changed.json": fixture("case.model-application-admission-v24", {
      report: applicationReport({ expectedActiveMoveId: T.migrationId }), current: currentApplication,
      expect: { outcome: "refused", reason: "active_move_changed" },
    }),
    "fixtures/model-choice.application.wrong-device.json": fixture("case.model-application-admission-v24", {
      report: applicationReport(), current: { ...currentApplication, deviceServiceId: T.diskId },
      expect: { outcome: "refused", reason: "wrong_device" },
    }),

    "fixtures/preflight.acceptance.request.json": fixture("case.preflight-acceptance-v24", {
      phase: "request", nowPlatform: T.now + 1, preflight: preflight(), request: ownerRequest(),
      currentFeatureInventoryRevision: 7, currentCatalogRevision: 4, recomputedFeatureLosses: [],
      expect: { outcome: "accepted", reason: "preflight_current" },
    }),
    "fixtures/preflight.acceptance.commit.json": fixture("case.preflight-acceptance-v24", {
      phase: "commit", nowPlatform: T.now + 2, preflight: preflight(), request: ownerRequest(),
      currentFeatureInventoryRevision: 7, currentCatalogRevision: 4, recomputedFeatureLosses: [],
      expect: { outcome: "accepted", reason: "preflight_current" },
    }),
    "fixtures/preflight.acceptance.new-loss.json": fixture("case.preflight-acceptance-v24", {
      phase: "commit", nowPlatform: T.now + 2, preflight: preflight(), request: ownerRequest(),
      currentFeatureInventoryRevision: 8, currentCatalogRevision: 4,
      recomputedFeatureLosses: ["conversation_overrides_cleared"],
      expect: { outcome: "refused", reason: "feature_losses_changed" },
    }),
    "fixtures/preflight.acceptance.expired.json": fixture("case.preflight-acceptance-v24", {
      phase: "request", nowPlatform: T.now + 300_000, preflight: preflight(), request: ownerRequest(),
      currentFeatureInventoryRevision: 7, currentCatalogRevision: 4, recomputedFeatureLosses: [],
      expect: { outcome: "refused", reason: "preflight_expired" },
    }),
    "fixtures/preflight.acceptance.catalog-stale.json": fixture("case.preflight-acceptance-v24", {
      phase: "request", nowPlatform: T.now + 1, preflight: preflight(), request: ownerRequest(),
      currentFeatureInventoryRevision: 7, currentCatalogRevision: 5, recomputedFeatureLosses: [],
      expect: { outcome: "refused", reason: "catalog_stale" },
    }),
    "fixtures/preflight.acceptance.not-ready.json": fixture("case.preflight-acceptance-v24", {
      phase: "request", nowPlatform: T.now + 1,
      preflight: preflight(preflightCommon(), "blocked", "not_eligible"), request: ownerRequest(),
      currentFeatureInventoryRevision: 7, currentCatalogRevision: 4, recomputedFeatureLosses: [],
      expect: { outcome: "refused", reason: "preflight_not_ready" },
    }),
    "fixtures/preflight.acceptance.stale.json": fixture("case.preflight-acceptance-v24", {
      phase: "request", nowPlatform: T.now + 1, preflight: preflight(),
      request: { ...ownerRequest(), acceptedPreflight: { ...acceptedPreflight(), preflightRevision: 2 } },
      currentFeatureInventoryRevision: 7, currentCatalogRevision: 4, recomputedFeatureLosses: [],
      expect: { outcome: "refused", reason: "preflight_stale" },
    }),
    "fixtures/preflight.acceptance.binding-mismatch.json": fixture("case.preflight-acceptance-v24", {
      phase: "request", nowPlatform: T.now + 1, preflight: preflight(),
      request: { ...ownerRequest(), expectedHomeEpoch: 5 },
      currentFeatureInventoryRevision: 7, currentCatalogRevision: 4, recomputedFeatureLosses: [],
      expect: { outcome: "refused", reason: "binding_mismatch" },
    }),
    "fixtures/preflight.rule.unreachable-checkpoint.json": fixture("case.preflight-rule-v24", {
      rule: "unreachable_checkpoint_loss", sourceState: "offline",
      lossCode: "changes_since_last_checkpoint_lost", lastCheckpointAtPlatform: T.now - 1_800_000,
    }),
    "fixtures/reject-preflight.rule.unreachable-checkpoint.json": fixture("case.preflight-rule-v24", {
      rule: "unreachable_checkpoint_loss", sourceState: "offline",
      lossCode: "changes_since_last_checkpoint_lost",
    }, "reject", "variant"),
    "fixtures/preflight.rule.mac-to-cloud.json": fixture("case.preflight-rule-v24", {
      rule: "mac_to_cloud_disclosures", target: cloud(),
      codes: ["local_browser_sessions_unavailable", "local_files_unavailable",
        "local_tools_unavailable", "model_source_changes_to_atum"],
    }),
    "fixtures/reject-preflight.rule.mac-to-cloud.json": fixture("case.preflight-rule-v24", {
      rule: "mac_to_cloud_disclosures", target: cloud(),
      codes: ["local_tools_unavailable"],
    }, "reject", "variant"),
    "fixtures/preflight.rule.conversation-overrides.json": fixture("case.preflight-rule-v24", {
      rule: "conversation_override_disclosure", count: 2, lossCode: "conversation_overrides_cleared",
    }),
    "fixtures/reject-preflight.rule.conversation-overrides.json": fixture("case.preflight-rule-v24", {
      rule: "conversation_override_disclosure", count: 2, lossCode: "cloud_browser_session",
    }, "reject", "variant"),
    "fixtures/preflight.rule.checkpoint-acceptance.json": fixture("case.preflight-rule-v24", {
      rule: "checkpoint_loss_acceptance", acceptCheckpointLoss: true,
      lossCode: "changes_since_last_checkpoint_lost", lastCheckpointAtPlatform: T.now - 1_800_000,
    }),
    "fixtures/reject-preflight.rule.checkpoint-acceptance.json": fixture("case.preflight-rule-v24", {
      rule: "checkpoint_loss_acceptance", acceptCheckpointLoss: true,
      lossCode: "cloud_browser_session", lastCheckpointAtPlatform: T.now - 1_800_000,
    }, "reject", "variant"),
    "fixtures/preflight.rule.cloud-catalog.json": fixture("case.preflight-rule-v24", {
      rule: "cloud_catalog_revision", target: cloud(), catalogRevision: 0,
    }),
    "fixtures/reject-preflight.rule.cloud-catalog.json": fixture("case.preflight-rule-v24", {
      rule: "cloud_catalog_revision", target: cloud(), catalogRevision: 5,
    }, "reject", "variant"),

    "fixtures/move.recovery.before-commit.json": fixture("case.move-recovery-v24", {
      currentPlacement: { ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId,
        location: cloud(), homeEpoch: 4, placementRevision: 10, selectedGeneration: 12,
        rollbackFloorGeneration: 8, activeMove: null, policyRevision: 2 },
      source: cloud(), sourceHomeEpoch: 4, moveStatus: "aborted",
      expect: { outcome: "resumable", reason: "old_home_still_authoritative" },
    }),
    "fixtures/move.recovery.after-commit.json": fixture("case.move-recovery-v24", {
      currentPlacement: { ownerUserId: T.ownerUserId, agentPrincipal: T.agentPrincipal, homeId: T.generationId,
        location: mac(), homeEpoch: 5, placementRevision: 11, selectedGeneration: 12,
        rollbackFloorGeneration: 8, activeMove: null, policyRevision: 2 },
      source: cloud(), sourceHomeEpoch: 4, moveStatus: "committed",
      expect: { outcome: "quarantine", reason: "committed_epoch_fences_source" },
    }),
    "fixtures/offline.wait-for-home.json": fixture("case.offline-execution-v24", {
      home: mac(), reachable: false, pendingWork: true, policy: "wait_for_home", paidCloudFallback: false,
      expect: { outcome: "held", reason: "waiting_for_home" },
    }),
    "fixtures/reject-offline.home-cloud.json": fixture("case.offline-execution-v24", {
      home: cloud(), reachable: false, pendingWork: true, policy: "wait_for_home", paidCloudFallback: false,
      expect: { outcome: "held", reason: "waiting_for_home" },
    }, "reject", "const"),
    "fixtures/reject-offline.paid-cloud-fallback.json": fixture("case.offline-execution-v24", {
      home: mac(), reachable: false, pendingWork: true, policy: "wait_for_home", paidCloudFallback: true,
      expect: { outcome: "held", reason: "waiting_for_home" },
    }, "reject", "const"),
  };

  return {
    dir: DIR, carriesBase: BASE, contract, fixtures,
    readme: readme("atum.agent-home", "2.4", [
      "This re-frozen additive minor defines the complete platform seam for an owner to move one agent home among cloud and named Macs, then use the authoritative home's model default.",
      "",
      "Owner requests are signed by the authenticated phone or desktop channel. The phone does not supply featureInventoryRevision; the platform computes it. Preflight, move and cancel use exact replay keys. Owner CAS compares homeEpoch plus activeMove.moveId, never placementRevision because checkpoints advance that revision. Move is shown only when the snapshot advertises profile 2.4 capability.",
      "",
      "Preflight returns a sorted set of only actual feature losses, a feature-inventory revision and a platform expiry. The platform recomputes losses at request and commit. New losses refuse with feature_losses_changed. Mac-to-cloud disclosures include Atum billing/model-source change and unavailable local tools, files and browser sessions. Legacy room model overrides are disclosed and cleared on commit.",
      "",
      "A manual move from an unreachable Mac may be forced only after the preflight names changes_since_last_checkpoint_lost with the last checkpoint time and the request sets acceptCheckpointLoss=true. Without it, finishing_current_work ends source_unreachable and the old home stays resumable. D1 automatic takeover is unchanged.",
      "",
      "Progress has a monotonic sequence and maps to the base move machine. effect_unknown is non-terminal reconciling. After commit, waiting_for_destination precedes ready. Ready means the destination is authoritative and serving; model application is separate and may be pending_next_turn. Failed reports the current authoritative home and whether the old home resumed.",
      "",
      "Mac catalogs are Mac-signed ingests with platform-assigned revisions, exact replay and closed provider labels. Revision increments only for connection/model content changes; a same-content null-to-move republish retains it. Mac times are clamped to platform skew/freshness bounds. connectionRef is opaque and never account-derived. A stale catalog may display but cannot preflight. For every pending or unavailable Mac model projection, turns are held and billing never switches to Atum.",
      "",
      "Signed owner.home.model-choice.write changes the current-home default without moving and takes precedence over frozen model-choice/1.3 when connectionRef is present. Cloud uses conn_atummanaged000001 and existing managed-catalog served offers. Application reports are Mac-only, compare homeEpoch plus activeMoveId, and match stored choice, choiceRevision and catalogRevision. A Mac reports only applied or unavailable; waiting_for_home, turn_in_progress and catalog_refresh_required are platform projections. Application remains next-turn-boundary only.",
      "",
      "Cloud export, trusted conversion and target import have signed receipts. Their complete lineage, moveId, archive/manifests, target and selected generation are equal across the cloud-to-Mac pipeline. Mac-to-cloud has its own ordered import/receipt/commit pipeline. Cloud conversion accepts cloud lineage only, and a cloud import is resealed to cloud_home_store_controller_workload. No workload key or credential crosses the boundary.",
      "",
      "Every 2.3 fixture remains byte-identical.",
    ].join("\n")),
  };
}
