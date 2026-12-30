import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  AGENT_HOME_FEATURE_LOSS_CODES,
  AGENT_HOME_PLACEMENT_CONNECTION_PROFILE,
  AGENT_HOME_PLACEMENT_CONNECTION_PREVIOUS_PROFILE,
  AgentHomeArchiveConversionReceiptSchema,
  AgentHomeArchiveExportReceiptSchema,
  AgentHomeArchiveImportReceiptSchema,
  AgentHomeArchivePipelineCaseSchema,
  AgentHomeCloudArchiveExportSchema,
  AgentHomeControllerArchiveConversionSchema,
  AgentHomeMoveCommitSchema,
  AgentHomeMoveRecoveryCaseSchema,
  AgentHomeMoveRequestSchema,
  AgentHomeOfflineExecutionCaseSchema,
  AgentHomeOwnerMoveCancelSchema,
  AgentHomeOwnerMovePreflightSchema,
  AgentHomeOwnerMoveProgressSchema,
  AgentHomeOwnerMoveRefusalSchema,
  AgentHomeOwnerMoveRequestSchema,
  AgentHomeOwnerModelChoiceReceiptSchema,
  AgentHomeOwnerModelChoiceRefusalSchema,
  AgentHomeOwnerModelChoiceWriteSchema,
  AgentHomeOwnerPlacementSnapshotSchema,
  AgentHomeOwnerPreflightRequestSchema,
  AgentHomeOwnerWriteAuthorizationCaseSchema,
  AgentHomeOwnerWriteAuthorizationFactsSchema,
  AgentHomePreflightRuleCaseSchema,
  AgentHomePortableArchiveImportSchema,
  HomeModelApplicationReportSchema,
  MacConnectionCatalogIngestSchema,
  MacConnectionCatalogReceiptSchema,
  MacConnectionCatalogSchema,
  MacCatalogMoveRepublishCaseSchema,
  ModelApplicationAdmissionCaseSchema,
  ModelApplicationProjectionSchema,
  PreflightAcceptanceCaseSchema,
  ATUM_MANAGED_CONNECTION_REF,
  clampMacCatalogTimes,
  decideAgentHomeArchivePipeline,
  decideAgentHomeMoveRecovery,
  decideAgentHomePreflightAcceptance,
  decideAgentHomeOwnerWriteAuthorization,
  decideModelApplicationAdmission,
  isLowerMoveProgressSequence,
  isMacCatalogFreshAt,
  isMoveCommitRevisionConsistent,
  nextMacCatalogRevision,
  ownerMoveReplayIdentity,
} from "../src/index.js";

interface Fixture {
  file: string;
  message?: string;
  machine?: string;
  expect: "accept" | "reject";
}

