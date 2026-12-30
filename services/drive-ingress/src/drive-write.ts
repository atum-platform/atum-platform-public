import { randomUUID } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import type { DriveIngressConfig, UploadLedger } from "./ingress.ts";
import {
  openCloudDriveWriteProvider,
  type DriveWriteProvider,
  type EvidenceReadResult,
} from "./drive-write-provider.ts";
import {
  buildFinalLeaf,
  computeLeafKeyHex,
  DRIVE_WRITE_CONTRACT,
  DRIVE_WRITE_LIMITS,
  DRIVE_WRITE_PREFIX,
  DriveWriteRefusal,
  foldLeafName,
  FROZEN_TEMPLATES,
  isPersonalNodeId,
  isUuid,
  MOBILE_DRIVE_V2_PROFILE,
  parseOperationIntent,
  personalRootId,
  WRITE_KINDS,
  type CapabilityDocument,
  type CurrentObservation,
  type DriveWriteHandler,
  type DriveWriteRequestContext,
  type DriveWriteRow,
  type DriveWriteStore,
  type OperationDocument,
  type OperationReceipt,
  type ParsedOperationIntent,
  type SettleResult,
  type TransferView,
  type WriteKind,
} from "./drive-write-types.ts";

export interface DriveWriteEngineOptions {
  config: DriveIngressConfig;
  store: DriveWriteStore;
  uploads: UploadLedger;
  provider?: DriveWriteProvider;
  /** Rollout switch: false => `off` mode (capability reports off, POST/transfer 403, GET/DELETE served). */
  enabled: boolean;
  /** Enabled grants (intersection with process-level latch). */
  grants: ReadonlySet<WriteKind>;
  /** Optional canary subject allowlist when `enabled === true`. Absent => all active humans. */
  canarySubjects?: ReadonlySet<string>;
  /** Defer initial snapshot load until explicitly called or first request (useful in startup-race tests). */
  deferSnapshotLoad?: boolean;
  /**
   * Whether an ambiguous SQL `claim` timeout should attempt atomic SQL `invalidateUnclaimed`
   * after seeing `opened`. When false (or when invalidation does not succeed), the ledger hold
   * stays retained in `ambiguous` state per Binding Amendment D. Default: true.
   */
  invalidateOnAmbiguousClaim?: boolean;
  now?: () => number;
  log?: (line: string) => void;
  dispatchWindowMs?: number;
  finalizeWindowMs?: number;
  deadlineMarginMs?: number;
  transferLeaseMs?: number;
  maxBodyBytes?: number;
}

const DEFAULT_DISPATCH_WINDOW_MS = 60_000;
const DEFAULT_FINALIZE_WINDOW_MS = 300_000;
const DEFAULT_DEADLINE_MARGIN_MS = 10_000;
const DEFAULT_TRANSFER_LEASE_MS = 4_000;
const DEFAULT_MAX_JSON_BYTES = 16_384;
const NUMERIC_NONNEG = /^(?:0|[1-9][0-9]{0,15})$/;

function writeJson(
  response: ServerResponse,
  status: number,
  body: unknown,
  extraHeaders: Record<string, string> = {},
): void {
  const payload = JSON.stringify(body);
  response.writeHead(status, {
    "content-type": "application/json",
    "cache-control": "no-store",
    "content-length": String(Buffer.byteLength(payload)),
    ...extraHeaders,
  });
  response.end(payload);
}

function writeRefusal(response: ServerResponse, refusal: DriveWriteRefusal): void {
  const headers: Record<string, string> = { "x-atum-drive-denial": refusal.reason };
  if (refusal.retryAfterSeconds !== undefined) {
    headers["retry-after"] = String(refusal.retryAfterSeconds);
  }
  writeJson(
    response,
    refusal.status,
    { schemaVersion: 1, error: `drive_write_${refusal.status}`, reason: refusal.reason },
    headers,
  );
}

async function readJsonBody(request: IncomingMessage, maxBytes: number): Promise<unknown> {
  const chunks: Buffer[] = [];
  let total = 0;
  for await (const chunk of request) {
    const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    total += buf.byteLength;
    if (total > maxBytes) throw new DriveWriteRefusal(400, "invalid_request");
    chunks.push(buf);
  }
  if (total === 0) throw new DriveWriteRefusal(400, "invalid_request");
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw new DriveWriteRefusal(400, "invalid_request");
  }
}

function buildReceipt(row: DriveWriteRow): OperationReceipt | null {
  if (row.state !== "committed" || !row.nodeId || !row.parentIdAtCreation || !row.publishedAt) return null;
  if (row.kind === "folder") {
    return {
      id: row.nodeId,
      parentIdAtCreation: row.parentIdAtCreation,
      createdAt: row.publishedAt,
    };
  }
  if (row.publishedSize === null || !row.publishedChecksum) return null;
  return {
    id: row.nodeId,
    parentIdAtCreation: row.parentIdAtCreation,
    size: row.publishedSize,
    checksum: row.publishedChecksum,
    publishedAt: row.publishedAt,
  };
}

function toOperationDocument(
  row: DriveWriteRow,
  overrides: {
    transfer?: TransferView | null;
    current?: CurrentObservation | null;
    retryAfterSeconds?: number | null;
    resume?: "repost" | null;
    state?: OperationDocument["state"];
    phase?: OperationDocument["phase"];
    sealed?: boolean;
    reason?: string | null;
  } = {},
): OperationDocument {
  const state = overrides.state ?? row.state;
  const phase = overrides.phase ?? row.phase;
  const sealed = overrides.sealed ?? row.sealed;
  return {
    schemaVersion: 1,
    operationKey: row.operationKey,
    kind: row.kind,
    version: row.version,
    state,
    phase,
    sealed,
    transfer: overrides.transfer ?? null,
    receipt: state === "committed" ? buildReceipt(row) : null,
    current: overrides.current ?? null,
    reason: overrides.reason !== undefined ? overrides.reason : row.reason,
    retryAfterSeconds: overrides.retryAfterSeconds ?? null,
    resume: overrides.resume ?? null,
  };
}

function parseNonNegInt(value: string | string[] | undefined): number | null {
  if (typeof value !== "string" || !NUMERIC_NONNEG.test(value)) return null;
  const n = Number(value);
  return Number.isSafeInteger(n) ? n : null;
}

