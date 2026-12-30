import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  AGENT_HOME_DEFAULT_BACKUP_ENABLED,
  AGENT_HOME_DEFAULT_CHECKPOINT_CADENCE_MS,
  AGENT_HOME_DEFAULT_ELIGIBILITY_SWEEP_MS,
  AGENT_HOME_DEFAULT_FAILOVER_DELAY_MS,
  AGENT_HOME_DEFAULT_RETURN_MODE,
  AGENT_HOME_PLACEMENT_PROFILE,
  AgentHomeAuthorityCaseSchema,
  AgentHomeCheckpointCaptureSchema,
  AgentHomePortableCheckpointCommitSchema,
  AgentHomeCheckpointResultSchema,
  AgentHomeConflictImportSchema,
  AgentHomeConflictQuarantineSchema,
  AgentHomeEraseReceiptCaseSchema,
  AgentHomeEraseReceiptSchema,
  AgentHomeEraseRequestSchema,
  AgentHomeEraseTombstoneSchema,
  AgentHomeExecutorLeaseSchema,
  AgentHomeFailoverCaseSchema,
  AgentHomeIdleReturnCaseSchema,
  AgentHomeMacExecutorKeyRotationSchema,
  AgentHomeMacExecutorKeySchema,
  AgentHomeMoveAbortSchema,
  AgentHomeMoveArbitrationCaseSchema,
  AgentHomeMoveCommitSchema,
  AgentHomeMoveDrainSchema,
  AgentHomeMoveRequestSchema,
  AgentHomeMoveSupersedeSchema,
  AgentHomePendingWorkSnapshotSchema,
  AgentHomePlacementRecordSchema,
  AgentHomePolicySchema,
  AgentHomePortableManifestSchema,
  AgentHomePortableManifestEntrySchema,
  AgentHomePortableRestoreRecordSchema,
  AgentHomePostEraseCaseSchema,
  AgentHomeProtectedOperationSchema,
  AgentHomeReadinessObservationSchema,
  AgentHomeReadinessReportSchema,
  AgentHomeRestoreRequestSchema,
  AgentHomeReturnReportSchema,
  MatrixHomePublicationEnqueueSchema,
  MatrixHomePublicationReceiptSchema,
  decideAgentHomeAutomaticMoveRequest,
  decideAgentHomeAuthorityAdmission,
  decideAgentHomeEraseReceipt,
  decideAgentHomeFailover,
  decideAgentHomeIdleReturn,
  decideAgentHomeMoveArbitration,
  decideAgentHomePostEraseAdmission,
  decideAgentHomeRestore,
  decidePortableCheckpointCommit,
  hasAgentHomePendingWork,
} from "../src/agent-home-placement.js";