const root23 = new URL("../../../spec/agent-home/v2.3/", import.meta.url);
const root24 = new URL("../../../spec/agent-home/v2.4/", import.meta.url);
const root25 = new URL("../../../spec/agent-home/v2.5/", import.meta.url);
const modelChoiceRoot = new URL("../../../spec/model-choice/v1.3/", import.meta.url);
const load = (root: URL, file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8")) as unknown;
const contract23 = load(root23, "contract.json") as { fixtures: Fixture[] };
const contract24 = load(root24, "contract.json") as {
  contract_id: string;
  version: string;
  base: { contract: string; path: string; kind: string; sha256: string; rule: string };
  dependencies: Array<{ contract: string; path: string; sha256: string }>;
  fixtures: Fixture[];
};
const contract25 = load(root25, "contract.json") as typeof contract24;

const schemas = {
  "home.move.request": AgentHomeMoveRequestSchema,
  "home.move.commit": AgentHomeMoveCommitSchema,
  "owner.home.snapshot": AgentHomeOwnerPlacementSnapshotSchema,
  "owner.home.move.preflight-request": AgentHomeOwnerPreflightRequestSchema,
  "owner.home.move.preflight": AgentHomeOwnerMovePreflightSchema,
  "owner.home.move.request": AgentHomeOwnerMoveRequestSchema,
  "owner.home.move.cancel": AgentHomeOwnerMoveCancelSchema,
  "owner.home.move.refusal": AgentHomeOwnerMoveRefusalSchema,
  "owner.home.move.progress": AgentHomeOwnerMoveProgressSchema,
  "owner.home.model-choice.write": AgentHomeOwnerModelChoiceWriteSchema,
  "owner.home.model-choice.receipt": AgentHomeOwnerModelChoiceReceiptSchema,
  "owner.home.model-choice.refusal": AgentHomeOwnerModelChoiceRefusalSchema,
  "home.connection-catalog.ingest": MacConnectionCatalogIngestSchema,
  "home.connection-catalog.receipt": MacConnectionCatalogReceiptSchema,
  "home.connection-catalog": MacConnectionCatalogSchema,
  "case.catalog-move-republish-v24": MacCatalogMoveRepublishCaseSchema,
  "home.model-choice.projection": ModelApplicationProjectionSchema,
  "home.model-choice.application": HomeModelApplicationReportSchema,
  "home.cloud-archive.export": AgentHomeCloudArchiveExportSchema,
  "home.cloud-archive.export-receipt": AgentHomeArchiveExportReceiptSchema,
  "home.archive.convert": AgentHomeControllerArchiveConversionSchema,
  "home.archive.convert-receipt": AgentHomeArchiveConversionReceiptSchema,
  "home.archive.import": AgentHomePortableArchiveImportSchema,
  "home.archive.import-receipt": AgentHomeArchiveImportReceiptSchema,
  "case.preflight-acceptance-v24": PreflightAcceptanceCaseSchema,
  "case.preflight-rule-v24": AgentHomePreflightRuleCaseSchema,
  "case.model-application-admission-v24": ModelApplicationAdmissionCaseSchema,
  "case.move-recovery-v24": AgentHomeMoveRecoveryCaseSchema,
  "case.offline-execution-v24": AgentHomeOfflineExecutionCaseSchema,
  "case.archive-pipeline-v24": AgentHomeArchivePipelineCaseSchema,
  "case.owner-write-authorization-v25": AgentHomeOwnerWriteAuthorizationCaseSchema,
} as const;

describe("agent-home/2.4 placement and connection contract r1", () => {
  it("stacks on the exact 2.3 pin and reuses model-choice/1.3", () => {
    expect(`${contract24.contract_id}/${contract24.version}`).toBe(AGENT_HOME_PLACEMENT_CONNECTION_PREVIOUS_PROFILE);
    expect(contract24.base.sha256).toBe(readFileSync(new URL("PINNED-SHA256", root23), "utf8").trim());
    expect(contract24.dependencies).toContainEqual({
      contract: "atum.model-choice/1.3",
      path: "spec/model-choice/v1.3",
      sha256: readFileSync(new URL("PINNED-SHA256", modelChoiceRoot), "utf8").trim(),
    });
    for (const { file } of contract23.fixtures) {
      expect(readFileSync(new URL(file, root24)).equals(readFileSync(new URL(file, root23))), file).toBe(true);
    }
  });

  it("mirrors every new accepted and rejected message fixture", () => {
    const baseFiles = new Set(contract23.fixtures.map(({ file }) => file));
    for (const fixture of contract24.fixtures.filter(({ file }) => !baseFiles.has(file))) {
      if (!fixture.message || !(fixture.message in schemas)) continue;
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema.safeParse(load(root24, fixture.file)).success, fixture.file).toBe(fixture.expect === "accept");
    }
  });

  it("freezes checkpoint-aware cloud, Mac and Mac-to-Mac placement revisions", () => {
    const cloudToMac = AgentHomeMoveRequestSchema.parse(load(root24, "fixtures/placement.cloud-to-mac.request.json"));
    const cloudCommit = AgentHomeMoveCommitSchema.parse(load(root24, "fixtures/placement.cloud-to-mac.commit.json"));
    const macToCloud = AgentHomeMoveRequestSchema.parse(load(root24, "fixtures/placement.mac-to-cloud.request.json"));
    const macCommit = AgentHomeMoveCommitSchema.parse(load(root24, "fixtures/placement.mac-to-cloud.commit.json"));
    const macToMac = AgentHomeMoveRequestSchema.parse(load(root24, "fixtures/placement.mac-to-mac.request.json"));
    expect(cloudToMac.expectedPlacementRevision).toBe(9);
    expect(cloudCommit).toMatchObject({ expectedPlacementRevision: 10, nextPlacementRevision: 11, selectedGeneration: 12 });
    expect(macToCloud.expectedPlacementRevision).toBe(11);
    expect(macCommit).toMatchObject({ expectedPlacementRevision: 12, nextPlacementRevision: 13, selectedGeneration: 13 });
    expect(macToMac.source.kind).toBe("mac");
    expect(macToMac.target.kind).toBe("mac");
    const pipeline = AgentHomeArchivePipelineCaseSchema.parse(load(root24, "fixtures/archive.pipeline.json"));
    if (pipeline.direction !== "cloud_to_mac") throw new Error("fixture direction");
    expect(isMoveCommitRevisionConsistent(cloudCommit, pipeline.export.lineage)).toBe(true);
  });

  it("projects a narrow owner placement with capability and current-home reachability", () => {
    for (const file of ["owner.placement.snapshot.json", "owner.placement.snapshot.asleep.json", "owner.placement.snapshot.offline.json"]) {
      const snapshot = AgentHomeOwnerPlacementSnapshotSchema.parse(load(root24, `fixtures/${file}`));
      expect(["reachable", "asleep", "offline"]).toContain(snapshot.currentHomeReachability.state);
      expect("idempotencyKey" in snapshot.placement).toBe(false);
      expect("policyRevision" in snapshot.placement).toBe(false);
      expect("rollbackFloorGeneration" in snapshot.placement).toBe(false);
    }
    const available = AgentHomeOwnerPlacementSnapshotSchema.parse(load(root24, "fixtures/owner.placement.snapshot.json"));
    expect(available.moveCapability).toEqual({ state: "available", profile: AGENT_HOME_PLACEMENT_CONNECTION_PREVIOUS_PROFILE });
  });

  it("binds preflight, forced checkpoint loss, recomputation and room-override clearing", () => {
    const preflightRequest = AgentHomeOwnerPreflightRequestSchema.parse(
      load(root24, "fixtures/owner.move.preflight-request.json"),
    );
    expect("featureInventoryRevision" in preflightRequest).toBe(false);
    const forced = AgentHomeOwnerMovePreflightSchema.parse(load(root24, "fixtures/owner.move.preflight.unreachable-forced.json"));
    expect(forced.common.featureLosses).toContain("changes_since_last_checkpoint_lost");
    expect(forced.common.lastCheckpointAtPlatform).not.toBeNull();
    const request = AgentHomeOwnerMoveRequestSchema.parse(load(root24, "fixtures/owner.move.request.forced-checkpoint-loss.json"));
    expect(request.acceptCheckpointLoss).toBe(true);
    expect(ownerMoveReplayIdentity(request)).toEqual({ moveId: request.moveId, idempotencyKey: request.idempotencyKey });
    const noForce = AgentHomeOwnerMoveRequestSchema.parse(load(root24, "fixtures/owner.move.request.unreachable-no-force.json"));
    expect(noForce.acceptCheckpointLoss).toBe(false);
    expect(AgentHomeOwnerMoveRequestSchema.safeParse(
      load(root24, "fixtures/reject-owner.move.request.forced-unbound.json"),
    ).success).toBe(false);
    const noForceFailure = AgentHomeOwnerMoveProgressSchema.parse(
      load(root24, "fixtures/owner.move.progress.unreachable-no-force.json"),
    );
    expect(noForceFailure).toMatchObject({ state: "failed", reason: "source_unreachable", oldHomeResumed: true });

    const overrides = AgentHomeOwnerMovePreflightSchema.parse(load(root24, "fixtures/owner.move.preflight.conversation-overrides.json"));
    expect(overrides.common.featureLosses).toContain("conversation_overrides_cleared");
    expect(overrides.common.conversationOverrideCount).toBeGreaterThan(0);

    for (const file of ["preflight.acceptance.request.json", "preflight.acceptance.commit.json",
      "preflight.acceptance.new-loss.json", "preflight.acceptance.expired.json",
      "preflight.acceptance.catalog-stale.json"]) {
      const value = PreflightAcceptanceCaseSchema.parse(load(root24, `fixtures/${file}`));
      expect(decideAgentHomePreflightAcceptance({
        phase: value.phase,
        nowPlatform: value.nowPlatform,
        preflight: value.preflight,
        request: value.request,
        currentFeatureInventoryRevision: value.currentFeatureInventoryRevision,
        currentCatalogRevision: value.currentCatalogRevision,
        recomputedFeatureLosses: value.recomputedFeatureLosses,
      })).toEqual(value.expect);
    }
    for (const file of ["preflight.acceptance.not-ready.json", "preflight.acceptance.stale.json",
      "preflight.acceptance.binding-mismatch.json"]) {
      const value = PreflightAcceptanceCaseSchema.parse(load(root24, `fixtures/${file}`));
      expect(decideAgentHomePreflightAcceptance({
        phase: value.phase,
        nowPlatform: value.nowPlatform,
        preflight: value.preflight,
        request: value.request,
        currentFeatureInventoryRevision: value.currentFeatureInventoryRevision,
        currentCatalogRevision: value.currentCatalogRevision,
        recomputedFeatureLosses: value.recomputedFeatureLosses,
      })).toEqual(value.expect);
    }
    const unsorted = load(root24, "fixtures/owner.move.preflight.unreachable-forced.json") as {
      common: { featureLosses: string[] };
    };
    unsorted.common.featureLosses = [...unsorted.common.featureLosses].reverse();
    expect(AgentHomeOwnerMovePreflightSchema.safeParse(unsorted).success).toBe(false);
    expect(AGENT_HOME_FEATURE_LOSS_CODES).toContain("model_source_changes_to_atum");
  });

  it("keeps progress monotonic, truthful and satisfiable for either destination signer", () => {
    const readyMac = AgentHomeOwnerMoveProgressSchema.parse(load(root24, "fixtures/owner.move.progress.ready.json"));
    const readyCloud = AgentHomeOwnerMoveProgressSchema.parse(load(root24, "fixtures/owner.move.progress.ready-cloud.json"));
    const waiting = AgentHomeOwnerMoveProgressSchema.parse(load(root24, "fixtures/owner.move.progress.waiting.json"));
    const reconciling = AgentHomeOwnerMoveProgressSchema.parse(load(root24, "fixtures/owner.move.progress.reconciling.json"));
    const failed = AgentHomeOwnerMoveProgressSchema.parse(load(root24, "fixtures/owner.move.progress.failed.json"));
    expect(readyMac).toMatchObject({ state: "ready", servingSigner: "mac_executor", modelApplication: "pending_next_turn" });
    expect(readyCloud).toMatchObject({ state: "ready", servingSigner: "cloud_workload" });
    expect(waiting.state).toBe("waiting_for_destination");
    expect(reconciling).toMatchObject({ state: "reconciling", reason: "effect_unknown" });
    expect(failed).toMatchObject({ state: "failed", oldHomeResumed: true });
    expect(isLowerMoveProgressSequence(5, 4)).toBe(true);
    expect(isLowerMoveProgressSequence(5, 5)).toBe(false);
  });

  it("uses opaque catalog references, closed labels, Mac ingest and platform freshness", () => {
    const ingest = MacConnectionCatalogIngestSchema.parse(load(root24, "fixtures/mac.connection-catalog.ingest.json"));
    const receipt = MacConnectionCatalogReceiptSchema.parse(load(root24, "fixtures/mac.connection-catalog.receipt.json"));
    const republish = MacConnectionCatalogReceiptSchema.parse(
      load(root24, "fixtures/mac.connection-catalog.receipt.move-republish.json"),
    );
    const fresh = MacConnectionCatalogSchema.parse(load(root24, "fixtures/mac.connection-catalog.fresh.json"));
    const stale = MacConnectionCatalogSchema.parse(load(root24, "fixtures/mac.connection-catalog.stale.json"));
    const ownKey = MacConnectionCatalogSchema.parse(load(root24, "fixtures/mac.connection-catalog.own-key.json"));
    const needsAttention = MacConnectionCatalogSchema.parse(load(root24, "fixtures/mac.connection-catalog.needs-attention.json"));
    const twoPlans = MacConnectionCatalogSchema.parse(load(root24, "fixtures/mac.connection-catalog.two-plan-connections.json"));
    expect(ingest.meta.signer).toBe("mac_executor");
    expect(receipt.catalogRevision).toBeGreaterThan(ingest.clientCatalogRevision);
    expect(republish.catalogRevision).toBe(republish.previousCatalogRevision);
    expect(nextMacCatalogRevision(4, false)).toBe(4);
    expect(nextMacCatalogRevision(4, true)).toBe(5);
    expect(clampMacCatalogTimes(1_000_000, 9_000_000, 2_000_000)).toEqual({
      effectiveGeneratedAtPlatform: 1_700_000,
      effectiveFreshUntilPlatform: 2_300_000,
    });
    expect(fresh.connections[0]?.connectionRef).toMatch(/^conn_/u);
    expect(ownKey.connections[0]?.source).toBe("own_key:openai");
    expect(needsAttention.connections[0]?.state).toBe("needs_attention");
    expect(twoPlans.connections).toHaveLength(2);
    expect(isMacCatalogFreshAt(fresh, fresh.freshUntilPlatform - 1)).toBe(true);
    expect(isMacCatalogFreshAt(fresh, fresh.freshUntilPlatform)).toBe(false);
    expect(isMacCatalogFreshAt(stale, stale.receivedAtPlatform)).toBe(false);
    const moveRepublish = MacCatalogMoveRepublishCaseSchema.parse(
      load(root24, "fixtures/catalog.move-republish.commit.json"),
    );
    expect(moveRepublish.expect).toEqual({
      outcome: "commit_allowed",
      reason: "catalog_content_unchanged",
    });
  });

  it("holds every pending or unavailable Mac choice without changing billing source", () => {
    for (const file of ["model-choice.projection.pending-offline.json", "model-choice.projection.pending-turn.json",
      "model-choice.projection.pending-catalog.json", "model-choice.projection.unavailable.json"]) {
      const projection = ModelApplicationProjectionSchema.parse(load(root24, `fixtures/${file}`));
      expect(projection.turnDisposition).toBe("held");
      expect(projection.billingSourceChange).toBe("forbidden");
    }
    expect(HomeModelApplicationReportSchema.safeParse(
      load(root24, "fixtures/reject-model-choice.application.platform-pending.json"),
    ).success).toBe(false);

    for (const file of ["model-choice.application.current-home.json", "model-choice.application.stale-home.json",
      "model-choice.application.stale-choice.json", "model-choice.application.stale-catalog.json",
      "model-choice.application.choice-mismatch.json", "model-choice.application.active-move-changed.json"]) {
      const value = ModelApplicationAdmissionCaseSchema.parse(load(root24, `fixtures/${file}`));
      expect(decideModelApplicationAdmission(value.report, value.current)).toEqual(value.expect);
    }
    const wrongDevice = ModelApplicationAdmissionCaseSchema.parse(
      load(root24, "fixtures/model-choice.application.wrong-device.json"),
    );
    expect(decideModelApplicationAdmission(wrongDevice.report, wrongDevice.current)).toEqual(wrongDevice.expect);
  });

  it("binds signed archive receipts, cloud conversion and selected generation", () => {
    const pipeline = AgentHomeArchivePipelineCaseSchema.parse(load(root24, "fixtures/archive.pipeline.json"));
    const mismatch = load(root24, "fixtures/archive.pipeline.generation-mismatch.json") as any;
    expect(AgentHomeArchivePipelineCaseSchema.safeParse(mismatch).success).toBe(false);
    if (pipeline.direction !== "cloud_to_mac" || mismatch.direction !== "cloud_to_mac") {
      throw new Error("fixture direction");
    }
    const { expect: pipelineExpected, ...pipelineInput } = pipeline;
    const { expect: mismatchExpected, ...mismatchInput } = mismatch;
    expect(decideAgentHomeArchivePipeline(pipelineInput)).toEqual(pipelineExpected);
    expect(decideAgentHomeArchivePipeline(mismatchInput)).toEqual(mismatchExpected);
    const reverse = AgentHomeArchivePipelineCaseSchema.parse(
      load(root24, "fixtures/archive.pipeline.reverse-mac-cloud.json"),
    );
    if (reverse.direction !== "mac_to_cloud") throw new Error("fixture direction");
    const { expect: reverseExpected, ...reverseInput } = reverse;
    expect(decideAgentHomeArchivePipeline(reverseInput)).toEqual(reverseExpected);
    for (const file of ["archive.pipeline.reject-conversion-home-epoch.json",
      "archive.pipeline.reject-import-placement-revision.json", "archive.pipeline.reject-import-agent.json",
      "archive.pipeline.reject-import-manifest.json", "archive.pipeline.reject-export-receipt-generation.json",
      "archive.pipeline.reject-target.json"]) {
      const value = load(root24, `fixtures/${file}`) as any;
      expect(AgentHomeArchivePipelineCaseSchema.safeParse(value).success, file).toBe(false);
      if (value.direction !== "cloud_to_mac") throw new Error("fixture direction");
      const { expect: expected, ...input } = value;
      expect(decideAgentHomeArchivePipeline(input), file).toEqual(expected);
    }
    const cloudImport = AgentHomePortableArchiveImportSchema.parse(load(root24, "fixtures/portable.archive.import.cloud.json"));
    expect(cloudImport.outputSealing).toBe("cloud_home_store_controller_workload");
    const cloudReceipt = AgentHomeArchiveImportReceiptSchema.parse(
      load(root24, "fixtures/portable.archive.import-receipt.cloud.json"),
    );
    expect(cloudReceipt.meta.signer).toBe("cloud_workload");
  });

  it("writes a connection-bound default for the current home without moving", () => {
    const macWrite = AgentHomeOwnerModelChoiceWriteSchema.parse(
      load(root24, "fixtures/owner.model-choice.write.mac.json"),
    );
    const cloudWrite = AgentHomeOwnerModelChoiceWriteSchema.parse(
      load(root24, "fixtures/owner.model-choice.write.cloud.json"),
    );
    expect(macWrite.choice.destination).toBe(`mac:${macWrite.currentHome.kind === "mac" ? macWrite.currentHome.deviceServiceId : ""}`);
    expect(cloudWrite.choice).toMatchObject({
      destination: "cloud",
      source: "atum",
      connectionRef: ATUM_MANAGED_CONNECTION_REF,
    });
  });

  it("keys recovery on real placement epoch and refuses cloud as an offline Mac case", () => {
    for (const file of ["move.recovery.before-commit.json", "move.recovery.after-commit.json"]) {
      const value = AgentHomeMoveRecoveryCaseSchema.parse(load(root24, `fixtures/${file}`));
      expect(decideAgentHomeMoveRecovery({
        currentPlacement: value.currentPlacement,
        source: value.source,
        sourceHomeEpoch: value.sourceHomeEpoch,
        moveStatus: value.moveStatus,
      })).toEqual(value.expect);
    }
    expect(AgentHomeOfflineExecutionCaseSchema.safeParse(load(root24, "fixtures/offline.wait-for-home.json")).success).toBe(true);
    expect(AgentHomeOfflineExecutionCaseSchema.safeParse(load(root24, "fixtures/reject-offline.home-cloud.json")).success).toBe(false);
  });
});