export function createDriveWriteEngine(options: DriveWriteEngineOptions): DriveWriteHandler {
  const {
    config,
    store,
    uploads,
    enabled,
    grants,
    canarySubjects,
    now = Date.now,
    log = (line: string) => console.warn(line),
    dispatchWindowMs = DEFAULT_DISPATCH_WINDOW_MS,
    finalizeWindowMs = DEFAULT_FINALIZE_WINDOW_MS,
    deadlineMarginMs = DEFAULT_DEADLINE_MARGIN_MS,
    transferLeaseMs = DEFAULT_TRANSFER_LEASE_MS,
    maxBodyBytes = DEFAULT_MAX_JSON_BYTES,
    invalidateOnAmbiguousClaim = true,
  } = options;
  const provider = options.provider ?? openCloudDriveWriteProvider(config, fetch, now);
  const maxUploadBytes = Math.min(config.uploadBudgetBytes ?? DRIVE_WRITE_LIMITS.maxUploadBytes, DRIVE_WRITE_LIMITS.maxUploadBytes);

  // Process-level grant latch: missing seam echo or proof disagreement latches the kind off.
  const latchedOff = new Set<WriteKind>();
  // Per-(subject, operationKey) in-process serialization queues:
  // - `claimLocks`: strictly single-holder same-key `opened -> claim` admission (P1-2)
  // - `transferCancelGates`: prevents non-completing PATCH forwarding bytes after DELETE wins `uploading -> cancelling` (P1-3)
  const claimLocks = new Map<string, Promise<void>>();
  const transferCancelGates = new Map<string, Promise<void>>();

  const withKeyLock = async <T>(
    locks: Map<string, Promise<void>>,
    subject: string,
    operationKey: string,
    fn: () => Promise<T>,
  ): Promise<T> => {
    const lockKey = `${subject}:${operationKey}`;
    const prev = locks.get(lockKey) ?? Promise.resolve();
    let release!: () => void;
    const next = new Promise<void>(resolve => {
      release = resolve;
    });
    const tail = prev.then(() => next);
    locks.set(lockKey, tail);
    await prev;
    try {
      return await fn();
    } finally {
      release();
      if (locks.get(lockKey) === tail) {
        locks.delete(lockKey);
      }
    }
  };

  const isTerminalOrSealed = (row: DriveWriteRow): boolean => row.state !== "pending" || row.sealed;

  /**
   * P1-1: Never release a keyed ledger reservation on a losing `settle` CAS unless
   * the authoritative winning row returned by SQL is ALREADY terminal or sealed.
   */
  const applySettleResult = (
    subject: string,
    operationKey: string,
    settled: SettleResult,
    fallbackRow: DriveWriteRow,
  ): { row: DriveWriteRow; released: boolean } => {
    if (settled.status === "settled") {
      uploads.releaseKeyedByKey(subject, operationKey);
      return { row: settled.row, released: true };
    }
    if (settled.status === "version_conflict" || settled.status === "rejected") {
      if (isTerminalOrSealed(settled.row)) {
        uploads.releaseKeyedByKey(subject, operationKey);
        return { row: settled.row, released: true };
      }
      return { row: settled.row, released: false };
    }
    return { row: fallbackRow, released: false };
  };

  let snapshotLoaded = false;
  let snapshotPromise: Promise<boolean> | null = null;

  const ensureLoaded = async (): Promise<boolean> => {
    if (snapshotLoaded) return true;
    if (snapshotPromise) return snapshotPromise;
    snapshotPromise = (async () => {
      try {
        const rows = await store.liveReservations();
        const ordered = [...rows].sort((a, b) => a.createdAtMs - b.createdAtMs);
        uploads.restoreKeyedReservations(ordered);
        snapshotLoaded = true;
        return true;
      } catch {
        snapshotPromise = null;
        return false;
      }
    })();
    return snapshotPromise;
  };

  if (!options.deferSnapshotLoad) {
    void ensureLoaded();
  }

  const isRolloutOn = (subject: string): boolean => {
    if (!enabled) return false;
    if (canarySubjects && !canarySubjects.has(subject)) return false;
    return true;
  };

  const activeGrantsFor = (subject: string): WriteKind[] => {
    if (!isRolloutOn(subject)) return [];
    return WRITE_KINDS.filter(kind => grants.has(kind) && !latchedOff.has(kind));
  };

  const latchGrantOff = (kind: WriteKind, incident: string): void => {
    latchedOff.add(kind);
    log(`drive_write_incident kind=${kind} reason=${incident} action=grant_latched_off`);
  };

  const verifyTransferLease = async (ctx: DriveWriteRequestContext): Promise<void> => {
    if (performance.now() < ctx.checkedAt + transferLeaseMs) return;
    const ok = await ctx.recheckAuthority();
    if (!ok) throw new DriveWriteRefusal(403, "write_denied");
  };

  const requireSpace = (ctx: DriveWriteRequestContext): { spaceId: string; rootId: string } => {
    const spaceId = ctx.facts.personalSpaceId;
    const rootId = spaceId ? personalRootId(spaceId) : null;
    if (!spaceId || !rootId) throw new DriveWriteRefusal(403, "not_owner");
    return { spaceId, rootId };
  };

  const handleCapability = async (ctx: DriveWriteRequestContext): Promise<void> => {
    const { spaceId, rootId } = requireSpace(ctx);
    const rollout = isRolloutOn(ctx.subject) ? "on" : "off";
    const quota = await provider.readSpaceQuota(ctx.token, spaceId, ctx.abandoned);
    const doc: CapabilityDocument = {
      schemaVersion: 1,
      contract: DRIVE_WRITE_CONTRACT,
      profiles: [MOBILE_DRIVE_V2_PROFILE],
      rollout,
      space: {
        kind: "personal",
        eligible: quota.eligible,
        id: spaceId,
        rootId,
      },
      grants: rollout === "on" && quota.eligible ? activeGrantsFor(ctx.subject) : [],
      templates: {
        document: { extension: "md", version: "md-empty/1" },
        spreadsheet: { extension: "csv", version: "csv-empty/1" },
      },
      limits: {
        maxUploadBytes,
        maxChunkBytes: DRIVE_WRITE_LIMITS.maxChunkBytes,
        maxNameBytes: DRIVE_WRITE_LIMITS.maxNameBytes,
        maxLiveOperations: DRIVE_WRITE_LIMITS.maxLiveOperations,
      },
      quota: {
        state: quota.state,
        remainingBytes: quota.remainingBytes,
      },
      teamSpace: { grants: [] },
    };
    writeJson(ctx.response, 200, doc);
  };

  const settleEvidence = async (
    ctx: DriveWriteRequestContext,
    spaceId: string,
    row: DriveWriteRow,
    evidence: EvidenceReadResult,
  ): Promise<{ row: DriveWriteRow; current: CurrentObservation | null; transientUnknown: boolean }> => {
    if (evidence.status === "unreachable") {
      return { row, current: null, transientUnknown: true };
    }
    if (evidence.status === "processing") {
      return { row, current: null, transientUnknown: false };
    }
    if (evidence.status === "found" && evidence.proof !== null) {
      const proof = evidence.proof;
      const matchesOp = proof.operationKey === row.operationKey;
      const matchesParent = proof.parentIdAtCreation === row.parentId;
      const matchesFile =
        proof.kind === "folder"
          ? row.kind === "folder"
          : row.kind !== "folder" && proof.size === row.declaredLength && proof.checksum === row.checksum;

      if (!matchesOp || !matchesParent || !matchesFile) {
        latchGrantOff(row.kind, "proof_mismatch");
        const sealed = await store.settle(config.issuer, ctx.subject, {
          operationKey: row.operationKey,
          outcome: "unknown_sealed",
          expectedVersion: row.version,
          reason: "proof_mismatch",
        });
        const applied = applySettleResult(ctx.subject, row.operationKey, sealed, row);
        return { row: applied.row, current: null, transientUnknown: false };
      }

      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey: row.operationKey,
        outcome: "committed",
        expectedVersion: row.version,
        nodeId: row.nodeId!,
        parentIdAtCreation: proof.parentIdAtCreation,
        publishedSize: proof.kind === "file" ? proof.size : null,
        publishedChecksum: proof.kind === "file" ? proof.checksum : null,
        publishedAt: proof.kind === "file" ? proof.publishedAt : proof.createdAt,
      });
      const applied = applySettleResult(ctx.subject, row.operationKey, settled, row);
      const current: CurrentObservation = {
        ...evidence.current,
        sameContentAsReceipt:
          proof.kind === "folder"
            ? null
            : evidence.currentChecksum !== null
              ? evidence.currentChecksum === proof.checksum
              : false,
      };
      return { row: applied.row, current, transientUnknown: false };
    }
    // Absent or placeholder without proof (claim is never publication evidence).
    return { row, current: null, transientUnknown: false };
  };

  const handleGetOperation = async (ctx: DriveWriteRequestContext, operationKey: string): Promise<void> => {
    const { spaceId } = requireSpace(ctx);
    let row: DriveWriteRow | null;
    try {
      row = await store.read(config.issuer, ctx.subject, operationKey);
    } catch {
      throw new DriveWriteRefusal(503, "provider_unavailable");
    }
    if (!row) throw new DriveWriteRefusal(404, "operation_not_found");
    if (row.spaceId !== spaceId) throw new DriveWriteRefusal(403, "not_owner");

    // Immutable conflict or failed: return stored row.
    if (row.state === "conflict" || row.state === "failed") {
      uploads.releaseKeyedByKey(ctx.subject, operationKey);
      writeJson(ctx.response, 200, toOperationDocument(row));
      return;
    }

    // Immutable committed: receipt comes solely from stored proof; live `current` is read fresh.
    if (row.state === "committed") {
      uploads.releaseKeyedByKey(ctx.subject, operationKey);
      let current: CurrentObservation | null = null;
      if (row.nodeId) {
        const probe = await provider.readNodeEvidence(ctx.token, spaceId, row.nodeId, row.kind, ctx.abandoned);
        if (probe.status === "found") {
          current = {
            ...probe.current,
            sameContentAsReceipt:
              row.kind === "folder"
                ? null
                : probe.currentChecksum !== null && row.publishedChecksum !== null
                  ? probe.currentChecksum === row.publishedChecksum
                  : false,
          };
        }
      }
      writeJson(ctx.response, 200, toOperationDocument(row, { current }));
      return;
    }

    // Opened or reserved without a provider session: must be resumed via fingerprinted POST.
    if (row.phase === "opened" || (row.phase === "reserved" && !row.transferUrl)) {
      writeJson(ctx.response, 200, toOperationDocument(row, { resume: "repost" }));
      return;
    }

    // Check positive proof by SQL-bound node ID first (even for sealed `unknown`!).
    if (row.nodeId) {
      const evidence = await provider.readNodeEvidence(ctx.token, spaceId, row.nodeId, row.kind, ctx.abandoned);
      if (evidence.status === "unreachable") {
        writeJson(
          ctx.response,
          200,
          toOperationDocument(row, { state: "unknown", sealed: row.sealed, reason: row.sealed ? row.reason : "provider_unreachable" }),
        );
        return;
      }
      if (evidence.status === "processing") {
        writeJson(ctx.response, 200, toOperationDocument(row));
        return;
      }
      if (evidence.status === "found" && evidence.proof !== null) {
        const result = await settleEvidence(ctx, spaceId, row, evidence);
        writeJson(ctx.response, 200, toOperationDocument(result.row, { current: result.current }));
        return;
      }
    }

    // Sealed unknown without positive proof stays sealed unknown (NEVER transitions to failed).
    if (row.sealed) {
      uploads.releaseKeyedByKey(ctx.subject, operationKey);
      writeJson(ctx.response, 200, toOperationDocument(row));
      return;
    }

    const currentTime = now();

    if (row.phase === "dispatched") {
      if (row.dispatchDeadlineMs !== null && currentTime > row.dispatchDeadlineMs + deadlineMarginMs) {
        const sealed = await store.settle(config.issuer, ctx.subject, {
          operationKey,
          outcome: "unknown_sealed",
          expectedVersion: row.version,
          reason: "deadline_elapsed",
        });
        const applied = applySettleResult(ctx.subject, operationKey, sealed, row);
        writeJson(ctx.response, 200, toOperationDocument(applied.row));
        return;
      }
      writeJson(ctx.response, 200, toOperationDocument(row));
      return;
    }

    if (row.phase === "finalizing") {
      if (row.finalizeDeadlineMs !== null && currentTime > row.finalizeDeadlineMs + deadlineMarginMs) {
        const sealed = await store.settle(config.issuer, ctx.subject, {
          operationKey,
          outcome: "unknown_sealed",
          expectedVersion: row.version,
          reason: "deadline_elapsed",
        });
        const applied = applySettleResult(ctx.subject, operationKey, sealed, row);
        writeJson(ctx.response, 200, toOperationDocument(applied.row));
        return;
      }
      // Report true provider offset if session still alive so client may send remainder under same claim.
      let transfer: TransferView | null = null;
      if (row.transferUrl) {
        const head = await provider.headTusSession(ctx.token, row.transferUrl, ctx.abandoned);
        if (head.status === "alive") {
          transfer = {
            offset: head.offset,
            length: row.declaredLength,
            expiresAt: head.expiresAt ?? new Date(row.finalizeDeadlineMs ?? currentTime + finalizeWindowMs).toISOString(),
          };
        }
      }
      writeJson(ctx.response, 200, toOperationDocument(row, { transfer }));
      return;
    }

    if (row.phase === "uploading") {
      if (row.sessionDeadlineMs !== null && currentTime > row.sessionDeadlineMs + deadlineMarginMs) {
        const settled = await store.settle(config.issuer, ctx.subject, {
          operationKey,
          outcome: "failed",
          expectedVersion: row.version,
          ground: "no_finish_possible",
          reason: "expired",
        });
        const applied = applySettleResult(ctx.subject, operationKey, settled, row);
        writeJson(ctx.response, 200, toOperationDocument(applied.row));
        return;
      }
      if (!row.transferUrl) {
        writeJson(ctx.response, 200, toOperationDocument(row));
        return;
      }
      const head = await provider.headTusSession(ctx.token, row.transferUrl, ctx.abandoned);
      if (head.status === "unreachable") {
        writeJson(
          ctx.response,
          200,
          toOperationDocument(row, { state: "unknown", sealed: false, reason: "provider_unreachable" }),
        );
        return;
      }
      if (head.status === "gone") {
        const settled = await store.settle(config.issuer, ctx.subject, {
          operationKey,
          outcome: "failed",
          expectedVersion: row.version,
          ground: "no_finish_possible",
          reason: "upload_lost",
        });
        const applied = applySettleResult(ctx.subject, operationKey, settled, row);
        writeJson(ctx.response, 200, toOperationDocument(applied.row));
        return;
      }
      const expiresAt = head.expiresAt ?? new Date(row.sessionDeadlineMs ?? currentTime + 24 * 3_600_000).toISOString();
      writeJson(
        ctx.response,
        200,
        toOperationDocument(row, {
          transfer: { offset: head.offset, length: row.declaredLength, expiresAt },
        }),
      );
      return;
    }

    if (row.phase === "cancelling") {
      const terminated = row.transferUrl
        ? await provider.terminateTusSession(ctx.token, row.transferUrl, ctx.abandoned)
        : true;
      if (terminated) {
        const settled = await store.settle(config.issuer, ctx.subject, {
          operationKey,
          outcome: "failed",
          expectedVersion: row.version,
          ground: "no_finish_possible",
          reason: "cancelled",
        });
        const applied = applySettleResult(ctx.subject, operationKey, settled, row);
        writeJson(ctx.response, 200, toOperationDocument(applied.row));
        return;
      }
      if (row.sessionDeadlineMs !== null && currentTime > row.sessionDeadlineMs + deadlineMarginMs) {
        const settled = await store.settle(config.issuer, ctx.subject, {
          operationKey,
          outcome: "failed",
          expectedVersion: row.version,
          ground: "no_finish_possible",
          reason: "expired",
        });
        const applied = applySettleResult(ctx.subject, operationKey, settled, row);
        writeJson(ctx.response, 200, toOperationDocument(applied.row));
        return;
      }
      writeJson(ctx.response, 200, toOperationDocument(row));
      return;
    }

    writeJson(ctx.response, 200, toOperationDocument(row));
  };

  const handleDeleteOperation = async (ctx: DriveWriteRequestContext, operationKey: string): Promise<void> => {
    const { spaceId } = requireSpace(ctx);
    let row: DriveWriteRow | null;
    try {
      row = await store.read(config.issuer, ctx.subject, operationKey);
    } catch {
      throw new DriveWriteRefusal(503, "provider_unavailable");
    }
    if (!row) throw new DriveWriteRefusal(404, "operation_not_found");
    if (row.spaceId !== spaceId) throw new DriveWriteRefusal(403, "not_owner");

    // Once finalizing, dispatched, committed, conflict, failed, or sealed: cancel is refused, document returned.
    if (
      row.state !== "pending" ||
      row.phase === "finalizing" ||
      row.phase === "dispatched"
    ) {
      writeJson(ctx.response, 200, toOperationDocument(row));
      return;
    }

    if (row.phase === "opened" || row.phase === "reserved") {
      if (row.transferUrl) {
        await provider.terminateTusSession(ctx.token, row.transferUrl, ctx.abandoned);
      }
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey,
        outcome: "failed",
        expectedVersion: row.version,
        ground: "no_finish_possible",
        reason: "cancelled",
      });
      if (settled.status === "settled" || settled.status === "version_conflict" || settled.status === "rejected") {
        const applied = applySettleResult(ctx.subject, operationKey, settled, row);
        writeJson(ctx.response, 200, toOperationDocument(applied.row));
        return;
      }
      throw new DriveWriteRefusal(503, "provider_unavailable");
    }

    // P1-3: Serialize `uploading -> cancelling` CAS through per-key transferCancelGates so any
    // non-completing PATCH finishing body buffering sees `cancelling` and forwards 0 bytes!
    const cancelledRow = await withKeyLock(transferCancelGates, ctx.subject, operationKey, async (): Promise<DriveWriteRow | null> => {
      const latest = await store.read(config.issuer, ctx.subject, operationKey);
      if (!latest) return null;
      if (latest.state !== "pending" || latest.phase === "finalizing" || latest.phase === "dispatched") {
        return latest;
      }
      if (latest.phase === "uploading") {
        const adv = await store.advance(config.issuer, ctx.subject, {
          operationKey,
          expectedVersion: latest.version,
          step: "cancel",
        });
        if (adv.status === "version_conflict" || adv.status === "invalid_phase") return adv.row;
        if (adv.status !== "advanced") throw new DriveWriteRefusal(503, "provider_unavailable");
        return adv.row;
      }
      return latest;
    });
    if (!cancelledRow) throw new DriveWriteRefusal(404, "operation_not_found");
    if (cancelledRow.phase !== "cancelling") {
      writeJson(ctx.response, 200, toOperationDocument(cancelledRow));
      return;
    }

    // Phase is now `cancelling`: terminate provider session and settle `failed: cancelled` on confirmation.
    const terminated = cancelledRow.transferUrl
      ? await provider.terminateTusSession(ctx.token, cancelledRow.transferUrl, ctx.abandoned)
      : true;
    if (terminated) {
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey,
        outcome: "failed",
        expectedVersion: cancelledRow.version,
        ground: "no_finish_possible",
        reason: "cancelled",
      });
      const applied = applySettleResult(ctx.subject, operationKey, settled, cancelledRow);
      writeJson(ctx.response, 200, toOperationDocument(applied.row));
      return;
    }
    writeJson(ctx.response, 200, toOperationDocument(cancelledRow));
  };

  const dispatchFolder = async (
    ctx: DriveWriteRequestContext,
    spaceId: string,
    row: DriveWriteRow,
    finalLeaf: string,
    created: boolean,
  ): Promise<void> => {
    if (!row.nodeId) throw new DriveWriteRefusal(503, "provider_unavailable");
    const deadlineMs = now() + dispatchWindowMs;
    const adv = await store.advance(config.issuer, ctx.subject, {
      operationKey: row.operationKey,
      expectedVersion: row.version,
      step: "dispatch",
      dispatchDeadlineMs: deadlineMs,
    });
    if (adv.status === "version_conflict" || adv.status === "invalid_phase") {
      writeJson(ctx.response, 200, toOperationDocument(adv.row));
      return;
    }
    if (adv.status !== "advanced") throw new DriveWriteRefusal(503, "provider_unavailable");
    const dispatched = adv.row;

    const mkcol = await provider.createFolder(
      ctx.token,
      row.parentId,
      finalLeaf,
      row.operationKey,
      row.nodeId,
      Math.floor(deadlineMs / 1000),
      ctx.abandoned,
    );

    if (mkcol.status === "created") {
      // P1-5: Populate folder receipt STRICTLY from the provider's creation proof (inline or via by-ID read).
      // Never copy parentIdAtCreation from the request or substitute ingress Date.now() for createdAt!
      if (mkcol.proof !== null) {
        if (mkcol.proof.operationKey !== row.operationKey || mkcol.proof.parentIdAtCreation !== row.parentId) {
          latchGrantOff("folder", "proof_mismatch");
          const sealed = await store.settle(config.issuer, ctx.subject, {
            operationKey: row.operationKey,
            outcome: "unknown_sealed",
            expectedVersion: dispatched.version,
            reason: "proof_mismatch",
          });
          const applied = applySettleResult(ctx.subject, row.operationKey, sealed, dispatched);
          writeJson(ctx.response, 200, toOperationDocument(applied.row));
          return;
        }
        const settled = await store.settle(config.issuer, ctx.subject, {
          operationKey: row.operationKey,
          outcome: "committed",
          expectedVersion: dispatched.version,
          nodeId: row.nodeId,
          parentIdAtCreation: mkcol.proof.parentIdAtCreation,
          publishedSize: null,
          publishedChecksum: null,
          publishedAt: mkcol.proof.createdAt,
        });
        const applied = applySettleResult(ctx.subject, row.operationKey, settled, dispatched);
        writeJson(ctx.response, created && applied.row.state === "committed" ? 201 : 200, toOperationDocument(applied.row));
        return;
      }

      // Echo-only 201 without inline creation proof: read provider's creation proof by node ID F before committing!
      const evidence = await provider.readNodeEvidence(ctx.token, spaceId, row.nodeId, "folder", ctx.abandoned);
      if (evidence.status === "found" && evidence.proof !== null) {
        const result = await settleEvidence(ctx, spaceId, dispatched, evidence);
        writeJson(
          ctx.response,
          created && result.row.state === "committed" ? 201 : 200,
          toOperationDocument(result.row, { current: result.current }),
        );
        return;
      }

      // No creation proof observed yet: stay pending / dispatched (never fabricate createdAt or parentIdAtCreation).
      writeJson(ctx.response, 202, toOperationDocument(dispatched));
      return;
    }

    if (mkcol.status === "conflict") {
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey: row.operationKey,
        outcome: "conflict",
        expectedVersion: dispatched.version,
        ground: "authoritative_refusal",
        reason: "name_taken",
      });
      const applied = applySettleResult(ctx.subject, row.operationKey, settled, dispatched);
      writeJson(ctx.response, 200, toOperationDocument(applied.row));
      return;
    }

    if (mkcol.status === "stale_parent" || mkcol.status === "quota_exceeded") {
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey: row.operationKey,
        outcome: "failed",
        expectedVersion: dispatched.version,
        ground: "authoritative_refusal",
        reason: mkcol.status,
      });
      const applied = applySettleResult(ctx.subject, row.operationKey, settled, dispatched);
      writeJson(ctx.response, 200, toOperationDocument(applied.row));
      return;
    }

    if (mkcol.status === "missing_echo") {
      latchGrantOff("folder", "missing_echo");
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey: row.operationKey,
        outcome: "unknown_sealed",
        expectedVersion: dispatched.version,
        reason: "missing_echo",
      });
      const applied = applySettleResult(ctx.subject, row.operationKey, settled, dispatched);
      writeJson(ctx.response, 200, toOperationDocument(applied.row));
      return;
    }

    // Timeout / 5xx / ambiguous: stays pending / dispatched.
    writeJson(ctx.response, 202, toOperationDocument(dispatched));
  };

  const ensureUploadSessionAndBind = async (
    ctx: DriveWriteRequestContext,
    spaceId: string,
    row: DriveWriteRow,
    finalLeaf: string,
  ): Promise<{ row: DriveWriteRow; terminal: boolean }> => {
    let current = row;
    if (!current.transferUrl) {
      if (!current.checksum || current.declaredLength < 1) {
        throw new DriveWriteRefusal(503, "provider_unavailable");
      }
      const created = await provider.createTusSession(
        ctx.token,
        current.parentId,
        finalLeaf,
        current.declaredLength,
        current.checksum,
        ctx.abandoned,
      );
      if (created.status === "conflict") {
        const settled = await store.settle(config.issuer, ctx.subject, {
          operationKey: current.operationKey,
          outcome: "conflict",
          expectedVersion: current.version,
          ground: "no_finish_possible",
          reason: "name_taken",
        });
        const applied = applySettleResult(ctx.subject, current.operationKey, settled, current);
        return { row: applied.row, terminal: isTerminalOrSealed(applied.row) };
      }
      if (created.status === "stale_parent" || created.status === "quota_exceeded") {
        const settled = await store.settle(config.issuer, ctx.subject, {
          operationKey: current.operationKey,
          outcome: "failed",
          expectedVersion: current.version,
          ground: "no_finish_possible",
          reason: created.status,
        });
        const applied = applySettleResult(ctx.subject, current.operationKey, settled, current);
        return { row: applied.row, terminal: isTerminalOrSealed(applied.row) };
      }
      if (created.status !== "created") throw new DriveWriteRefusal(503, "provider_unavailable");

      const advSession = await store.advance(config.issuer, ctx.subject, {
        operationKey: current.operationKey,
        expectedVersion: current.version,
        step: "session",
        transferUrl: created.transferUrl,
      });
      if (advSession.status === "version_conflict" || advSession.status === "invalid_phase") {
        current = advSession.row;
      } else if (advSession.status === "advanced") {
        current = advSession.row;
      } else {
        throw new DriveWriteRefusal(503, "provider_unavailable");
      }
    }

    if (current.phase !== "reserved" || !current.transferUrl) {
      return { row: current, terminal: current.state !== "pending" };
    }

    // Body-less HEAD bind with X-Atum-Create BEFORE any content byte is forwarded!
    const bindDeadlineEpochSec = Math.floor((now() + 24 * 3_600_000) / 1000);
    const bound = await provider.bindTusSession(
      ctx.token,
      spaceId,
      current.transferUrl,
      current.operationKey,
      bindDeadlineEpochSec,
      ctx.abandoned,
    );

    if (bound.status === "conflict") {
      await provider.terminateTusSession(ctx.token, current.transferUrl, ctx.abandoned);
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey: current.operationKey,
        outcome: "conflict",
        expectedVersion: current.version,
        ground: "no_finish_possible",
        reason: "name_taken",
      });
      const applied = applySettleResult(ctx.subject, current.operationKey, settled, current);
      return { row: applied.row, terminal: isTerminalOrSealed(applied.row) };
    }

    if (bound.status === "missing_echo") {
      await provider.terminateTusSession(ctx.token, current.transferUrl, ctx.abandoned);
      latchGrantOff(current.kind, "missing_echo");
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey: current.operationKey,
        outcome: "failed",
        expectedVersion: current.version,
        ground: "no_finish_possible",
        reason: "provider_unqualified",
      });
      const applied = applySettleResult(ctx.subject, current.operationKey, settled, current);
      return { row: applied.row, terminal: isTerminalOrSealed(applied.row) };
    }

    if (bound.status !== "bound") throw new DriveWriteRefusal(503, "provider_unavailable");

    const advBind = await store.advance(config.issuer, ctx.subject, {
      operationKey: current.operationKey,
      expectedVersion: current.version,
      step: "bind",
      nodeId: bound.nodeId,
      providerSessionId: bound.providerSessionId,
      sessionDeadlineMs: bound.sessionDeadlineMs,
    });
    if (advBind.status === "advanced") return { row: advBind.row, terminal: false };
    if (advBind.status === "version_conflict" || advBind.status === "invalid_phase") {
      return { row: advBind.row, terminal: advBind.row.state !== "pending" };
    }
    throw new DriveWriteRefusal(503, "provider_unavailable");
  };

  const finishTemplateUpload = async (
    ctx: DriveWriteRequestContext,
    spaceId: string,
    row: DriveWriteRow,
    created: boolean,
  ): Promise<void> => {
    if (row.kind !== "document" && row.kind !== "spreadsheet") throw new DriveWriteRefusal(503, "provider_unavailable");
    const template = FROZEN_TEMPLATES[row.kind];
    if (!row.transferUrl || !row.nodeId) throw new DriveWriteRefusal(503, "provider_unavailable");

    // Binding Amendment D: require live keyed reservation before forwarding template bytes!
    const ledgerCheck = uploads.requireKeyedReservation(ctx.subject, row.operationKey, row.declaredLength);
    if (ledgerCheck.status === "held") {
      throw new DriveWriteRefusal(429, "too_many_uploads", ledgerCheck.retryAfterSeconds);
    }

    let finalizingRow = row;
    // P1-4: ONLY the single request that wins the `uploading -> finalizing` CAS may record an
    // authoritative refusal directly from its immediate provider response. Replays that find the
    // row ALREADY in `finalizing` (including after restart) NEVER settle `failed` or `conflict`.
    let wonFinalizeCas = false;
    if (finalizingRow.phase === "uploading") {
      const finalizeDeadlineMs = now() + finalizeWindowMs;
      const adv = await store.advance(config.issuer, ctx.subject, {
        operationKey: finalizingRow.operationKey,
        expectedVersion: finalizingRow.version,
        step: "finalize",
        finalizeDeadlineMs,
      });
      if (adv.status === "version_conflict" || adv.status === "invalid_phase") {
        writeJson(ctx.response, 200, toOperationDocument(adv.row));
        return;
      }
      if (adv.status !== "advanced") throw new DriveWriteRefusal(503, "provider_unavailable");
      finalizingRow = adv.row;
      wonFinalizeCas = true;
    }

    if (finalizingRow.phase !== "finalizing") {
      writeJson(ctx.response, 200, toOperationDocument(finalizingRow));
      return;
    }

    if (!wonFinalizeCas) {
      const existingEvidence = await provider.readNodeEvidence(ctx.token, spaceId, finalizingRow.nodeId!, finalizingRow.kind, ctx.abandoned);
      if (existingEvidence.status === "found" && existingEvidence.proof !== null) {
        const result = await settleEvidence(ctx, spaceId, finalizingRow, existingEvidence);
        writeJson(ctx.response, 200, toOperationDocument(result.row, { current: result.current }));
        return;
      }
      const head = await provider.headTusSession(ctx.token, finalizingRow.transferUrl!, ctx.abandoned);
      if (head.status !== "alive" || head.offset >= template.byteLength) {
        writeJson(ctx.response, 202, toOperationDocument(finalizingRow));
        return;
      }
    }

    const finalizeDeadlineEpochSec = Math.floor((finalizingRow.finalizeDeadlineMs ?? now() + finalizeWindowMs) / 1000);
    const patch = await provider.patchTusChunk(
      ctx.token,
      finalizingRow.transferUrl!,
      0,
      template.bytes,
      template.byteLength,
      { operationKey: finalizingRow.operationKey, finalizeDeadlineEpochSec },
      ctx.abandoned,
    );

    if (wonFinalizeCas && patch.status === "conflict") {
      await provider.terminateTusSession(ctx.token, finalizingRow.transferUrl!, ctx.abandoned);
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey: finalizingRow.operationKey,
        outcome: "conflict",
        expectedVersion: finalizingRow.version,
        ground: "authoritative_refusal",
        reason: "name_taken",
      });
      const applied = applySettleResult(ctx.subject, finalizingRow.operationKey, settled, finalizingRow);
      writeJson(ctx.response, 200, toOperationDocument(applied.row));
      return;
    }

    if (
      wonFinalizeCas &&
      (patch.status === "stale_parent" || patch.status === "quota_exceeded" || patch.status === "checksum_mismatch")
    ) {
      await provider.terminateTusSession(ctx.token, finalizingRow.transferUrl!, ctx.abandoned);
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey: finalizingRow.operationKey,
        outcome: "failed",
        expectedVersion: finalizingRow.version,
        ground: "authoritative_refusal",
        reason: patch.status,
      });
      const applied = applySettleResult(ctx.subject, finalizingRow.operationKey, settled, finalizingRow);
      writeJson(ctx.response, 200, toOperationDocument(applied.row));
      return;
    }

    if (patch.status === "ok" && patch.offset === template.byteLength) {
      const evidence = await provider.readNodeEvidence(ctx.token, spaceId, finalizingRow.nodeId!, finalizingRow.kind, ctx.abandoned);
      if (evidence.status === "found" && evidence.proof !== null) {
        const result = await settleEvidence(ctx, spaceId, finalizingRow, evidence);
        writeJson(ctx.response, created && result.row.state === "committed" ? 201 : 200, toOperationDocument(result.row, { current: result.current }));
        return;
      }
      writeJson(ctx.response, 202, toOperationDocument(finalizingRow));
      return;
    }

    // Ambiguous / timeout / replay refusal: stays finalizing; evidence or deadline seals unknown.
    writeJson(ctx.response, 202, toOperationDocument(finalizingRow));
  };

  const handlePostOperation = async (ctx: DriveWriteRequestContext): Promise<void> => {
    if (!isRolloutOn(ctx.subject)) throw new DriveWriteRefusal(403, "rollout_withdrawn");
    const loaded = await ensureLoaded();
    if (!loaded) throw new DriveWriteRefusal(503, "drive_write_starting");

    const { spaceId } = requireSpace(ctx);
    const rawKey = ctx.request.headers["atum-operation-key"];
    const operationKey = typeof rawKey === "string" ? rawKey.trim() : "";
    if (!isUuid(operationKey)) throw new DriveWriteRefusal(400, "invalid_operation_key");

    const rawBody = await readJsonBody(ctx.request, maxBodyBytes);
    const intent: ParsedOperationIntent = parseOperationIntent(rawBody, maxUploadBytes);

    // Personal-space-only auth (§7): Team Space or foreign space ID is strictly refused BEFORE SQL/provider!
    if (!isPersonalNodeId(spaceId, intent.parentId)) {
      throw new DriveWriteRefusal(403, "not_owner");
    }

    if (!grants.has(intent.kind) || latchedOff.has(intent.kind)) {
      throw new DriveWriteRefusal(403, "grant_disabled");
    }

    // Step 2 (§4.3): SQL open (uncharged intent) BEFORE any mutable check!
    let openResult;
    try {
      openResult = await store.open(config.issuer, ctx.subject, {
        operationKey,
        fingerprintHex: intent.fingerprintHex,
        kind: intent.kind,
        spaceId,
        parentId: intent.parentId,
        onConflict: intent.onConflict,
        declaredLength: intent.byteLength,
        checksum: intent.checksum,
        templateVersion: intent.templateVersion,
      });
    } catch {
      throw new DriveWriteRefusal(503, "provider_unavailable");
    }

    if (openResult.status === "key_reused") throw new DriveWriteRefusal(409, "operation_key_reused");
    if (openResult.status === "too_many_intents") throw new DriveWriteRefusal(429, "too_many_operations", 30);
    if (openResult.status === "suspended") throw new DriveWriteRefusal(403, "write_denied");

    let row = openResult.row;
    const created = openResult.created;

    // Step 3: Only for an `opened` intent, check parent, complete listing, suffix, quota, then synchronous hold + SQL claim.
    // P1-2: Serialize same-key claim admission behind a per-key mutex so two concurrent same-key POSTs
    // NEVER race on SQL `claim` or share a ledger hold token that a delayed refusal on attempt 1 could release!
    if (row.phase === "opened") {
      let earlyTerminalRow: DriveWriteRow | null = null;
      await withKeyLock(claimLocks, ctx.subject, operationKey, async () => {
        const fresh = await store.read(config.issuer, ctx.subject, operationKey);
        if (!fresh) throw new DriveWriteRefusal(503, "provider_unavailable");
        row = fresh;
        if (row.phase !== "opened") {
          if (isTerminalOrSealed(row)) earlyTerminalRow = row;
          return;
        }

        const parentList = await provider.verifyParentAndList(ctx.token, spaceId, intent.parentId, ctx.abandoned);
        if (parentList.status === "stale_parent") throw new DriveWriteRefusal(404, "stale_parent");
        if (parentList.status !== "ok") throw new DriveWriteRefusal(503, "provider_unavailable");

        const foldedIncumbents = new Set(parentList.childNames.map(foldLeafName));
        let chosenSuffix: number | null = null;
        let chosenLeaf = buildFinalLeaf(intent.kind, intent.name, null);
        if (!chosenLeaf) throw new DriveWriteRefusal(400, "invalid_name");

        if (foldedIncumbents.has(foldLeafName(chosenLeaf))) {
          if (intent.onConflict === "fail") throw new DriveWriteRefusal(409, "name_taken");
          let found: { n: number; leaf: string } | null = null;
          for (let n = 2; n <= DRIVE_WRITE_LIMITS.maxKeepBothSuffix; n += 1) {
            const candidate = buildFinalLeaf(intent.kind, intent.name, n);
            if (!candidate) break;
            if (!foldedIncumbents.has(foldLeafName(candidate))) {
              found = { n, leaf: candidate };
              break;
            }
          }
          if (!found) throw new DriveWriteRefusal(409, "name_taken");
          chosenSuffix = found.n;
          chosenLeaf = found.leaf;
        }

        const quota = await provider.readSpaceQuota(ctx.token, spaceId, ctx.abandoned);
        if (!quota.eligible) throw new DriveWriteRefusal(403, "write_denied");
        if (quota.state === "finite" && quota.remainingBytes !== null && intent.byteLength > quota.remainingBytes) {
          throw new DriveWriteRefusal(507, "quota_exceeded");
        }

        const leafKeyHex = computeLeafKeyHex(intent.parentId, chosenLeaf);
        const folderNodeId = intent.kind === "folder" ? `${spaceId}!${randomUUID()}` : null;

        // Binding Amendment D + P1-2: synchronously hold combined capacity BEFORE awaiting SQL `claim`!
        const holdAttempt = uploads.acquireClaimHold(ctx.subject, operationKey, intent.byteLength);
        if (holdAttempt.status === "over_budget") {
          throw new DriveWriteRefusal(429, "too_many_uploads", holdAttempt.retryAfterSeconds);
        }
        if (holdAttempt.status === "already_held") {
          // A live (e.g. unresolved ambiguous) hold already exists for this key while row is still `opened`:
          // NEVER issue a racing second SQL `claim` against it! Re-read once; if still opened, fail closed.
          const latest = await store.read(config.issuer, ctx.subject, operationKey);
          if (latest && latest.phase !== "opened") {
            row = latest;
            if (isTerminalOrSealed(latest)) {
              uploads.releaseKeyedByKey(ctx.subject, operationKey);
              earlyTerminalRow = latest;
            } else {
              uploads.promoteKeyedHold(ctx.subject, operationKey);
            }
            return;
          }
          throw new DriveWriteRefusal(503, "provider_unavailable");
        }
        const holdToken: symbol = holdAttempt.token;

        let claimResult;
        try {
          claimResult = await store.claim(config.issuer, ctx.subject, {
            operationKey,
            expectedVersion: row.version,
            suffixN: chosenSuffix,
            leafKeyHex,
            folderNodeId,
            budgetBytes: uploads.budget,
            providerRemainingBytes: quota.state === "finite" ? quota.remainingBytes : null,
          });
        } catch {
          // Binding Amendment D — AMBIGUOUS CLAIM HOLD RETENTION:
          // Retain the synchronous hold! NEVER release on a plain negative read seeing `opened`!
          uploads.markKeyedAmbiguous(ctx.subject, operationKey, holdToken);
          try {
            const reconciled = await store.read(config.issuer, ctx.subject, operationKey);
            if (reconciled && reconciled.phase !== "opened") {
              if (isTerminalOrSealed(reconciled)) {
                uploads.releaseKeyedByKey(ctx.subject, operationKey);
                earlyTerminalRow = reconciled;
                return;
              }
              // The claim DID commit! Promote the hold and continue from the committed row.
              uploads.promoteKeyedHold(ctx.subject, operationKey, holdToken);
              row = reconciled;
              claimResult = { status: "claimed" as const, row: reconciled };
            } else if (reconciled && reconciled.phase === "opened" && invalidateOnAmbiguousClaim) {
              // ONLY release if SQL atomically invalidates the unclaimed `opened` row version!
              const invalidated = await store.invalidateUnclaimed(
                config.issuer,
                ctx.subject,
                operationKey,
                reconciled.version,
              );
              if (invalidated.status === "invalidated") {
                uploads.releaseKeyedHold(ctx.subject, operationKey, holdToken);
              } else if (invalidated.status === "version_conflict") {
                if (isTerminalOrSealed(invalidated.row)) {
                  uploads.releaseKeyedByKey(ctx.subject, operationKey);
                  earlyTerminalRow = invalidated.row;
                  return;
                }
                if (invalidated.row.phase !== "opened") {
                  uploads.promoteKeyedHold(ctx.subject, operationKey, holdToken);
                  row = invalidated.row;
                  claimResult = { status: "claimed" as const, row: invalidated.row };
                }
              }
            }
          } catch {
            // Reconciliation failed: hold stays retained in `ambiguous` state.
          }
          if (!claimResult) {
            throw new DriveWriteRefusal(503, "provider_unavailable");
          }
        }

        if (claimResult.status === "name_taken") {
          uploads.releaseKeyedHold(ctx.subject, operationKey, holdToken);
          throw new DriveWriteRefusal(409, "name_taken");
        }
        if (claimResult.status === "too_many_operations") {
          uploads.releaseKeyedHold(ctx.subject, operationKey, holdToken);
          throw new DriveWriteRefusal(429, "too_many_uploads", 30);
        }
        if (claimResult.status === "quota_exceeded") {
          uploads.releaseKeyedHold(ctx.subject, operationKey, holdToken);
          throw new DriveWriteRefusal(507, "quota_exceeded");
        }
        if (claimResult.status === "suspended") {
          uploads.releaseKeyedHold(ctx.subject, operationKey, holdToken);
          throw new DriveWriteRefusal(403, "write_denied");
        }
        if (claimResult.status === "version_conflict") {
          row = claimResult.row;
          if (isTerminalOrSealed(row)) {
            uploads.releaseKeyedHold(ctx.subject, operationKey, holdToken);
            uploads.releaseKeyedByKey(ctx.subject, operationKey);
            earlyTerminalRow = row;
          } else if (row.phase !== "opened") {
            uploads.promoteKeyedHold(ctx.subject, operationKey, holdToken);
          } else {
            uploads.releaseKeyedHold(ctx.subject, operationKey, holdToken);
          }
        } else {
          row = claimResult.row;
          uploads.promoteKeyedHold(ctx.subject, operationKey, holdToken);
        }
      });

      if (earlyTerminalRow) {
        writeJson(ctx.response, 200, toOperationDocument(earlyTerminalRow));
        return;
      }
    }

    // Final or sealed row: return idempotently without re-dispatching.
    if (row.state !== "pending" || row.sealed) {
      uploads.releaseKeyedByKey(ctx.subject, operationKey);
      writeJson(ctx.response, 200, toOperationDocument(row));
      return;
    }

    // Binding Amendment D: EVERY dispatch (including replay of an already-`reserved` key)
    // MUST hold a live keyed ledger reservation; if missing, apply exact startup fit-or-hold rule!
    const reservation = uploads.requireKeyedReservation(ctx.subject, operationKey, row.declaredLength);
    if (reservation.status === "held") {
      throw new DriveWriteRefusal(429, "too_many_uploads", reservation.retryAfterSeconds);
    }

    // Reconstruct final leaf strictly from replayed request + SQL-stored suffix (never recomputed).
    const finalLeaf = buildFinalLeaf(intent.kind, intent.name, row.suffixN);
    if (!finalLeaf) throw new DriveWriteRefusal(400, "invalid_name");

    if (row.kind === "folder") {
      if (row.phase === "reserved") {
        await dispatchFolder(ctx, spaceId, row, finalLeaf, created);
        return;
      }
      // Already dispatched: return current state (never re-dispatch!).
      writeJson(ctx.response, 200, toOperationDocument(row));
      return;
    }

    // File upload or template write:
    if (row.phase === "reserved") {
      const bound = await ensureUploadSessionAndBind(ctx, spaceId, row, finalLeaf);
      row = bound.row;
      if (bound.terminal) {
        writeJson(ctx.response, 200, toOperationDocument(row));
        return;
      }
    }

    if (row.kind === "document" || row.kind === "spreadsheet") {
      await finishTemplateUpload(ctx, spaceId, row, created);
      return;
    }

    // Upload in `uploading` or `finalizing`: report current transfer offset (never leak transferUrl!).
    let transfer: TransferView | null = null;
    if (row.transferUrl && (row.phase === "uploading" || row.phase === "finalizing")) {
      const head = await provider.headTusSession(ctx.token, row.transferUrl, ctx.abandoned);
      const offset = head.status === "alive" ? head.offset : 0;
      const expiresAt =
        (head.status === "alive" ? head.expiresAt : null) ??
        new Date(row.sessionDeadlineMs ?? now() + 24 * 3_600_000).toISOString();
      transfer = { offset, length: row.declaredLength, expiresAt };
    }
    writeJson(ctx.response, created ? 201 : 200, toOperationDocument(row, { transfer }));
  };

  const handleTransfer = async (ctx: DriveWriteRequestContext, operationKey: string): Promise<void> => {
    if (!isRolloutOn(ctx.subject)) throw new DriveWriteRefusal(403, "rollout_withdrawn");
    const loaded = await ensureLoaded();
    if (!loaded) throw new DriveWriteRefusal(503, "drive_write_starting");

    const { spaceId } = requireSpace(ctx);
    let row: DriveWriteRow | null;
    try {
      row = await store.read(config.issuer, ctx.subject, operationKey);
    } catch {
      throw new DriveWriteRefusal(503, "provider_unavailable");
    }
    if (!row) throw new DriveWriteRefusal(404, "operation_not_found");
    if (row.spaceId !== spaceId) throw new DriveWriteRefusal(403, "not_owner");
    if (row.kind !== "upload") throw new DriveWriteRefusal(400, "invalid_request");
    if (!row.transferUrl || (row.phase !== "uploading" && row.phase !== "finalizing")) {
      throw new DriveWriteRefusal(409, "invalid_request");
    }

    // Binding Amendment D: require live keyed reservation BEFORE forwarding ANY byte!
    const reservation = uploads.requireKeyedReservation(ctx.subject, operationKey, row.declaredLength);
    if (reservation.status === "held") {
      throw new DriveWriteRefusal(429, "too_many_uploads", reservation.retryAfterSeconds);
    }

    await verifyTransferLease(ctx);

    if (ctx.method === "HEAD") {
      const head = await provider.headTusSession(ctx.token, row.transferUrl, ctx.abandoned);
      if (head.status === "gone") throw new DriveWriteRefusal(404, "operation_not_found");
      if (head.status !== "alive") throw new DriveWriteRefusal(503, "provider_unavailable");
      ctx.response.writeHead(204, {
        "cache-control": "no-store",
        "tus-resumable": "1.0.0",
        "upload-offset": String(head.offset),
        "upload-length": String(row.declaredLength),
      });
      ctx.response.end();
      return;
    }

    // PATCH framing checks (§4.6) before anything is forwarded:
    if (ctx.request.headers["tus-resumable"] !== "1.0.0") {
      throw new DriveWriteRefusal(400, "invalid_chunk");
    }
    const contentType = String(ctx.request.headers["content-type"] ?? "").split(";")[0]!.trim().toLowerCase();
    if (contentType !== "application/offset+octet-stream") {
      throw new DriveWriteRefusal(400, "invalid_chunk");
    }
    // Reject chunked transfer encoding or missing/non-numeric Content-Length with 411!
    if (ctx.request.headers["transfer-encoding"] !== undefined) {
      throw new DriveWriteRefusal(411, "length_required");
    }
    const contentLength = parseNonNegInt(ctx.request.headers["content-length"]);
    if (contentLength === null) {
      throw new DriveWriteRefusal(411, "length_required");
    }
    const offset = parseNonNegInt(ctx.request.headers["upload-offset"]);
    if (offset === null) {
      throw new DriveWriteRefusal(400, "invalid_chunk");
    }
    if (
      contentLength < 1 ||
      contentLength > DRIVE_WRITE_LIMITS.maxChunkBytes ||
      offset + contentLength > row.declaredLength
    ) {
      throw new DriveWriteRefusal(400, "invalid_chunk");
    }

    const completing = offset + contentLength === row.declaredLength;

    // If already finalizing, ensure finalize deadline has not passed.
    if (row.phase === "finalizing" && row.finalizeDeadlineMs !== null && now() > row.finalizeDeadlineMs) {
      throw new DriveWriteRefusal(409, "invalid_request");
    }

    let activeRow = row;
    // P1-4: Only the single completing request that wins the `uploading -> finalizing` CAS may
    // settle an authoritative refusal (`conflict` / `failed`). Any replay that sees `finalizing`
    // (including across restarts) MUST NEVER settle `failed` or `conflict`.
    let wonFinalizeCas = false;
    if (completing && activeRow.phase === "uploading") {
      // §4.6 Claim before completing: CAS `uploading -> finalizing` BEFORE forwarding!
      const finalizeDeadlineMs = now() + finalizeWindowMs;
      const adv = await store.advance(config.issuer, ctx.subject, {
        operationKey,
        expectedVersion: activeRow.version,
        step: "finalize",
        finalizeDeadlineMs,
      });
      if (adv.status === "version_conflict" || adv.status === "invalid_phase") {
        writeJson(ctx.response, 409, toOperationDocument(adv.row));
        return;
      }
      if (adv.status !== "advanced") throw new DriveWriteRefusal(503, "provider_unavailable");
      activeRow = adv.row;
      wonFinalizeCas = true;
    }

    // Buffer bounded chunk (<= 16 MiB) while enforcing 4 s transfer authority lease & exact byte length.
    const bodyChunks: Buffer[] = [];
    let received = 0;
    let lastLeaseCheck = ctx.checkedAt;
    for await (const chunk of ctx.request) {
      if (performance.now() >= lastLeaseCheck + transferLeaseMs) {
        const checkStart = performance.now();
        if (!(await ctx.recheckAuthority())) throw new DriveWriteRefusal(403, "write_denied");
        lastLeaseCheck = checkStart;
      }
      const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
      received += buf.byteLength;
      if (received > contentLength) throw new DriveWriteRefusal(400, "invalid_chunk");
      bodyChunks.push(buf);
    }
    if (received !== contentLength) throw new DriveWriteRefusal(400, "invalid_chunk");
    const payload = Buffer.concat(bodyChunks);

    const finalizeDeadlineEpochSec = Math.floor((activeRow.finalizeDeadlineMs ?? now() + finalizeWindowMs) / 1000);

    // P1-3: For non-completing chunks, re-read authoritative row state inside the per-key
    // `transferCancelGates` IMMEDIATELY BEFORE forwarding bytes so a concurrent DELETE that won
    // `uploading -> cancelling` during body buffering strictly blocks forwarding (0 bytes sent!).
    let patch;
    if (!completing) {
      const gateResult = await withKeyLock(transferCancelGates, ctx.subject, operationKey, async () => {
        const latest = await store.read(config.issuer, ctx.subject, operationKey);
        if (!latest || latest.state !== "pending" || latest.phase !== "uploading" || !latest.transferUrl) {
          return { abortedRow: latest ?? activeRow, patch: null };
        }
        const postBufferHold = uploads.requireKeyedReservation(ctx.subject, operationKey, latest.declaredLength);
        if (postBufferHold.status === "held") {
          throw new DriveWriteRefusal(429, "too_many_uploads", postBufferHold.retryAfterSeconds);
        }
        activeRow = latest;
        const forwarded = await provider.patchTusChunk(
          ctx.token,
          latest.transferUrl,
          offset,
          payload,
          contentLength,
          null,
          ctx.abandoned,
        );
        return { abortedRow: null, patch: forwarded };
      });
      if (gateResult.abortedRow) {
        writeJson(ctx.response, 409, toOperationDocument(gateResult.abortedRow));
        return;
      }
      patch = gateResult.patch!;
    } else {
      patch = await provider.patchTusChunk(
        ctx.token,
        activeRow.transferUrl!,
        offset,
        payload,
        contentLength,
        { operationKey, finalizeDeadlineEpochSec },
        ctx.abandoned,
      );
    }

    if (patch.status === "ok") {
      ctx.response.writeHead(204, {
        "cache-control": "no-store",
        "tus-resumable": "1.0.0",
        "upload-offset": String(patch.offset),
      });
      ctx.response.end();
      return;
    }

    if (patch.status === "offset_mismatch") {
      const extra: Record<string, string> = { "x-atum-drive-denial": "invalid_chunk" };
      if (patch.offset !== null) extra["upload-offset"] = String(patch.offset);
      writeJson(
        ctx.response,
        409,
        { schemaVersion: 1, error: "drive_write_409", reason: "invalid_chunk" },
        extra,
      );
      return;
    }

    if (
      completing &&
      wonFinalizeCas &&
      (patch.status === "conflict" || patch.status === "stale_parent" || patch.status === "quota_exceeded" || patch.status === "checksum_mismatch")
    ) {
      // P1-4: Authoritative refusal ONLY for the single completing request that won the finalize CAS!
      await provider.terminateTusSession(ctx.token, activeRow.transferUrl!, ctx.abandoned);
      if (patch.status === "conflict") {
        const settled = await store.settle(config.issuer, ctx.subject, {
          operationKey,
          outcome: "conflict",
          expectedVersion: activeRow.version,
          ground: "authoritative_refusal",
          reason: "name_taken",
        });
        applySettleResult(ctx.subject, operationKey, settled, activeRow);
        throw new DriveWriteRefusal(409, "name_taken");
      }
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey,
        outcome: "failed",
        expectedVersion: activeRow.version,
        ground: "authoritative_refusal",
        reason: patch.status,
      });
      applySettleResult(ctx.subject, operationKey, settled, activeRow);
      if (patch.status === "quota_exceeded") throw new DriveWriteRefusal(507, "quota_exceeded");
      if (patch.status === "checksum_mismatch") throw new DriveWriteRefusal(400, "checksum_mismatch");
      throw new DriveWriteRefusal(404, "stale_parent");
    }

    if (patch.status === "session_gone" && !completing && activeRow.phase === "uploading") {
      const settled = await store.settle(config.issuer, ctx.subject, {
        operationKey,
        outcome: "failed",
        expectedVersion: activeRow.version,
        ground: "no_finish_possible",
        reason: "upload_lost",
      });
      // P1-1: Never release reservation if winning row is still live (e.g., finalizing)!
      applySettleResult(ctx.subject, operationKey, settled, activeRow);
      throw new DriveWriteRefusal(404, "operation_not_found");
    }

    throw new DriveWriteRefusal(503, "provider_unavailable");
  };

  return {
    async handle(ctx) {
      try {
        if (!ctx.path.startsWith(`${DRIVE_WRITE_PREFIX}/`) && ctx.path !== DRIVE_WRITE_PREFIX) {
          throw new DriveWriteRefusal(403, "route_not_allowed");
        }
        const suffix = ctx.path.slice(DRIVE_WRITE_PREFIX.length);
        if (suffix === "/capability") {
          if (ctx.method !== "GET") throw new DriveWriteRefusal(403, "route_not_allowed");
          return await handleCapability(ctx);
        }
        if (suffix === "/operations") {
          if (ctx.method !== "POST") throw new DriveWriteRefusal(403, "route_not_allowed");
          return await handlePostOperation(ctx);
        }
        const opMatch = /^\/operations\/([^/]+)$/.exec(suffix);
        if (opMatch) {
          let key: string;
          try { key = decodeURIComponent(opMatch[1]!); } catch { throw new DriveWriteRefusal(400, "invalid_operation_key"); }
          if (!isUuid(key)) throw new DriveWriteRefusal(400, "invalid_operation_key");
          if (ctx.method === "GET") return await handleGetOperation(ctx, key);
          if (ctx.method === "DELETE") return await handleDeleteOperation(ctx, key);
          throw new DriveWriteRefusal(403, "route_not_allowed");
        }
        const transferMatch = /^\/operations\/([^/]+)\/transfer$/.exec(suffix);
        if (transferMatch) {
          let key: string;
          try { key = decodeURIComponent(transferMatch[1]!); } catch { throw new DriveWriteRefusal(400, "invalid_operation_key"); }
          if (!isUuid(key)) throw new DriveWriteRefusal(400, "invalid_operation_key");
          if (ctx.method === "PATCH" || ctx.method === "HEAD") return await handleTransfer(ctx, key);
          throw new DriveWriteRefusal(403, "route_not_allowed");
        }
        throw new DriveWriteRefusal(403, "route_not_allowed");
      } catch (error) {
        if (ctx.response.headersSent || ctx.response.destroyed || ctx.abandoned.aborted) {
          ctx.response.destroy();
          return;
        }
        const refusal = error instanceof DriveWriteRefusal ? error : new DriveWriteRefusal(503, "provider_unavailable");
        log(`drive_write_refused status=${refusal.status} reason=${refusal.reason} method=${ctx.method}`);
        writeRefusal(ctx.response, refusal);
      }
    },

    async sweep() {
      if (!snapshotLoaded) {
        await ensureLoaded();
      }
      const result = await store.reap(256);
      for (const item of result.released) {
        uploads.releaseKeyedByKey(item.subject, item.operationKey);
      }
    },

    ensureLoaded,

    latchedOffGrants: () => new Set(latchedOff),
  };
}