const root = new URL("../../../spec/agent-home/v2.1/", import.meta.url);
const baseRoot = new URL("../../../spec/agent-home/v2/", import.meta.url);
const load = (file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8")) as unknown;
const loadBase = (file: string) => JSON.parse(readFileSync(new URL(file, baseRoot), "utf8")) as unknown;

describe("portable agent-home placement contract", () => {
  it("pins the additive profile, v2 base, and owner defaults", () => {
    const contract = load("contract.json") as {
      contract_id: string;
      version: string;
      base: { contract: string; sha256: string };
      policyDefaults: Record<string, unknown>;
      placementAuthority: { messageAuthority: string };
    };
    expect(`${contract.contract_id}/${contract.version}`).toBe(AGENT_HOME_PLACEMENT_PROFILE);
    expect(contract.base.contract).toBe("atum.agent-home/2");
    expect(contract.base.sha256).toBe(readFileSync(new URL("PINNED-SHA256", baseRoot), "utf8").trim());
    expect(contract.policyDefaults).toEqual({
      backupEnabled: AGENT_HOME_DEFAULT_BACKUP_ENABLED,
      neverRunInCloud: false,
      checkpointCadenceMs: AGENT_HOME_DEFAULT_CHECKPOINT_CADENCE_MS,
      failoverDelayMs: AGENT_HOME_DEFAULT_FAILOVER_DELAY_MS,
      eligibilitySweepMs: AGENT_HOME_DEFAULT_ELIGIBILITY_SWEEP_MS,
      returnMode: AGENT_HOME_DEFAULT_RETURN_MODE,
    });
    expect(contract.placementAuthority.messageAuthority).toContain("home.placement.record");
    expect(contract.placementAuthority.messageAuthority).toContain("remain cloud-controller-only");
  });

  it("carries every frozen v2 fixture byte-for-byte", () => {
    const base = loadBase("contract.json") as { fixtures: { file: string }[] };
    for (const { file } of base.fixtures) expect(readFileSync(new URL(file, root))).toEqual(readFileSync(new URL(file, baseRoot)));
  });

  it("enforces a closed, credential-free portable manifest grammar", () => {
    const manifest = AgentHomePortableManifestSchema.parse(load("fixtures/checkpoint.manifest.json"));
    expect(new Set(manifest.entries.map(({ category }) => category))).toEqual(new Set([
      "memory", "skills", "non_secret_config", "routine_definitions", "portable_app_data",
    ]));
    expect(manifest.encryption).toEqual({ encrypted: true, keyScope: "owner_agent_home", credentialMaterialIncluded: false });
    for (const file of [
      "reject-checkpoint-path-state-db.json", "reject-checkpoint-path-session-db.json", "reject-checkpoint-path-env.json",
      "reject-checkpoint-path-credential.json", "reject-checkpoint-path-cookies.json", "reject-checkpoint-path-default-cookies.json",
      "reject-checkpoint-path-auth-json.json", "reject-checkpoint-path-id-rsa.json", "reject-checkpoint-path-netrc.json",
      "reject-checkpoint-path-npmrc.json", "reject-checkpoint-path-pem.json", "reject-checkpoint-path-ssh-ed25519.json",
      "reject-checkpoint-path-db.json", "reject-checkpoint-path-db-wal.json", "reject-checkpoint-path-db-shm.json",
      "reject-checkpoint-path-browser-profile.json",
      "reject-checkpoint-path-node-modules.json", "reject-checkpoint-path-package-tree.json", "reject-checkpoint-path-workspace.json",
      "reject-checkpoint-path-parent.json", "reject-checkpoint-path-absolute.json", "reject-checkpoint-path-symlink-escape.json",
      "reject-checkpoint-path-wrong-category.json", "reject-checkpoint-manifest-credential-material.json",
    ]) expect(AgentHomePortableManifestSchema.safeParse(load(`fixtures/${file}`)).success, file).toBe(false);
    expect(AgentHomePortableManifestSchema.safeParse(load("fixtures/checkpoint.manifest.ordinary-names.json")).success).toBe(true);
    const mixedCapture = AgentHomeCheckpointCaptureSchema.parse(load("fixtures/checkpoint.capture.mixed-skips.json"));
    expect(mixedCapture.includedFiles).toBe(2);
    expect(mixedCapture.skipped.map(({ reasonCode }) => reasonCode)).toEqual([
      "database_or_sidecar", "credential_or_key_material", "package_tree",
    ]);
    expect(mixedCapture.skipped.every((entry) => Object.keys(entry).sort().join(",") === "category,count,pathSha256,reasonCode")).toBe(true);
    const mixedManifest = AgentHomePortableManifestSchema.parse(load("fixtures/checkpoint.manifest.mixed-capture-result.json"));
    const mixedCommit = AgentHomePortableCheckpointCommitSchema.parse(load("fixtures/checkpoint.portable.commit.json"));
    expect(mixedManifest.entries).toHaveLength(mixedCapture.includedFiles);
    expect(mixedManifest.manifestSha256).toBe(mixedCapture.manifestSha256);
    expect(mixedCommit.manifestSha256).toBe(mixedCapture.manifestSha256);
    expect(decidePortableCheckpointCommit(mixedCommit, { homeEpoch: 4, placementRevision: 9, selectedGeneration: 12 }))
      .toEqual({ outcome: "committed", nextPlacementRevision: 10 });
  });

  it("keeps the contract path patterns and Zod grammar identical over the same corpus", () => {
    const contract = load("contract.json") as {
      types: { portable_manifest_entry: { anyOf: { required: { category: { const: string }; path: { pattern: string; normalization?: string } } }[] } };
    };
    const options = contract.types.portable_manifest_entry.anyOf;
    const acceptsContractPath = (category: string, path: string) => {
      const schema = options.find((option) => option.required.category.const === category)?.required.path;
      if (!schema) return false;
      return new RegExp(`^(?:${schema.pattern})$`, "u").test(path)
        && (schema.normalization === undefined || path.normalize(schema.normalization as "NFC") === path);
    };
    const entry = (category: string, path: string) => ({ category, path, sha256: "a".repeat(64), bytes: 1, stable: true, fileType: "regular_file", symlinkTraversal: "none" });
    const corpus = [
      ["memory", "memory/ghi-chú hôm nay.md", true],
      ["memory", "memory/secret-santa.md", true],
      ["skills", "skills/token-counter/SKILL.md", true],
      ["skills", "skills/calendar/package.json", true],
      ["skills", "skills/calendar/pnpm-lock.yaml", true],
      ["non_secret_config", "config/profiles/personal.json", true],
      ["memory", "memory/Cookies", false],
      ["memory", "memory/Default/Cookies-journal", false],
      ["memory", "memory/Login Data", false],
      ["memory", "memory/Local State", false],
      ["memory", "memory/Web Data-journal", false],
      ["non_secret_config", "config/auth.json", false],
      ["non_secret_config", "config/credentials-prod.json", false],
      ["non_secret_config", "config/.env.local", false],
      ["non_secret_config", "config/.netrc", false],
      ["non_secret_config", "config/.npmrc", false],
      ["non_secret_config", "config/.pypirc", false],
      ["non_secret_config", "config/.git-credentials", false],
      ["non_secret_config", "config/.ssh/id_ed25519", false],
      ["non_secret_config", "config/.gnupg/pubring.kbx", false],
      ["non_secret_config", "config/.aws/config", false],
      ["non_secret_config", "config/.config/gcloud/configurations.json", false],
      ["non_secret_config", "config/.kube/config", false],
      ["non_secret_config", "config/login.keychain-db", false],
      ["non_secret_config", "config/id_rsa.pub", false],
      ["non_secret_config", "config/id_ed25519", false],
      ["non_secret_config", "config/id_ecdsa-cert", false],
      ["non_secret_config", "config/cert.pem", false],
      ["non_secret_config", "config/private.key", false],
      ["non_secret_config", "config/client.p12", false],
      ["non_secret_config", "config/client.pfx", false],
      ["memory", "memory/x.db", false],
      ["memory", "memory/x.sqlite3", false],
      ["memory", "memory/state.db-wal", false],
      ["memory", "memory/sessions.db-shm", false],
      ["memory", "memory/x-journal", false],
      ["skills", "skills/calendar/node_modules/pkg/index.js", false],
      ["portable_app_data", "apps/portable/browser/profile/data.json", false],
      ["memory", "memory/Default/Preferences", false],
      ["memory", "memory/Profile 1/Preferences", false],
      ["memory", "memory/../outside.md", false],
      ["memory", "/memory/absolute.md", false],
      ["memory", "memory/control\u0001.md", false],
      ["memory", "memory/ghi-chu\u0301.md", false],
    ] as const;
    for (const [category, path, expected] of corpus) {
      const zodAccepted = AgentHomePortableManifestEntrySchema.safeParse(entry(category, path)).success;
      const contractAccepted = acceptsContractPath(category, path);
      expect(zodAccepted, `Zod: ${category}:${path}`).toBe(expected);
      expect(contractAccepted, `contract: ${category}:${path}`).toBe(expected);
      expect(zodAccepted, `parity: ${category}:${path}`).toBe(contractAccepted);
    }
  });

  it("defines pinned Mac executor binding, rotation, and expiry rules in 2.1", () => {
    expect(AgentHomeMacExecutorKeySchema.safeParse(load("fixtures/mac-executor.key.json")).success).toBe(true);
    expect(AgentHomeMacExecutorKeyRotationSchema.safeParse(load("fixtures/mac-executor.key-rotation.json")).success).toBe(true);
    for (const file of [
      "reject-mac-executor-rotation-wrong-device.json", "reject-mac-executor-rotation-unpinned-key.json",
      "reject-mac-executor-rotation-skips-epoch.json", "reject-mac-executor-rotation-same-key.json",
      "reject-mac-executor-rotation-window.json", "reject-mac-executor-rotation-nonpositive-window.json",
    ]) expect(AgentHomeMacExecutorKeyRotationSchema.safeParse(load(`fixtures/${file}`)).success, file).toBe(false);
  });

  it("admits exact platform-trusted authority for every protected operation", () => {
    const kinds = ["work_admission", "checkpoint", "connector_effect", "device_effect", "matrix_publication"];
    for (const kind of kinds) {
      for (const suffix of ["accepted", "stale-epoch", "stale-term", "wrong-lease", "cloud-signer-on-mac", "wrong-mac-location"]) {
        const file = `authority.${kind}.${suffix}.json`;
        const testCase = AgentHomeAuthorityCaseSchema.parse(load(`fixtures/${file}`));
        expect(decideAgentHomeAuthorityAdmission(testCase.presented, testCase.trusted), file).toEqual(testCase.expect);
      }
    }
    for (const file of ["authority.expired-platform-lease.json", "authority.renewed-lease-same-expiry.json", "authority.unpinned-mac-key.json", "authority.bad-signature.json", "authority.signature-expired.json"]) {
      const testCase = AgentHomeAuthorityCaseSchema.parse(load(`fixtures/${file}`));
      expect(decideAgentHomeAuthorityAdmission(testCase.presented, testCase.trusted), file).toEqual(testCase.expect);
    }
  });

  it("arbitrates re-targets, terminal moves, and committed replay exactly", () => {
    for (const file of [
      "move-arbitration.manual-wins.json", "move-arbitration.manual-retargets-manual.json",
      "move-arbitration.committed-preserved.json", "move-arbitration.replay.json",
      "move-arbitration.mac-cloud-mac-round-trip.json",
      "move-arbitration.already-committed-exact.json", "move-arbitration.reject-committed-other-epoch.json",
      "move-arbitration.aborted-fresh.json", "move-arbitration.superseded-fresh.json",
    ]) {
      const testCase = AgentHomeMoveArbitrationCaseSchema.parse(load(`fixtures/${file}`));
      expect(decideAgentHomeMoveArbitration(testCase.current, testCase.incoming), file).toEqual(testCase.expect);
    }
  });

  it("uses epoch commit time, readiness, wake grace, and available-order selection for failover", () => {
    for (const file of [
      "failover.pending-unreachable.json", "failover.routine-due-offline.json", "failover.clock-skew-too-soon.json",
      "failover.fresh-takeover-delay.json", "failover.chain-bounce-impossible.json", "failover.no-pending-work.json",
      "failover.home-ready.json", "failover.skips-unavailable-destination.json", "failover.asleep-wake-attempt.json",
      "failover.old-wake-new-unreachable-episode.json", "failover.wake-grace.json", "failover.strict-local-no-backup-lost.json",
    ]) {
      const testCase = AgentHomeFailoverCaseSchema.parse(load(`fixtures/${file}`));
      const { expect: expected, ...input } = testCase;
      expect(decideAgentHomeFailover(input), file).toEqual(expected);
    }
    const automatic = AgentHomeMoveRequestSchema.parse(load("fixtures/move.request.automatic.json"));
    if (automatic.intent !== "automatic_failover") throw new Error("fixture is not automatic failover");
    expect(decideAgentHomeAutomaticMoveRequest(automatic, automatic.requestedAtPlatform, 900_000))
      .toEqual({ outcome: "accepted", reason: "pending_and_unreachable_evidence" });
    const oldWake = {
      ...automatic,
      evidence: {
        ...automatic.evidence,
        readiness: {
          ...automatic.evidence.readiness,
          powerState: "asleep_wakeable" as const,
          unreachableSincePlatform: automatic.requestedAtPlatform - 120_000,
          wakeAttemptedAtPlatform: automatic.requestedAtPlatform - 1_800_000,
        },
      },
    };
    expect(decideAgentHomeAutomaticMoveRequest(oldWake, automatic.requestedAtPlatform, 900_000, 60_000))
      .toEqual({ outcome: "wake", reason: "asleep_wakeable", graceUntilPlatform: automatic.requestedAtPlatform + 60_000 });
    const snapshot = AgentHomePendingWorkSnapshotSchema.parse(load("fixtures/pending-work.routine-offline.json"));
    expect(hasAgentHomePendingWork(snapshot)).toBe(true);
  });

  it("ties idle return to returnMode", () => {
    for (const file of ["idle-return.move.json", "idle-return.reject-stay-put.json"]) {
      const testCase = AgentHomeIdleReturnCaseSchema.parse(load(`fixtures/${file}`));
      const { expect: expected, ...input } = testCase;
      expect(decideAgentHomeIdleReturn(input), file).toEqual(expected);
    }
  });

  it("selects only a verified generation strictly newer than selectedGeneration", () => {
    expect(decidePortableCheckpointCommit({ uploadVerified: true, expectedHomeEpoch: 4, expectedPlacementRevision: 9, parentGeneration: 12, generation: 13 }, { homeEpoch: 4, placementRevision: 9, selectedGeneration: 12 }))
      .toEqual({ outcome: "committed", nextPlacementRevision: 10 });
    expect(decidePortableCheckpointCommit({ uploadVerified: false, expectedHomeEpoch: 4, expectedPlacementRevision: 9, parentGeneration: 12, generation: 13 }, { homeEpoch: 4, placementRevision: 9, selectedGeneration: 12 }))
      .toEqual({ outcome: "refused", reason: "verification_failed" });
    expect(decidePortableCheckpointCommit({ uploadVerified: true, expectedHomeEpoch: 4, expectedPlacementRevision: 9, parentGeneration: 11, generation: 12 }, { homeEpoch: 4, placementRevision: 9, selectedGeneration: 12 }))
      .toEqual({ outcome: "refused", reason: "invalid_generation" });
    expect(decidePortableCheckpointCommit({ uploadVerified: true, expectedHomeEpoch: 4, expectedPlacementRevision: 9, parentGeneration: 11, generation: 13 }, { homeEpoch: 4, placementRevision: 9, selectedGeneration: 12 }))
      .toEqual({ outcome: "refused", reason: "invalid_generation" });
    expect(AgentHomePortableCheckpointCommitSchema.safeParse(load("fixtures/checkpoint.verification-failed.json")).success).toBe(true);
  });

  it("uses erase-request authority, complete coverage, tombstones, and real restore inputs", () => {
    for (const file of ["erase-receipt.offline-mac-own-fence.json", "erase-receipt.pending-offline-full-coverage.json", "erase-receipt.wrong-fence.json"]) {
      const receiptCase = AgentHomeEraseReceiptCaseSchema.parse(load(`fixtures/${file}`));
      expect(decideAgentHomeEraseReceipt(receiptCase.request, receiptCase.receipt), file).toEqual(receiptCase.expect);
    }
    for (const kind of ["checkpoint_commit", "conflict_import", "return_report"]) {
      const file = `post-erase.reject-${kind}.json`;
      const testCase = AgentHomePostEraseCaseSchema.parse(load(`fixtures/${file}`));
      expect(decideAgentHomePostEraseAdmission(testCase.tombstone, testCase.operation), file).toEqual(testCase.expect);
    }
    const declaredNewer = AgentHomePostEraseCaseSchema.parse(load("fixtures/post-erase.reject-declared-newer-epoch.json"));
    expect(decideAgentHomePostEraseAdmission(declaredNewer.tombstone, declaredNewer.operation)).toEqual(declaredNewer.expect);
    const tombstone = AgentHomeEraseTombstoneSchema.parse(load("fixtures/home.erase.tombstone.json"));
    const request = AgentHomeRestoreRequestSchema.parse(load("fixtures/home.restore.request.json"));
    expect(decideAgentHomeRestore(tombstone, request)).toEqual({ outcome: "refused", reason: "erased_home_cannot_resurrect" });
    expect(decideAgentHomeRestore(null, request)).toEqual({ outcome: "accepted", browserSessionsOnRestore: "excluded" });
  });

  it("accepts a renewed lease with a new id even when the expiry is unchanged", () => {
    expect(AgentHomeExecutorLeaseSchema.safeParse(load("fixtures/executor.lease.renewed-same-expiry.json")).success).toBe(true);
  });

  it("runs the TypeScript mirror over every new fixture and gives every machine an illegal transition", () => {
    const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
      "home.placement.record": AgentHomePlacementRecordSchema,
      "home.executor.lease": AgentHomeExecutorLeaseSchema,
      "home.mac-executor.key": AgentHomeMacExecutorKeySchema,
      "home.mac-executor.key-rotation": AgentHomeMacExecutorKeyRotationSchema,
      "home.move.request": AgentHomeMoveRequestSchema,
      "home.move.drain": AgentHomeMoveDrainSchema,
      "home.move.commit": AgentHomeMoveCommitSchema,
      "home.move.abort": AgentHomeMoveAbortSchema,
      "home.move.supersede": AgentHomeMoveSupersedeSchema,
      "home.checkpoint.manifest": AgentHomePortableManifestSchema,
      "home.checkpoint.capture": AgentHomeCheckpointCaptureSchema,
      "home.checkpoint.commit": AgentHomePortableCheckpointCommitSchema,
      "home.checkpoint.result": AgentHomeCheckpointResultSchema,
      "home.readiness.report": AgentHomeReadinessReportSchema,
      "home.readiness.observation": AgentHomeReadinessObservationSchema,
      "home.pending-work.snapshot": AgentHomePendingWorkSnapshotSchema,
      "home.policy": AgentHomePolicySchema,
      "home.protected-operation": AgentHomeProtectedOperationSchema,
      "matrix.publication.enqueue": MatrixHomePublicationEnqueueSchema,
      "matrix.publication.receipt": MatrixHomePublicationReceiptSchema,
      "home.return.report": AgentHomeReturnReportSchema,
      "home.conflict.quarantine": AgentHomeConflictQuarantineSchema,
      "home.conflict.import": AgentHomeConflictImportSchema,
      "home.erase.request": AgentHomeEraseRequestSchema,
      "home.erase.receipt": AgentHomeEraseReceiptSchema,
      "home.erase.tombstone": AgentHomeEraseTombstoneSchema,
      "home.restore.request": AgentHomeRestoreRequestSchema,
      "home.restore.record": AgentHomePortableRestoreRecordSchema,
      "case.authority_admission": AgentHomeAuthorityCaseSchema,
      "case.move_arbitration": AgentHomeMoveArbitrationCaseSchema,
      "case.failover": AgentHomeFailoverCaseSchema,
      "case.idle_return": AgentHomeIdleReturnCaseSchema,
      "case.erase_receipt": AgentHomeEraseReceiptCaseSchema,
      "case.post_erase": AgentHomePostEraseCaseSchema,
    };
    const contract = load("contract.json") as {
      fixtures: { file: string; message?: string; machine?: string; expect: "accept" | "reject" }[];
      state_machines: Record<string, { initial: string[]; transitions: [string, string, string][] }>;
      fixedInvariants: Record<string, string[]>;
      invariants: { id: string }[];
    };
    const baseFiles = new Set((loadBase("contract.json") as { fixtures: { file: string }[] }).fixtures.map(({ file }) => file));
    const illegalByMachine = new Set(contract.fixtures.filter(({ machine, expect: fixtureExpectation }) => machine && fixtureExpectation === "reject").map(({ machine }) => machine));
    expect(illegalByMachine).toEqual(new Set(Object.keys(contract.state_machines)));
    const invariantIds = new Set(contract.invariants.map(({ id }) => id));
    for (const [group, ids] of Object.entries(contract.fixedInvariants)) {
      if (group === "noSecretCopies") continue;
      for (const id of ids) expect(invariantIds.has(id), `${group}:${id}`).toBe(true);
    }
    let count = 0;
    for (const entry of contract.fixtures) {
      if (baseFiles.has(entry.file)) continue;
      const value = load(entry.file);
      let accepted: boolean;
      if (entry.message) {
        const schema = schemas[entry.message];
        if (!schema) throw new Error(`missing TypeScript mirror for ${entry.message}`);
        accepted = schema.safeParse(value).success;
      } else if (entry.machine) {
        const machine = contract.state_machines[entry.machine];
        const steps = (value as { steps?: { from: string; to: string; event: string }[] }).steps;
        if (!machine || !Array.isArray(steps) || steps.length === 0) accepted = false;
        else {
          const allowed = new Set(machine.transitions.map((edge) => JSON.stringify(edge)));
          let previous: string | undefined;
          accepted = steps.every((step, index) => {
            const valid = (index > 0 || machine.initial.includes(step.from))
              && (previous === undefined || previous === step.from)
              && allowed.has(JSON.stringify([step.from, step.to, step.event]));
            previous = step.to;
            return valid;
          });
        }
      } else throw new Error(`fixture ${entry.file} has no message or machine`);
      expect(accepted, entry.file).toBe(entry.expect === "accept");
      count += 1;
    }
    expect(count).toBeGreaterThan(180);
  });
});