describe("agent-home/2.5 owner bearer authorization amendment", () => {
  it("stacks on the exact 2.4 pin and carries every frozen fixture byte-for-byte", () => {
    expect(`${contract25.contract_id}/${contract25.version}`).toBe(AGENT_HOME_PLACEMENT_CONNECTION_PROFILE);
    expect(contract25.base.sha256).toBe(readFileSync(new URL("PINNED-SHA256", root24), "utf8").trim());
    for (const { file } of contract24.fixtures) {
      expect(readFileSync(new URL(file, root25)).equals(readFileSync(new URL(file, root24))), file).toBe(true);
    }
  });

  it("mirrors every new 2.5 accept and reject fixture", () => {
    const baseFiles = new Set(contract24.fixtures.map(({ file }) => file));
    for (const entry of contract25.fixtures.filter(({ file }) => !baseFiles.has(file))) {
      if (!entry.message || !(entry.message in schemas)) continue;
      const schema = schemas[entry.message as keyof typeof schemas];
      expect(schema.safeParse(load(root25, entry.file)).success, entry.file).toBe(entry.expect === "accept");
    }
  });

  it("accepts all four bearer-only phone writes and requires a complete signed branch", () => {
    const rows = [
      ["fixtures/owner.move.preflight-request.unsigned-phone.json", AgentHomeOwnerPreflightRequestSchema],
      ["fixtures/owner.move.request.unsigned-phone.json", AgentHomeOwnerMoveRequestSchema],
      ["fixtures/owner.move.cancel.unsigned-phone.json", AgentHomeOwnerMoveCancelSchema],
      ["fixtures/owner.model-choice.write.unsigned-phone.json", AgentHomeOwnerModelChoiceWriteSchema],
    ] as const;
    for (const [file, schema] of rows) {
      const value = schema.parse(load(root25, file));
      expect(Object.keys(value.meta).sort(), file).toEqual(["authenticatedChannel", "requestId", "surface"]);
      expect(value.meta).toMatchObject({ surface: "phone", authenticatedChannel: "phone" });
    }
    const partial = structuredClone(load(root25, rows[0][0])) as { meta: Record<string, unknown> };
    partial.meta.signature = "B".repeat(86);
    expect(AgentHomeOwnerPreflightRequestSchema.safeParse(partial).success).toBe(false);
  });

  it("accepts same-owner active-key signing and rejects foreign, revoked, unknown, bad and expired signing", () => {
    const unsigned = load(root25, "fixtures/owner.write-auth.unsigned-phone.json");
    const signed = load(root25, "fixtures/owner.write-auth.signed-desktop.json");
    expect(AgentHomeOwnerWriteAuthorizationCaseSchema.safeParse(unsigned).success).toBe(true);
    expect(AgentHomeOwnerWriteAuthorizationCaseSchema.safeParse(signed).success).toBe(true);
    expect(decideAgentHomeOwnerWriteAuthorization(AgentHomeOwnerWriteAuthorizationFactsSchema.parse(unsigned)))
      .toEqual({ outcome: "accepted", reason: "bearer_authority" });
    expect(decideAgentHomeOwnerWriteAuthorization(AgentHomeOwnerWriteAuthorizationFactsSchema.parse(signed)))
      .toEqual({ outcome: "accepted", reason: "active_same_owner_device_key" });
    const refused = new Map([
      ["reject-owner.write-auth.other-owner-key.json", "bad_signature"],
      ["reject-owner.write-auth.revoked-key.json", "bad_signature"],
      ["reject-owner.write-auth.unknown-key.json", "bad_signature"],
      ["reject-owner.write-auth.bad-signature.json", "bad_signature"],
      ["reject-owner.write-auth.expired-signature.json", "signature_expired"],
    ] as const);
    for (const [file, reason] of refused) {
      expect(AgentHomeOwnerWriteAuthorizationCaseSchema.safeParse(load(root25, `fixtures/${file}`)).success, file)
        .toBe(false);
      const facts = AgentHomeOwnerWriteAuthorizationFactsSchema.parse(load(root25, `fixtures/${file}`));
      expect(decideAgentHomeOwnerWriteAuthorization(facts), file).toEqual({ outcome: "refused", reason });
    }
  });

  it("accepts both carried 2.4 profiles and current 2.5 projections", () => {
    expect(AgentHomeOwnerPlacementSnapshotSchema.safeParse(
      load(root24, "fixtures/owner.placement.snapshot.json"),
    ).success).toBe(true);
    const current = AgentHomeOwnerPlacementSnapshotSchema.parse(
      load(root25, "fixtures/owner.placement.snapshot.v25.json"),
    );
    expect(current.profile).toBe(AGENT_HOME_PLACEMENT_CONNECTION_PROFILE);
    expect(current.moveCapability).toEqual({ state: "available", profile: AGENT_HOME_PLACEMENT_CONNECTION_PROFILE });
  });
});
