import assert from "node:assert/strict";
import { createHash, randomUUID } from "node:crypto";
import { once } from "node:events";
import { createServer, request as httpRequest, type IncomingMessage, type Server } from "node:http";
import test, { type TestContext } from "node:test";
import { createDriveWriteEngine, type DriveWriteEngineOptions } from "./drive-write.ts";
import {
  classify409Error,
  openCloudDriveWriteProvider,
  parsePublicationProof,
  parseSeamEcho,
  parseXmlDocument,
  type DriveWriteProvider,
  type EvidenceReadResult,
  type FolderCreateResult,
  type ParentListResult,
  type SpaceQuotaInfo,
  type TusBindResult,
  type TusHeadResult,
  type TusPatchResult,
  type TusSessionCreateResult,
} from "./drive-write-provider.ts";
import {
  buildFinalLeaf,
  FROZEN_TEMPLATES,
  parseOperationIntent,
  personalRootId,
  validateLeafName,
  type AdvanceResult,
  type ClaimResult,
  type DriveWriteRow,
  type DriveWriteStore,
  type InvalidateUnclaimedResult,
  type OpenResult,
  type SettleResult,
  type WriteKind,
} from "./drive-write-types.ts";
import { createDriveIngress, UploadLedger, type DriveIngressConfig } from "./ingress.ts";

const SUB_A = "01HZZZZZZZZZZZZZZZZZZZZZZA";
const SUB_B = "01HZZZZZZZZZZZZZZZZZZZZZZB";
const STORAGE = "1284d238-aa92-42ce-bdc4-0b0000009157";
const SPACE_A = `${STORAGE}$aaaaaaaa-0000-4000-8000-00000000000a`;
const SPACE_B = `${STORAGE}$bbbbbbbb-0000-4000-8000-00000000000b`;
const TEAM_SPACE = `${STORAGE}$cccccccc-0000-4000-8000-00000000000c`;
const ROOT_A = `${SPACE_A}!aaaaaaaa-0000-4000-8000-00000000000a`;
const TEAM_ROOT = `${TEAM_SPACE}!cccccccc-0000-4000-8000-00000000000c`;
const MIB = 1024 * 1024;

function sha1Of(textOrBuf: string | Buffer): string {
  const buf = typeof textOrBuf === "string" ? Buffer.from(textOrBuf, "utf8") : textOrBuf;
  return `sha1 ${createHash("sha1").update(buf).digest("hex")}`;
}

async function listen(server: Server): Promise<string> {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const addr = server.address();
  assert.ok(addr && typeof addr !== "string");
  return `http://127.0.0.1:${addr.port}/`;
}

async function close(server: Server): Promise<void> {
  server.closeAllConnections();
  server.close();
  await once(server, "close");
}

interface HttpReply {
  status: number;
  headers: IncomingMessage["headers"];
  body: string;
}

function sendRaw(
  base: string,
  method: string,
  path: string,
  headers: Record<string, string>,
  body?: string | Buffer,
  opts: { omitContentLength?: boolean } = {},
): Promise<HttpReply> {
  const url = new URL(base);
  const buf = body === undefined ? undefined : typeof body === "string" ? Buffer.from(body, "utf8") : body;
  const reqHeaders: Record<string, string> = { ...headers };
  if (buf !== undefined && !opts.omitContentLength && reqHeaders["content-length"] === undefined && reqHeaders["Content-Length"] === undefined) {
    reqHeaders["content-length"] = String(buf.byteLength);
  }
  return new Promise((resolve, reject) => {
    const req = httpRequest({ host: url.hostname, port: url.port, method, path, headers: reqHeaders }, res => {
      const chunks: Buffer[] = [];
      res.on("data", c => chunks.push(Buffer.from(c)));
      res.on("end", () => resolve({ status: res.statusCode ?? 0, headers: res.headers, body: Buffer.concat(chunks).toString("utf8") }));
    });
    req.on("error", reject);
    if (opts.omitContentLength && buf !== undefined) {
      req.write(buf);
      req.end();
    } else {
      req.end(buf);
    }
  });
}

/**
 * Reference in-memory SQL store enforcing every §4.3 / §4.7 / §5.2 / §15 invariant:
 * - uncharged intents (`opened`) capped at 128
 * - single charged admission (`claim`) capped at 64 + budget + provider remaining
 * - unique live leaf key
 * - versioned CAS on `claim`, `invalidateUnclaimed`, `advance`, `settle`
 * - sealed `unknown` may ONLY transition to `committed`, NEVER `failed` or `conflict`
 * - supports deterministic `claimHook` for Binding Amendment D concurrency tests!
 */
class ReferenceDriveWriteStore implements DriveWriteStore {
  readonly rows = new Map<string, DriveWriteRow>();
  now: () => number;
  claimHook?: (
    subject: string,
    opKey: string,
    commit: () => ClaimResult,
  ) => Promise<ClaimResult>;

  constructor(now: () => number = Date.now) {
    this.now = now;
  }

  private mapKey(subject: string, opKey: string): string {
    return `${subject}:${opKey}`;
  }

  private clone(row: DriveWriteRow): DriveWriteRow {
    return { ...row };
  }

  private isLiveReservation(row: DriveWriteRow): boolean {
    return row.state === "pending" && !row.sealed && row.phase !== "opened";
  }

  async open(_issuer: string, subject: string, input: Parameters<DriveWriteStore["open"]>[2]): Promise<OpenResult> {
    const key = this.mapKey(subject, input.operationKey);
    const existing = this.rows.get(key);
    if (existing) {
      if (existing.fingerprintHex !== input.fingerprintHex) return { status: "key_reused" };
      return { status: "ok", row: this.clone(existing), created: false };
    }
    let unclaimed = 0;
    for (const [k, r] of this.rows) {
      if (k.startsWith(`${subject}:`) && r.phase === "opened" && r.state === "pending") unclaimed += 1;
    }
    if (unclaimed >= 128) return { status: "too_many_intents" };
    const ts = this.now();
    const row: DriveWriteRow = {
      operationKey: input.operationKey,
      fingerprintHex: input.fingerprintHex,
      kind: input.kind,
      spaceId: input.spaceId,
      parentId: input.parentId,
      onConflict: input.onConflict,
      declaredLength: input.declaredLength,
      checksum: input.checksum,
      templateVersion: input.templateVersion,
      suffixN: null,
      leafKeyHex: null,
      nodeId: null,
      state: "pending",
      phase: "opened",
      sealed: false,
      version: 1,
      reason: null,
      transferUrl: null,
      providerSessionId: null,
      dispatchDeadlineMs: null,
      sessionDeadlineMs: null,
      finalizeDeadlineMs: null,
      parentIdAtCreation: null,
      publishedSize: null,
      publishedChecksum: null,
      publishedAt: null,
      createdAtMs: ts,
      updatedAtMs: ts,
      finalAtMs: null,
    };
    this.rows.set(key, row);
    return { status: "ok", row: this.clone(row), created: true };
  }

  async claim(_issuer: string, subject: string, input: Parameters<DriveWriteStore["claim"]>[2]): Promise<ClaimResult> {
    const executeCommit = (): ClaimResult => {
      const key = this.mapKey(subject, input.operationKey);
      const row = this.rows.get(key);
      if (!row) return { status: "suspended" };
      if (row.version !== input.expectedVersion || row.phase !== "opened" || row.state !== "pending") {
        return { status: "version_conflict", row: this.clone(row) };
      }
      let liveCount = 0;
      let liveBytes = 0;
      for (const [k, r] of this.rows) {
        if (!k.startsWith(`${subject}:`) || !this.isLiveReservation(r)) continue;
        if (r.leafKeyHex === input.leafKeyHex) return { status: "name_taken" };
        liveCount += 1;
        liveBytes += r.declaredLength;
      }
      if (liveCount >= 64) return { status: "too_many_operations" };
      if (liveBytes + row.declaredLength > input.budgetBytes) return { status: "too_many_operations" };
      if (input.providerRemainingBytes !== null && liveBytes + row.declaredLength > input.providerRemainingBytes) {
        return { status: "quota_exceeded" };
      }
      row.suffixN = input.suffixN;
      row.leafKeyHex = input.leafKeyHex;
      if (input.folderNodeId) row.nodeId = input.folderNodeId;
      row.phase = "reserved";
      row.version += 1;
      row.updatedAtMs = this.now();
      return { status: "claimed", row: this.clone(row) };
    };
    if (this.claimHook) {
      return this.claimHook(subject, input.operationKey, executeCommit);
    }
    return executeCommit();
  }

  async invalidateUnclaimed(_issuer: string, subject: string, operationKey: string, expectedVersion: number): Promise<InvalidateUnclaimedResult> {
    const row = this.rows.get(this.mapKey(subject, operationKey));
    if (!row) return { status: "not_found" };
    if (row.version !== expectedVersion || row.phase !== "opened" || row.state !== "pending") {
      return { status: "version_conflict", row: this.clone(row) };
    }
    row.state = "failed";
    row.phase = "failed";
    row.reason = "claim_invalidated";
    row.version += 1;
    row.updatedAtMs = this.now();
    row.finalAtMs = row.updatedAtMs;
    return { status: "invalidated", row: this.clone(row) };
  }

  async advance(_issuer: string, subject: string, input: Parameters<DriveWriteStore["advance"]>[2]): Promise<AdvanceResult> {
    const row = this.rows.get(this.mapKey(subject, input.operationKey));
    if (!row) return { status: "not_found" };
    if (row.version !== input.expectedVersion) return { status: "version_conflict", row: this.clone(row) };
    if (row.state !== "pending") return { status: "invalid_phase", row: this.clone(row) };

    if (input.step === "session") {
      if (row.phase !== "reserved") return { status: "invalid_phase", row: this.clone(row) };
      row.transferUrl = input.transferUrl;
    } else if (input.step === "bind") {
      if (row.phase !== "reserved") return { status: "invalid_phase", row: this.clone(row) };
      row.nodeId = input.nodeId;
      row.providerSessionId = input.providerSessionId;
      row.sessionDeadlineMs = input.sessionDeadlineMs;
      row.phase = "uploading";
    } else if (input.step === "dispatch") {
      if (row.phase !== "reserved") return { status: "invalid_phase", row: this.clone(row) };
      row.dispatchDeadlineMs = input.dispatchDeadlineMs;
      row.phase = "dispatched";
    } else if (input.step === "finalize") {
      if (row.phase !== "uploading") return { status: "invalid_phase", row: this.clone(row) };
      row.finalizeDeadlineMs = input.finalizeDeadlineMs;
      row.phase = "finalizing";
    } else if (input.step === "cancel") {
      if (row.phase !== "uploading") return { status: "invalid_phase", row: this.clone(row) };
      row.phase = "cancelling";
    }
    row.version += 1;
    row.updatedAtMs = this.now();
    return { status: "advanced", row: this.clone(row) };
  }

  async settle(_issuer: string, subject: string, input: Parameters<DriveWriteStore["settle"]>[2]): Promise<SettleResult> {
    const row = this.rows.get(this.mapKey(subject, input.operationKey));
    if (!row) return { status: "not_found" };
    if (row.version !== input.expectedVersion) return { status: "version_conflict", row: this.clone(row) };
    // Immutable terminal states reject any change.
    if (row.state === "committed" || row.state === "conflict" || row.state === "failed") {
      return { status: "rejected", row: this.clone(row), reason: "already_immutable" };
    }
    // Sealed unknown can ONLY upgrade to committed!
    if (row.sealed && input.outcome !== "committed") {
      return { status: "rejected", row: this.clone(row), reason: "sealed_unknown_cannot_fail" };
    }
    if (input.outcome === "committed") {
      row.state = "committed";
      row.phase = "committed";
      row.sealed = false;
      row.reason = null;
      row.nodeId = input.nodeId;
      row.parentIdAtCreation = input.parentIdAtCreation;
      row.publishedSize = input.publishedSize;
      row.publishedChecksum = input.publishedChecksum;
      row.publishedAt = input.publishedAt;
      row.transferUrl = null;
      row.finalAtMs = this.now();
    } else if (input.outcome === "conflict") {
      if (input.ground === "no_finish_possible" && (row.phase === "finalizing" || row.phase === "dispatched")) {
        return { status: "rejected", row: this.clone(row), reason: "finish_was_possible" };
      }
      row.state = "conflict";
      row.phase = "conflict";
      row.sealed = false;
      row.reason = input.reason ?? "name_taken";
      row.transferUrl = null;
      row.finalAtMs = this.now();
    } else if (input.outcome === "failed") {
      if (input.ground === "no_finish_possible" && (row.phase === "finalizing" || row.phase === "dispatched")) {
        return { status: "rejected", row: this.clone(row), reason: "finish_was_possible" };
      }
      row.state = "failed";
      row.phase = "failed";
      row.sealed = false;
      row.reason = input.reason;
      row.transferUrl = null;
      row.finalAtMs = this.now();
    } else if (input.outcome === "unknown_sealed") {
      row.state = "unknown";
      row.phase = "unknown";
      row.sealed = true;
      row.reason = input.reason;
      row.transferUrl = null;
      row.finalAtMs = this.now();
    }
    row.version += 1;
    row.updatedAtMs = this.now();
    return { status: "settled", row: this.clone(row) };
  }

  async read(_issuer: string, subject: string, operationKey: string): Promise<DriveWriteRow | null> {
    const row = this.rows.get(this.mapKey(subject, operationKey));
    return row ? this.clone(row) : null;
  }

  async reap(limit: number): Promise<{ released: Array<{ subject: string; operationKey: string }> }> {
    const released: Array<{ subject: string; operationKey: string }> = [];
    const ts = this.now();
    for (const [k, row] of this.rows) {
      if (released.length >= limit) break;
      if (row.state !== "pending") continue;
      const subject = k.slice(0, k.indexOf(":"));
      if ((row.phase === "opened" || row.phase === "reserved") && ts - row.createdAtMs > 15 * 60_000) {
        row.state = "failed";
        row.phase = "failed";
        row.reason = "abandoned";
        row.transferUrl = null;
        row.version += 1;
        row.finalAtMs = ts;
        released.push({ subject, operationKey: row.operationKey });
      } else if ((row.phase === "uploading" || row.phase === "cancelling") && row.sessionDeadlineMs !== null && ts > row.sessionDeadlineMs + 10_000) {
        row.state = "failed";
        row.phase = "failed";
        row.reason = "expired";
        row.transferUrl = null;
        row.version += 1;
        row.finalAtMs = ts;
        released.push({ subject, operationKey: row.operationKey });
      } else if (row.phase === "finalizing" && row.finalizeDeadlineMs !== null && ts > row.finalizeDeadlineMs + 10_000) {
        row.state = "unknown";
        row.phase = "unknown";
        row.sealed = true;
        row.reason = "deadline_elapsed";
        row.transferUrl = null;
        row.version += 1;
        row.finalAtMs = ts;
        released.push({ subject, operationKey: row.operationKey });
      } else if (row.phase === "dispatched" && row.dispatchDeadlineMs !== null && ts > row.dispatchDeadlineMs + 10_000) {
        row.state = "unknown";
        row.phase = "unknown";
        row.sealed = true;
        row.reason = "deadline_elapsed";
        row.transferUrl = null;
        row.version += 1;
        row.finalAtMs = ts;
        released.push({ subject, operationKey: row.operationKey });
      }
    }
    return { released };
  }

  async liveReservations() {
    const out: Array<{ subject: string; operationKey: string; byteLength: number; createdAtMs: number }> = [];
    for (const [k, row] of this.rows) {
      if (!this.isLiveReservation(row)) continue;
      const subject = k.slice(0, k.indexOf(":"));
      out.push({ subject, operationKey: row.operationKey, byteLength: row.declaredLength, createdAtMs: row.createdAtMs });
    }
    return out;
  }
}

interface FakeSession {
  parentId: string;
  leaf: string;
  byteLength: number;
  checksum: string;
  offset: number;
  nodeId: string;
  providerSessionId: string;
  boundOpKey: string | null;
  chunks: Buffer[];
  terminated: boolean;
}

class FakeDriveWriteProvider implements DriveWriteProvider {
  quota: SpaceQuotaInfo = { eligible: true, state: "finite", remainingBytes: 1024 * MIB };
  children = new Map<string, string[]>();
  sessions = new Map<string, FakeSession>();
  evidence = new Map<string, EvidenceReadResult>();
  terminatedUrls: string[] = [];
  calls: string[] = [];
  nextSessionSeq = 1;
  now: () => number;

  folderOverride?: (leaf: string, opKey: string, nodeId: string) => FolderCreateResult;
  bindOverride?: (transferUrl: string, opKey: string) => TusBindResult | Promise<TusBindResult>;
  headOverride?: (transferUrl: string) => TusHeadResult | Promise<TusHeadResult>;
  patchOverride?: (transferUrl: string, offset: number, completing: boolean) => TusPatchResult | null;

  constructor(now: () => number = Date.now) {
    this.now = now;
    this.children.set(ROOT_A, []);
  }

  async readSpaceQuota(): Promise<SpaceQuotaInfo> {
    this.calls.push("readSpaceQuota");
    return this.quota;
  }

  async verifyParentAndList(_token: string, _spaceId: string, parentId: string): Promise<ParentListResult> {
    this.calls.push(`verifyParentAndList:${parentId}`);
    const list = this.children.get(parentId);
    if (!list) return { status: "stale_parent" };
    return { status: "ok", childNames: [...list] };
  }

  async createFolder(
    _token: string,
    parentId: string,
    leaf: string,
    operationKey: string,
    nodeId: string,
  ): Promise<FolderCreateResult> {
    this.calls.push(`createFolder:${leaf}`);
    if (this.folderOverride) return this.folderOverride(leaf, operationKey, nodeId);
    const list = this.children.get(parentId) ?? [];
    if (list.includes(leaf)) return { status: "conflict" };
    list.push(leaf);
    this.children.set(parentId, list);
    const createdAt = new Date(this.now()).toISOString();
    const proof = { kind: "folder" as const, operationKey, parentIdAtCreation: parentId, createdAt };
    this.evidence.set(nodeId, {
      status: "found",
      inTrash: false,
      proof,
      current: { present: true, inTrash: false, name: leaf, parentId, etag: `"etag-${nodeId.slice(-6)}"`, size: 0, sameContentAsReceipt: null },
      currentChecksum: null,
    });
    return { status: "created", proof };
  }

  async createTusSession(_token: string, parentId: string, leaf: string, byteLength: number, checksum: string): Promise<TusSessionCreateResult> {
    this.calls.push(`createTusSession:${leaf}:${byteLength}`);
    const id = this.nextSessionSeq++;
    const transferUrl = `/data/rd9-session-${id}`;
    const nodeId = `${parentId.split("!")[0]}!${randomUUID()}`;
    this.sessions.set(transferUrl, {
      parentId,
      leaf,
      byteLength,
      checksum,
      offset: 0,
      nodeId,
      providerSessionId: `oc-sess-${id}`,
      boundOpKey: null,
      chunks: [],
      terminated: false,
    });
    return { status: "created", transferUrl };
  }

  async bindTusSession(_token: string, _spaceId: string, transferUrl: string, operationKey: string): Promise<TusBindResult> {
    this.calls.push(`bindTusSession:${transferUrl}`);
    if (this.bindOverride) return this.bindOverride(transferUrl, operationKey);
    const session = this.sessions.get(transferUrl);
    if (!session || session.terminated) return { status: "unreachable" };
    session.boundOpKey = operationKey;
    return {
      status: "bound",
      nodeId: session.nodeId,
      providerSessionId: session.providerSessionId,
      sessionDeadlineMs: this.now() + 24 * 3_600_000,
    };
  }

  async headTusSession(_token: string, transferUrl: string): Promise<TusHeadResult> {
    this.calls.push(`headTusSession:${transferUrl}`);
    if (this.headOverride) return this.headOverride(transferUrl);
    const session = this.sessions.get(transferUrl);
    if (!session || session.terminated) return { status: "gone" };
    return {
      status: "alive",
      offset: session.offset,
      length: session.byteLength,
      expiresAt: new Date(this.now() + 24 * 3_600_000).toISOString(),
    };
  }

  async patchTusChunk(
    _token: string,
    transferUrl: string,
    offset: number,
    body: Buffer | import("node:stream").Readable,
    contentLength: number,
    completing: { operationKey: string; finalizeDeadlineEpochSec: number } | null,
  ): Promise<TusPatchResult> {
    this.calls.push(`patchTusChunk:${transferUrl}:${offset}:${contentLength}:${Boolean(completing)}`);
    if (this.patchOverride) {
      const override = this.patchOverride(transferUrl, offset, Boolean(completing));
      if (override) return override;
    }
    const session = this.sessions.get(transferUrl);
    if (!session || session.terminated) return { status: "session_gone" };
    if (offset !== session.offset) return { status: "offset_mismatch", offset: session.offset };
    assert.ok(Buffer.isBuffer(body));
    session.chunks.push(Buffer.from(body));
    session.offset += contentLength;
    if (completing && session.offset === session.byteLength) {
      const full = Buffer.concat(session.chunks);
      const actualChecksum = sha1Of(full);
      if (actualChecksum !== session.checksum) return { status: "checksum_mismatch" };
      const list = this.children.get(session.parentId) ?? [];
      list.push(session.leaf);
      this.children.set(session.parentId, list);
      const publishedAt = new Date(this.now()).toISOString();
      this.evidence.set(session.nodeId, {
        status: "found",
        inTrash: false,
        proof: {
          kind: "file",
          operationKey: completing.operationKey,
          parentIdAtCreation: session.parentId,
          checksum: session.checksum,
          size: session.byteLength,
          publishedAt,
        },
        current: {
          present: true,
          inTrash: false,
          name: session.leaf,
          parentId: session.parentId,
          etag: `"etag-rev-a"`,
          size: session.byteLength,
          sameContentAsReceipt: true,
        },
        currentChecksum: session.checksum,
      });
    }
    return { status: "ok", offset: session.offset };
  }

  async terminateTusSession(_token: string, transferUrl: string): Promise<boolean> {
    this.calls.push(`terminateTusSession:${transferUrl}`);
    this.terminatedUrls.push(transferUrl);
    const session = this.sessions.get(transferUrl);
    if (session) session.terminated = true;
    return true;
  }

  async readNodeEvidence(_token: string, _spaceId: string, nodeId: string): Promise<EvidenceReadResult> {
    this.calls.push(`readNodeEvidence:${nodeId}`);
    return this.evidence.get(nodeId) ?? { status: "absent" };
  }
}

async function setupHarness(
  t: TestContext,
  opts: {
    budget?: number;
    enabled?: boolean;
    grants?: WriteKind[];
    canarySubjects?: ReadonlySet<string>;
    deferSnapshotLoad?: boolean;
    invalidateOnAmbiguousClaim?: boolean;
    now?: () => number;
  } = {},
) {
  let currentNow = 1_797_185_000_000;
  const now = opts.now ?? (() => currentNow);
  const advanceTime = (ms: number) => {
    currentNow += ms;
  };

  // Minimal engine OpenCloud server (handles ordinary engine TUS & PUT so we can test combined budget!)
  let engineSessions = 0;
  const engineOpenCloud = createServer(async (req, res) => {
    for await (const _ of req) { /* drain */ }
    if (req.method === "POST" && req.headers["upload-length"] !== undefined) {
      engineSessions += 1;
      res.writeHead(201, {
        location: `http://127.0.0.1:9140/data/engine-session-${engineSessions}`,
        "tus-resumable": "1.0.0",
      });
      res.end();
      return;
    }
    if (req.method === "PATCH") {
      const len = Number(req.headers["content-length"] ?? "0");
      const off = Number(req.headers["upload-offset"] ?? "0");
      res.writeHead(204, { "tus-resumable": "1.0.0", "upload-offset": String(off + len) });
      res.end();
      return;
    }
    res.writeHead(201);
    res.end();
  });
  const cloudUrl = await listen(engineOpenCloud);

  const budget = opts.budget ?? 1024 * MIB;
  const uploads = new UploadLedger(budget, now);
  const store = new ReferenceDriveWriteStore(now);
  const provider = new FakeDriveWriteProvider(now);
  const logs: string[] = [];

  const config: DriveIngressConfig = {
    issuer: "https://mas.test/",
    companionClientId: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
    introspectionClientId: "reader",
    introspectionClientSecret: "fixture",
    openCloudOrigin: cloudUrl,
    publicOrigin: "https://drive.test/",
    openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: "https://sql.test/",
    supabaseApiKey: "public",
    authorityToken: "narrow",
    uploadBudgetBytes: budget,
    allowInsecureTransport: true,
  };

  const engineOpts: DriveWriteEngineOptions = {
    config,
    store,
    uploads,
    provider,
    enabled: opts.enabled ?? true,
    grants: new Set(opts.grants ?? ["upload", "document", "spreadsheet", "folder"]),
    canarySubjects: opts.canarySubjects,
    deferSnapshotLoad: opts.deferSnapshotLoad,
    invalidateOnAmbiguousClaim: opts.invalidateOnAmbiguousClaim,
    now,
    log: line => logs.push(line),
  };
  const driveWrite = createDriveWriteEngine(engineOpts);

  const ingress = createDriveIngress(config, {
    introspect: async token => (token === "token-b" ? SUB_B : SUB_A),
    subjectCheck: async (_issuer, subject) => ({
      known: true,
      kind: "human",
      state: "active",
      boundAsAgent: false,
      mappingState: "active",
      personalSpaceId: subject === SUB_B ? SPACE_B : SPACE_A,
    }),
    uploads,
    driveWrite,
    log: line => logs.push(line),
  });
  const url = await listen(ingress);

  t.after(async () => {
    await Promise.all([close(ingress), close(engineOpenCloud)]);
  });

  const authA = { Authorization: "Bearer token-a" };
  const authB = { Authorization: "Bearer token-b" };
  return { url, uploads, store, provider, driveWrite, logs, authA, authB, advanceTime, now };
}

test("pure contract helpers: frozen templates, leaf validation, strict intent parser, proof parser", () => {
  assert.equal(FROZEN_TEMPLATES.document.byteLength, 1);
  assert.equal(FROZEN_TEMPLATES.document.bytes.toString("hex"), "0a");
  assert.equal(sha1Of(FROZEN_TEMPLATES.document.bytes), FROZEN_TEMPLATES.document.checksum);
  assert.equal(FROZEN_TEMPLATES.spreadsheet.byteLength, 2);
  assert.equal(FROZEN_TEMPLATES.spreadsheet.bytes.toString("hex"), "0d0a");
  assert.equal(sha1Of(FROZEN_TEMPLATES.spreadsheet.bytes), FROZEN_TEMPLATES.spreadsheet.checksum);

  assert.equal(validateLeafName("Meeting Notes.md"), "Meeting Notes.md");
  assert.equal(validateLeafName(".env"), null);
  assert.equal(validateLeafName("secret.pem"), null);
  assert.equal(validateLeafName("app.sqlite"), null);
  assert.equal(validateLeafName("CON.txt"), null);
  assert.equal(validateLeafName("trail."), null);
  assert.equal(validateLeafName("trail "), null);
  assert.equal(validateLeafName("a/b"), null);
  assert.equal(validateLeafName("a".repeat(256)), null);

  assert.equal(buildFinalLeaf("document", "Notes", null), "Notes.md");
  assert.equal(buildFinalLeaf("document", "Notes.md", null), "Notes.md");
  assert.equal(buildFinalLeaf("spreadsheet", "Budget", null), "Budget.csv");
  assert.equal(buildFinalLeaf("upload", "IMG_0142.jpg", 2), "IMG_0142 (2).jpg");

  assert.throws(() => parseOperationIntent({ kind: "folder", parentId: ROOT_A, name: "Ok", onConflict: "fail", extra: 1 }));
  assert.throws(() => parseOperationIntent({ kind: "upload", parentId: ROOT_A, name: "a.bin", byteLength: 0, mediaType: "application/octet-stream", onConflict: "keep_both", checksum: sha1Of("") }));
  assert.throws(() => parseOperationIntent({ kind: "upload", parentId: ROOT_A, name: "a.bin", byteLength: 5, mediaType: "application/octet-stream", onConflict: "keep_both" }));

  const echo = parseSeamEcho("v=1; op=11111111-1111-4111-8111-111111111111; session=sess-1");
  assert.equal(echo?.get("session"), "sess-1");
  assert.equal(parseSeamEcho("v=2; op=11111111-1111-4111-8111-111111111111"), null);

  // Claim attribute (only 3 segments) must NEVER parse as publication proof!
  assert.equal(parsePublicationProof(`v1:11111111-1111-4111-8111-111111111111:${ROOT_A}`, "upload"), null);
  const parsed = parsePublicationProof(
    `v1:11111111-1111-4111-8111-111111111111:${ROOT_A}:2fd4e1c67a2d28fced849ee1bb76e7391b93eb12:42:2026-12-13T18:05:12Z`,
    "upload",
  );
  assert.equal(parsed?.kind, "file");
  if (parsed?.kind === "file") {
    assert.equal(parsed.size, 42);
    assert.equal(parsed.checksum, "sha1 2fd4e1c67a2d28fced849ee1bb76e7391b93eb12");
  }
});

test("capability 4-part gate, rollout off mode, and personal-space-only Team Space refusal", async t => {
  const sOn = await setupHarness(t, { enabled: true });
  const capOn = await sendRaw(sOn.url, "GET", "/atum/drive-write/v1/capability", sOn.authA);
  assert.equal(capOn.status, 200);
  const docOn = JSON.parse(capOn.body);
  assert.equal(docOn.schemaVersion, 1);
  assert.equal(docOn.contract, "atum.drive-write/1");
  assert.deepEqual(docOn.profiles, ["atum.mobile-drive/2"]);
  assert.equal(docOn.rollout, "on");
  assert.equal(docOn.space.kind, "personal");
  assert.equal(docOn.space.eligible, true);
  assert.equal(docOn.space.rootId, personalRootId(SPACE_A));
  assert.deepEqual(docOn.grants, ["upload", "document", "spreadsheet", "folder"]);
  assert.deepEqual(docOn.teamSpace, { grants: [] });

  // Team Space parentId strictly refused 403 not_owner BEFORE provider or SQL!
  const callsBefore = sOn.provider.calls.length;
  const teamReq = await sendRaw(
    sOn.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...sOn.authA, "Atum-Operation-Key": randomUUID(), "Content-Type": "application/json" },
    JSON.stringify({ kind: "folder", parentId: TEAM_ROOT, name: "Denied", onConflict: "fail" }),
  );
  assert.equal(teamReq.status, 403);
  assert.equal(JSON.parse(teamReq.body).reason, "not_owner");
  assert.equal(sOn.provider.calls.length, callsBefore, "Team Space refusal never touches provider");

  // Off mode: capability reports rollout: "off" & empty grants; POST/transfer -> 403 rollout_withdrawn; GET/DELETE still served!
  const sOff = await setupHarness(t, { enabled: false });
  const capOff = await sendRaw(sOff.url, "GET", "/atum/drive-write/v1/capability", sOff.authA);
  assert.equal(capOff.status, 200);
  assert.equal(JSON.parse(capOff.body).rollout, "off");
  assert.deepEqual(JSON.parse(capOff.body).grants, []);

  const opKey = randomUUID();
  const postOff = await sendRaw(
    sOff.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...sOff.authA, "Atum-Operation-Key": opKey, "Content-Type": "application/json" },
    JSON.stringify({ kind: "folder", parentId: ROOT_A, name: "Blocked", onConflict: "fail" }),
  );
  assert.equal(postOff.status, 403);
  assert.equal(JSON.parse(postOff.body).reason, "rollout_withdrawn");

  const getOff = await sendRaw(sOff.url, "GET", `/atum/drive-write/v1/operations/${opKey}`, sOff.authA);
  assert.equal(getOff.status, 404);
  assert.equal(JSON.parse(getOff.body).reason, "operation_not_found");
});

test("folder flow: create, missing-echo latch, timeout recovery, and sealed unknown", async t => {
  const s = await setupHarness(t);

  // 1. Happy path folder create + idempotent replay
  const op1 = randomUUID();
  const body = JSON.stringify({ kind: "folder", parentId: ROOT_A, name: "Inbox", onConflict: "fail" });
  const r1 = await sendRaw(s.url, "POST", "/atum/drive-write/v1/operations", { ...s.authA, "Atum-Operation-Key": op1, "Content-Type": "application/json" }, body);
  assert.equal(r1.status, 201);
  const d1 = JSON.parse(r1.body);
  assert.equal(d1.state, "committed");
  assert.ok(d1.receipt.id.startsWith(`${SPACE_A}!`));
  assert.equal(d1.receipt.parentIdAtCreation, ROOT_A);
  assert.equal("etag" in d1.receipt, false, "receipt must never contain etag");

  // Replay with same key & fingerprint returns committed without re-dispatching MKCOL
  const mkcolCount = s.provider.calls.filter(c => c.startsWith("createFolder:")).length;
  const r1Replay = await sendRaw(s.url, "POST", "/atum/drive-write/v1/operations", { ...s.authA, "Atum-Operation-Key": op1, "Content-Type": "application/json" }, body);
  assert.equal(r1Replay.status, 200);
  assert.equal(JSON.parse(r1Replay.body).receipt.id, d1.receipt.id);
  assert.equal(s.provider.calls.filter(c => c.startsWith("createFolder:")).length, mkcolCount);

  // Key reuse with different fingerprint -> 409 operation_key_reused
  const r1Reuse = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": op1, "Content-Type": "application/json" },
    JSON.stringify({ kind: "folder", parentId: ROOT_A, name: "Different", onConflict: "fail" }),
  );
  assert.equal(r1Reuse.status, 409);
  assert.equal(JSON.parse(r1Reuse.body).reason, "operation_key_reused");

  // 2. Ambiguous MKCOL timeout -> stays dispatched -> seals unknown after deadline + margin -> upgrades to committed on late proof!
  const op2 = randomUUID();
  let capturedNodeId = "";
  s.provider.folderOverride = (_leaf, _op, nodeId) => {
    capturedNodeId = nodeId;
    return { status: "ambiguous" };
  };
  const r2 = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": op2, "Content-Type": "application/json" },
    JSON.stringify({ kind: "folder", parentId: ROOT_A, name: "Projects", onConflict: "fail" }),
  );
  assert.equal(r2.status, 202);
  assert.equal(JSON.parse(r2.body).phase, "dispatched");

  // Past dispatch deadline + margin without proof -> sealed unknown (NEVER failed!)
  s.advanceTime(80_000);
  const r2Get = await sendRaw(s.url, "GET", `/atum/drive-write/v1/operations/${op2}`, s.authA);
  const d2Sealed = JSON.parse(r2Get.body);
  assert.equal(d2Sealed.state, "unknown");
  assert.equal(d2Sealed.sealed, true);

  // Later positive proof appears on node F (e.g. restored from trash!) -> upgrades sealed unknown to committed!
  s.provider.evidence.set(capturedNodeId, {
    status: "found",
    inTrash: true,
    proof: { kind: "folder", operationKey: op2, parentIdAtCreation: ROOT_A, createdAt: new Date(s.now()).toISOString() },
    current: { present: true, inTrash: true, name: "Projects", parentId: ROOT_A, etag: `"e1"`, size: 0, sameContentAsReceipt: null },
    currentChecksum: null,
  });
  const r2Upgrade = await sendRaw(s.url, "GET", `/atum/drive-write/v1/operations/${op2}`, s.authA);
  const d2Committed = JSON.parse(r2Upgrade.body);
  assert.equal(d2Committed.state, "committed");
  assert.equal(d2Committed.sealed, false);
  assert.equal(d2Committed.receipt.id, capturedNodeId);
  assert.equal(d2Committed.current.inTrash, true);

  // 3. Missing echo on 2xx latches folder grant OFF for the process!
  const op3 = randomUUID();
  s.provider.folderOverride = () => ({ status: "missing_echo" });
  const r3 = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": op3, "Content-Type": "application/json" },
    JSON.stringify({ kind: "folder", parentId: ROOT_A, name: "NoEcho", onConflict: "fail" }),
  );
  assert.equal(r3.status, 200);
  assert.equal(JSON.parse(r3.body).state, "unknown");
  assert.equal(JSON.parse(r3.body).sealed, true);
  assert.ok(s.driveWrite.latchedOffGrants().has("folder"));
  const capAfter = await sendRaw(s.url, "GET", "/atum/drive-write/v1/capability", s.authA);
  assert.equal(JSON.parse(capAfter.body).grants.includes("folder"), false);
});

test("template flows (md-empty/1 and csv-empty/1): bind before bytes and frozen SHA-1 receipts", async t => {
  const s = await setupHarness(t);

  for (const [kind, reqName, expectedLeaf, expectedSpec] of [
    ["document", "Meeting Notes", "Meeting Notes.md", FROZEN_TEMPLATES.document],
    ["spreadsheet", "Q4 Budget", "Q4 Budget.csv", FROZEN_TEMPLATES.spreadsheet],
  ] as const) {
    const callsBefore = s.provider.calls.length;
    const opKey = randomUUID();
    const res = await sendRaw(
      s.url,
      "POST",
      "/atum/drive-write/v1/operations",
      { ...s.authA, "Atum-Operation-Key": opKey, "Content-Type": "application/json" },
      JSON.stringify({ kind, parentId: ROOT_A, name: reqName, onConflict: "fail" }),
    );
    assert.equal(res.status, 201);
    const doc = JSON.parse(res.body);
    assert.equal(doc.state, "committed");
    assert.equal(doc.receipt.size, expectedSpec.byteLength);
    assert.equal(doc.receipt.checksum, expectedSpec.checksum);
    assert.equal("etag" in doc.receipt, false);

    // Verify bind happened STRICTLY before patchTusChunk!
    const recent = s.provider.calls.slice(callsBefore);
    const bindIdx = recent.findIndex(c => c.startsWith("bindTusSession:"));
    const patchIdx = recent.findIndex(c => c.startsWith("patchTusChunk:"));
    assert.ok(bindIdx >= 0 && patchIdx > bindIdx, `bind must precede bytes: ${JSON.stringify(recent)}`);
    assert.ok(s.provider.children.get(ROOT_A)!.includes(expectedLeaf));
  }
});

test("upload flow: TUS framing, keep_both suffix, V3r same-size replacement, cancel vs finalizing, and one-request refusal rule", async t => {
  const s = await setupHarness(t);
  s.provider.children.set(ROOT_A, ["Photo.jpg"]);

  const payload = Buffer.from("hello-rd9-upload-bytes!", "utf8");
  const checksum = sha1Of(payload);
  const opKey = randomUUID();

  // Create upload with keep_both -> chooses `Photo (2).jpg`
  const createRes = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opKey, "Content-Type": "application/json" },
    JSON.stringify({
      kind: "upload",
      parentId: ROOT_A,
      name: "Photo.jpg",
      byteLength: payload.byteLength,
      mediaType: "image/jpeg",
      onConflict: "keep_both",
      checksum,
    }),
  );
  assert.equal(createRes.status, 201);
  const created = JSON.parse(createRes.body);
  assert.equal(created.state, "pending");
  assert.equal(created.phase, "uploading");
  assert.equal(created.transfer.offset, 0);
  assert.equal(created.transfer.length, payload.byteLength);
  assert.equal("transferUrl" in created, false, "provider transfer URL must never leak");

  // Missing Content-Length / chunked transfer encoding -> 411 length_required
  const chunkedRes = await sendRaw(
    s.url,
    "PATCH",
    `/atum/drive-write/v1/operations/${opKey}/transfer`,
    {
      ...s.authA,
      "Tus-Resumable": "1.0.0",
      "Upload-Offset": "0",
      "Content-Type": "application/offset+octet-stream",
      "Transfer-Encoding": "chunked",
    },
    payload.subarray(0, 5),
    { omitContentLength: true },
  );
  assert.equal(chunkedRes.status, 411);
  assert.equal(JSON.parse(chunkedRes.body).reason, "length_required");

  // Oversized chunk past declaredLength -> 400 invalid_chunk
  const badChunk = await sendRaw(
    s.url,
    "PATCH",
    `/atum/drive-write/v1/operations/${opKey}/transfer`,
    {
      ...s.authA,
      "Tus-Resumable": "1.0.0",
      "Upload-Offset": "10",
      "Content-Type": "application/offset+octet-stream",
    },
    payload,
  );
  assert.equal(badChunk.status, 400);
  assert.equal(JSON.parse(badChunk.body).reason, "invalid_chunk");

  // Chunk 1 (intermediate) -> 204
  const c1 = await sendRaw(
    s.url,
    "PATCH",
    `/atum/drive-write/v1/operations/${opKey}/transfer`,
    {
      ...s.authA,
      "Tus-Resumable": "1.0.0",
      "Upload-Offset": "0",
      "Content-Type": "application/offset+octet-stream",
    },
    payload.subarray(0, 10),
  );
  assert.equal(c1.status, 204);
  assert.equal(c1.headers["upload-offset"], "10");

  // HEAD /transfer reports true offset
  const head = await sendRaw(s.url, "HEAD", `/atum/drive-write/v1/operations/${opKey}/transfer`, s.authA);
  assert.equal(head.status, 204);
  assert.equal(head.headers["upload-offset"], "10");

  // Chunk 2 (completing) -> CAS uploading -> finalizing BEFORE forwarding -> 204
  const c2 = await sendRaw(
    s.url,
    "PATCH",
    `/atum/drive-write/v1/operations/${opKey}/transfer`,
    {
      ...s.authA,
      "Tus-Resumable": "1.0.0",
      "Upload-Offset": "10",
      "Content-Type": "application/offset+octet-stream",
    },
    payload.subarray(10),
  );
  assert.equal(c2.status, 204);
  assert.equal(c2.headers["upload-offset"], String(payload.byteLength));

  // Cancel once finalizing is refused (returns current doc, never cancels!)
  const delAfterFinalize = await sendRaw(s.url, "DELETE", `/atum/drive-write/v1/operations/${opKey}`, s.authA);
  assert.equal(delAfterFinalize.status, 200);
  assert.equal(JSON.parse(delAfterFinalize.body).phase, "finalizing");

  // Simulate V3r: another writer overwrote same node with same-size revision B before first GET!
  const storedRow = await s.store.read("https://mas.test/", SUB_A, opKey);
  assert.ok(storedRow?.nodeId);
  const ev = s.provider.evidence.get(storedRow.nodeId);
  assert.ok(ev && ev.status === "found");
  s.provider.evidence.set(storedRow.nodeId, {
    ...ev,
    current: { ...ev.current, etag: `"etag-rev-b"` },
    currentChecksum: sha1Of("OTHER-SAME-SIZE-BYTES!!"),
  });

  const getCommitted = await sendRaw(s.url, "GET", `/atum/drive-write/v1/operations/${opKey}`, s.authA);
  const committed = JSON.parse(getCommitted.body);
  assert.equal(committed.state, "committed");
  assert.equal(committed.receipt.checksum, checksum, "receipt keeps original revision A checksum from proof");
  assert.equal(committed.receipt.size, payload.byteLength);
  assert.equal("etag" in committed.receipt, false);
  assert.equal(committed.current.etag, `"etag-rev-b"`);
  assert.equal(committed.current.sameContentAsReceipt, false);
  assert.equal(s.uploads.reserved(SUB_A), 0, "ledger released on commit");

  // Cancel while uploading succeeds and releases ledger
  const cancelOp = randomUUID();
  const cCreate = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": cancelOp, "Content-Type": "application/json" },
    JSON.stringify({
      kind: "upload",
      parentId: ROOT_A,
      name: "CancelMe.bin",
      byteLength: 500,
      mediaType: "application/octet-stream",
      onConflict: "keep_both",
      checksum: sha1Of("x".repeat(500)),
    }),
  );
  assert.equal(cCreate.status, 201);
  assert.equal(s.uploads.reserved(SUB_A), 500);
  const delOk = await sendRaw(s.url, "DELETE", `/atum/drive-write/v1/operations/${cancelOp}`, s.authA);
  assert.equal(delOk.status, 200);
  assert.equal(JSON.parse(delOk.body).state, "failed");
  assert.equal(JSON.parse(delOk.body).reason, "cancelled");
  assert.equal(s.uploads.reserved(SUB_A), 0);

  // Astra R3 Finding B literal one-request refusal rule:
  // After an ambiguous completing PATCH, a later refusal on a remainder CANNOT settle `failed`!
  const ambOp = randomUUID();
  const ambBytes = Buffer.from("0123456789", "utf8");
  const ambCreate = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": ambOp, "Content-Type": "application/json" },
    JSON.stringify({
      kind: "upload",
      parentId: ROOT_A,
      name: "Amb.bin",
      byteLength: ambBytes.byteLength,
      mediaType: "application/octet-stream",
      onConflict: "keep_both",
      checksum: sha1Of(ambBytes),
    }),
  );
  assert.equal(ambCreate.status, 201);
  let patchCount = 0;
  s.provider.patchOverride = () => {
    patchCount += 1;
    if (patchCount === 1) return { status: "ambiguous" };
    return { status: "stale_parent" };
  };
  const p1 = await sendRaw(
    s.url,
    "PATCH",
    `/atum/drive-write/v1/operations/${ambOp}/transfer`,
    { ...s.authA, "Tus-Resumable": "1.0.0", "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream" },
    ambBytes,
  );
  assert.equal(p1.status, 503);
  const p2 = await sendRaw(
    s.url,
    "PATCH",
    `/atum/drive-write/v1/operations/${ambOp}/transfer`,
    { ...s.authA, "Tus-Resumable": "1.0.0", "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream" },
    ambBytes,
  );
  assert.equal(p2.status, 503);
  const ambRow = await s.store.read("https://mas.test/", SUB_A, ambOp);
  assert.equal(ambRow?.state, "pending");
  assert.equal(ambRow?.phase, "finalizing", "later refusal after ambiguous finish must NOT write failed");
});

test("Binding Amendment D: timed-out SQL claim retains hold across plain `opened` read, blocks 700 MiB engine admission, and only one 700 MiB transfer proceeds at a time", async t => {
  // Exact Astra R3 P1-D sequence:
  // 1 GiB space; 700 MiB RD-9 claim paused before commit -> RPC timeout -> reconcile sees `opened`
  // -> interleave ordinary 700 MiB engine TUS creation -> original SQL claim commits -> replay K!
  const s = await setupHarness(t, {
    budget: 1024 * MIB,
    invalidateOnAmbiguousClaim: false, // simulate plain negative read without atomic invalidation
  });
  const opK = randomUUID();
  const size700 = 700 * MIB;
  const reqBody = JSON.stringify({
    kind: "upload",
    parentId: ROOT_A,
    name: "BigVideo.mov",
    byteLength: size700,
    mediaType: "video/quicktime",
    onConflict: "keep_both",
    checksum: sha1Of("video-placeholder-hash"),
  });

  let releaseLateCommit!: () => void;
  const pausedCommitEntered = new Promise<void>(resolve => {
    s.store.claimHook = async (_subject, _opKey, commit) => {
      resolve();
      // Pause commit in background, while immediately timing out the RPC caller!
      void new Promise<void>(r => {
        releaseLateCommit = r;
      }).then(() => {
        commit();
      });
      throw new Error("sql_claim_rpc_timeout");
    };
  });

  // Step 1: Start K; claim RPC times out while SQL commit is paused in flight.
  const firstPost = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opK, "Content-Type": "application/json" },
    reqBody,
  );
  await pausedCommitEntered;
  assert.equal(firstPost.status, 503);

  // Step 2: Plain negative read saw `opened` — hold MUST remain retained in `ambiguous` state!
  const rowStillOpened = await s.store.read("https://mas.test/", SUB_A, opK);
  assert.equal(rowStillOpened?.phase, "opened");
  assert.equal(s.uploads.keyedState(SUB_A, opK), "ambiguous");
  assert.equal(s.uploads.reserved(SUB_A), size700);

  // Step 3: Interleave an ordinary 700 MiB engine TUS creation in the 1 GiB space -> MUST BE REFUSED (429)!
  const engineInterleave = await sendRaw(
    s.url,
    "POST",
    `/dav/spaces/${SPACE_A}/`,
    { ...s.authA, "Tus-Resumable": "1.0.0", "Upload-Length": String(size700) },
  );
  assert.equal(engineInterleave.status, 429, "engine 700 MiB TUS MUST be blocked while ambiguous 700 MiB hold is retained");
  assert.equal(engineInterleave.headers["x-atum-drive-denial"], "too_many_uploads");

  // Step 4: Now let the original paused SQL claim commit! Row transitions to `reserved`.
  s.store.claimHook = undefined;
  releaseLateCommit();
  await new Promise(resolve => setTimeout(resolve, 15));
  const rowCommitted = await s.store.read("https://mas.test/", SUB_A, opK);
  assert.equal(rowCommitted?.phase, "reserved");

  // Step 5: Replay K -> skips claim, uses live keyed reservation, binds session cleanly!
  const replayPost = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opK, "Content-Type": "application/json" },
    reqBody,
  );
  assert.equal(replayPost.status, 200);
  assert.equal(JSON.parse(replayPost.body).phase, "uploading");
  assert.equal(s.uploads.keyedState(SUB_A, opK), "active");
  assert.equal(s.uploads.reserved(SUB_A), size700);

  // Ordinary 700 MiB engine upload STILL blocked while K is active!
  const engineStillBlocked = await sendRaw(
    s.url,
    "POST",
    `/dav/spaces/${SPACE_A}/`,
    { ...s.authA, "Tus-Resumable": "1.0.0", "Upload-Length": String(size700) },
  );
  assert.equal(engineStillBlocked.status, 429);

  // Cancel K -> releases hold -> NOW the ordinary 700 MiB engine TUS succeeds!
  const cancelK = await sendRaw(s.url, "DELETE", `/atum/drive-write/v1/operations/${opK}`, s.authA);
  assert.equal(cancelK.status, 200);
  assert.equal(s.uploads.reserved(SUB_A), 0);

  const engineNowAllowed = await sendRaw(
    s.url,
    "POST",
    `/dav/spaces/${SPACE_A}/`,
    { ...s.authA, "Tus-Resumable": "1.0.0", "Upload-Length": String(size700) },
  );
  assert.equal(engineNowAllowed.status, 201);
});

test("Binding Amendment D: atomic SQL invalidation releases hold safely and blocks late claim commit", async t => {
  const s = await setupHarness(t, {
    budget: 1024 * MIB,
    invalidateOnAmbiguousClaim: true,
  });
  const opK = randomUUID();
  const size700 = 700 * MIB;
  const reqBody = JSON.stringify({
    kind: "upload",
    parentId: ROOT_A,
    name: "AtomicInv.mov",
    byteLength: size700,
    mediaType: "video/quicktime",
    onConflict: "keep_both",
    checksum: sha1Of("atomic-inv-hash"),
  });

  let lateCommitFn!: () => ClaimResult;
  s.store.claimHook = async (_subject, _opKey, commit) => {
    lateCommitFn = commit;
    throw new Error("sql_claim_rpc_timeout");
  };

  // Timeout triggers atomic `invalidateUnclaimed` on `opened` version 1 -> version becomes 2 (`failed`).
  const res = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opK, "Content-Type": "application/json" },
    reqBody,
  );
  assert.equal(res.status, 503);
  assert.equal(s.uploads.reserved(SUB_A), 0, "hold released ONLY because SQL atomically invalidated version 1");

  // When the paused claim finally tries to execute, SQL CAS rejects it!
  const lateResult = lateCommitFn();
  assert.equal(lateResult.status, "version_conflict");
  if (lateResult.status === "version_conflict") {
    assert.equal(lateResult.row.state, "failed");
    assert.equal(lateResult.row.reason, "claim_invalidated");
  }
});

test("Binding Amendment D: replay of reserved key with missing ledger reservation applies startup fit-or-hold rule, and losing same-key attempt never releases winner's hold", async t => {
  const s = await setupHarness(t, { budget: 1024 * MIB, deferSnapshotLoad: true });
  const size700 = 700 * MIB;
  const opK = randomUUID();
  const reqObj = {
    kind: "upload",
    parentId: ROOT_A,
    name: "RestartHeld.mov",
    byteLength: size700,
    mediaType: "video/quicktime",
    onConflict: "keep_both",
    checksum: sha1Of("restart-held"),
  };
  const intent = parseOperationIntent(reqObj);

  // Pre-seed a durable SQL `reserved` row from before restart.
  const openRes = await s.store.open("https://mas.test/", SUB_A, {
    operationKey: opK,
    fingerprintHex: intent.fingerprintHex,
    kind: "upload",
    spaceId: SPACE_A,
    parentId: ROOT_A,
    onConflict: "keep_both",
    declaredLength: size700,
    checksum: intent.checksum,
    templateVersion: null,
  });
  assert.equal(openRes.status, "ok");
  const claimRes = await s.store.claim("https://mas.test/", SUB_A, {
    operationKey: opK,
    expectedVersion: 1,
    suffixN: null,
    leafKeyHex: "aa".repeat(32),
    folderNodeId: null,
    budgetBytes: 1024 * MIB,
    providerRemainingBytes: 1024 * MIB,
  });
  assert.equal(claimRes.status, "claimed");

  // Engine admits a 700 MiB TUS upload BEFORE snapshot restores!
  const engineCreate = await sendRaw(
    s.url,
    "POST",
    `/dav/spaces/${SPACE_A}/`,
    { ...s.authA, "Tus-Resumable": "1.0.0", "Upload-Length": String(size700) },
  );
  assert.equal(engineCreate.status, 201);
  const engineLoc = new URL(String(engineCreate.headers.location)).pathname;
  assert.equal(s.uploads.reserved(SUB_A), size700);

  // Now snapshot loads: K does not fit beside the 700 MiB engine upload -> marked `held` (engine NOT evicted!).
  await s.driveWrite.ensureLoaded();
  assert.equal(s.uploads.keyedState(SUB_A, opK), "held");
  assert.equal(s.uploads.reserved(SUB_A), size700);

  // Replay POST for already-reserved key K -> 429 too_many_uploads + Retry-After, ZERO provider calls!
  const callsBefore = s.provider.calls.length;
  const heldReplay = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opK, "Content-Type": "application/json" },
    JSON.stringify(reqObj),
  );
  assert.equal(heldReplay.status, 429);
  assert.equal(heldReplay.headers["retry-after"], "30");
  assert.equal(s.provider.calls.length, callsBefore, "held replay must dispatch nothing to provider");

  // Engine upload completes -> capacity drains -> replay K now fits, acquires live keyed hold, and dispatches!
  const engineFinish = await sendRaw(
    s.url,
    "PATCH",
    engineLoc,
    {
      ...s.authA,
      "Tus-Resumable": "1.0.0",
      "Upload-Offset": String(size700 - 1),
      "Content-Type": "application/offset+octet-stream",
    },
    "z",
  );
  assert.equal(engineFinish.status, 204);
  assert.equal(s.uploads.reserved(SUB_A), 0);

  const admittedReplay = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opK, "Content-Type": "application/json" },
    JSON.stringify(reqObj),
  );
  assert.equal(admittedReplay.status, 200);
  assert.equal(JSON.parse(admittedReplay.body).phase, "uploading");
  assert.equal(s.uploads.keyedState(SUB_A, opK), "active");
  assert.equal(s.uploads.reserved(SUB_A), size700);

  // Single-holder release check: a losing same-key attempt with wrong/absent token NEVER releases winner's hold!
  const wrongToken = Symbol("loser");
  assert.equal(s.uploads.releaseKeyedHold(SUB_A, opK, wrongToken), false);
  const secondAcquire = s.uploads.acquireClaimHold(SUB_A, opK, size700);
  assert.equal(secondAcquire.status, "already_held");
  assert.equal(s.uploads.reserved(SUB_A), size700);
});

// ── Sol R1 P1 Regression Tests (P1-1 through P1-6) ──────────────────────────────────────────

test("P1-1: stale GET hitting version_conflict on upload_lost does NOT release winning finalizing PATCH's reservation", async t => {
  const s = await setupHarness(t, { budget: 1024 * MIB });
  const size700 = 700 * MIB;
  const opKey = randomUUID();
  const checksum = sha1Of("final-chunk");

  // Create a 700 MiB upload (uploading, holding 700 MiB in UploadLedger).
  const createRes = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opKey, "Content-Type": "application/json" },
    JSON.stringify({
      kind: "upload",
      parentId: ROOT_A,
      name: "Race700.mov",
      byteLength: size700,
      mediaType: "video/quicktime",
      onConflict: "keep_both",
      checksum,
    }),
  );
  assert.equal(createRes.status, 201);
  assert.equal(s.uploads.reserved(SUB_A), size700);

  // Advance provider session offset to size700 - 11 so the next 11-byte PATCH is completing.
  const row = await s.store.read("https://mas.test/", SUB_A, opKey);
  assert.ok(row?.transferUrl);
  const fakeSession = s.provider.sessions.get(row.transferUrl)!;
  fakeSession.offset = size700 - 11;

  // Pause GET inside headTusSession (after GET read stale `uploading` version).
  let releaseGetHead!: () => void;
  const getEnteredHead = new Promise<void>(resolve => {
    s.provider.headOverride = async () => {
      resolve();
      await new Promise<void>(r => { releaseGetHead = r; });
      return { status: "gone" };
    };
  });

  const staleGetPromise = sendRaw(s.url, "GET", `/atum/drive-write/v1/operations/${opKey}`, s.authA);
  await getEnteredHead;

  // While GET is paused, completing PATCH wins `uploading -> finalizing` CAS!
  // Hold patchTusChunk response ambiguous so row stays in `finalizing`.
  s.provider.patchOverride = () => ({ status: "ambiguous" });
  const patchRes = await sendRaw(
    s.url,
    "PATCH",
    `/atum/drive-write/v1/operations/${opKey}/transfer`,
    {
      ...s.authA,
      "Tus-Resumable": "1.0.0",
      "Upload-Offset": String(size700 - 11),
      "Content-Type": "application/offset+octet-stream",
    },
    "final-chunk",
  );
  assert.equal(patchRes.status, 503);
  assert.equal((await s.store.read("https://mas.test/", SUB_A, opKey))?.phase, "finalizing");

  // Now let stale GET return `gone` and attempt `settle(failed: upload_lost)` with stale version -> hits version_conflict!
  releaseGetHead();
  const staleGetRes = await staleGetPromise;
  assert.equal(staleGetRes.status, 200);
  assert.equal(JSON.parse(staleGetRes.body).phase, "finalizing");

  // Reservation MUST STILL BE HELD! An ordinary 700 MiB engine upload MUST NOT steal capacity!
  assert.equal(s.uploads.reserved(SUB_A), size700, "losing settlement must NEVER release winning finalizing reservation");
  assert.equal(s.uploads.keyedState(SUB_A, opKey), "active");
  const engineAttempt = await sendRaw(
    s.url,
    "POST",
    `/dav/spaces/${SPACE_A}/`,
    { ...s.authA, "Tus-Resumable": "1.0.0", "Upload-Length": String(size700) },
  );
  assert.equal(engineAttempt.status, 429, "ordinary 700 MiB engine upload cannot steal finalizing capacity");
});

test("P1-2: concurrent same-key POSTs with delayed refusal on attempt 1 never release attempt 2's live hold before provider bind", async t => {
  const s = await setupHarness(t, { budget: 1024 * MIB });
  const size700 = 700 * MIB;
  const opKey = randomUUID();
  const reqBody = JSON.stringify({
    kind: "upload",
    parentId: ROOT_A,
    name: "SameKeyRace.mov",
    byteLength: size700,
    mediaType: "video/quicktime",
    onConflict: "keep_both",
    checksum: sha1Of("same-key-race"),
  });

  // Attempt 1 enters SQL claim and is delayed before returning `name_taken`;
  // Attempt 2 runs right behind it and succeeds!
  let claimCalls = 0;
  let releaseFirstRefusal!: () => void;
  const firstEnteredClaim = new Promise<void>(resolve => {
    s.store.claimHook = async (_subject, _opKey, commit) => {
      claimCalls += 1;
      if (claimCalls === 1) {
        resolve();
        await new Promise<void>(r => { releaseFirstRefusal = r; });
        return { status: "name_taken" };
      }
      return commit();
    };
  });

  let reservedAtBind = -1;
  let keyedStateAtBind = "";
  const origBind = s.provider.bindTusSession.bind(s.provider);
  s.provider.bindOverride = async (transferUrl, key) => {
    reservedAtBind = s.uploads.reserved(SUB_A);
    keyedStateAtBind = s.uploads.keyedState(SUB_A, opKey);
    s.provider.bindOverride = undefined;
    return origBind("token-a", SPACE_A, transferUrl, key);
  };

  const post1 = sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opKey, "Content-Type": "application/json" },
    reqBody,
  );
  await firstEnteredClaim;

  // Launch concurrent same-key POST 2 while POST 1 is in flight inside claim!
  const post2 = sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opKey, "Content-Type": "application/json" },
    reqBody,
  );
  await new Promise(resolve => setTimeout(resolve, 20));
  releaseFirstRefusal();

  const [r1, r2] = await Promise.all([post1, post2]);
  assert.equal(r1.status, 409);
  assert.equal(r2.status, 200);
  assert.equal(JSON.parse(r2.body).phase, "uploading");
  assert.equal(reservedAtBind, size700, "winner MUST enter provider bind with its 700 MiB hold intact");
  assert.equal(keyedStateAtBind, "active");
  assert.equal(s.uploads.reserved(SUB_A), size700);
});

test("P1-3: DELETE winning uploading -> cancelling while non-completing PATCH buffers body forwards 0 bytes to provider", async t => {
  const s = await setupHarness(t);
  const opKey = randomUUID();
  const createRes = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": opKey, "Content-Type": "application/json" },
    JSON.stringify({
      kind: "upload",
      parentId: ROOT_A,
      name: "CancelWhileBuffering.bin",
      byteLength: 100,
      mediaType: "application/octet-stream",
      onConflict: "keep_both",
      checksum: sha1Of("a".repeat(100)),
    }),
  );
  assert.equal(createRes.status, 201);

  const patchCallsBefore = s.provider.calls.filter(c => c.startsWith("patchTusChunk:")).length;

  // Open a slow non-completing PATCH (20 of 100 bytes), send first 10 bytes, then wait for DELETE!
  const url = new URL(s.url);
  const patchPromise = new Promise<{ status: number; body: string }>((resolve, reject) => {
    const req = httpRequest(
      {
        host: url.hostname,
        port: url.port,
        method: "PATCH",
        path: `/atum/drive-write/v1/operations/${opKey}/transfer`,
        headers: {
          ...s.authA,
          "Tus-Resumable": "1.0.0",
          "Upload-Offset": "0",
          "Content-Type": "application/offset+octet-stream",
          "Content-Length": "20",
        },
      },
      res => {
        const chunks: Buffer[] = [];
        res.on("data", c => chunks.push(Buffer.from(c)));
        res.on("end", () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString("utf8") }));
      },
    );
    req.on("error", reject);
    req.write("0123456789");
    // Give ingress time to read `uploading` and begin buffering, then issue DELETE before finishing body!
    setTimeout(async () => {
      try {
        const delRes = await sendRaw(s.url, "DELETE", `/atum/drive-write/v1/operations/${opKey}`, s.authA);
        assert.equal(delRes.status, 200);
        assert.equal(JSON.parse(delRes.body).state, "failed");
        assert.equal(JSON.parse(delRes.body).reason, "cancelled");
        req.end("abcdefghij");
      } catch (err) {
        reject(err);
      }
    }, 30);
  });

  const patchReply = await patchPromise;
  assert.equal(patchReply.status, 409, "buffered non-completing PATCH must be aborted once DELETE won cancel");
  const patchCallsAfter = s.provider.calls.filter(c => c.startsWith("patchTusChunk:")).length;
  assert.equal(patchCallsAfter, patchCallsBefore, "0 bytes may be forwarded to provider after cancel");
});

test("P1-4: post-restart replay of finalizing upload & template NEVER settles failed/conflict, and loose 409 message text is not conflict", async t => {
  // Part A: Simulated process restart (fresh engine instance with empty in-memory state!)
  const s1 = await setupHarness(t);
  const uploadKey = randomUUID();
  const uploadBytes = Buffer.from("restart-upload-123", "utf8");
  const upCreate = await sendRaw(
    s1.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s1.authA, "Atum-Operation-Key": uploadKey, "Content-Type": "application/json" },
    JSON.stringify({
      kind: "upload",
      parentId: ROOT_A,
      name: "RestartFinalizing.bin",
      byteLength: uploadBytes.byteLength,
      mediaType: "application/octet-stream",
      onConflict: "keep_both",
      checksum: sha1Of(uploadBytes),
    }),
  );
  assert.equal(upCreate.status, 201);

  // First completing PATCH transitions `uploading -> finalizing` and times out (`ambiguous`).
  s1.provider.patchOverride = () => ({ status: "ambiguous" });
  const upPatch1 = await sendRaw(
    s1.url,
    "PATCH",
    `/atum/drive-write/v1/operations/${uploadKey}/transfer`,
    { ...s1.authA, "Tus-Resumable": "1.0.0", "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream" },
    uploadBytes,
  );
  assert.equal(upPatch1.status, 503);
  assert.equal((await s1.store.read("https://mas.test/", SUB_A, uploadKey))?.phase, "finalizing");

  // Also create a template operation that enters `finalizing` and gets `ambiguous` on its first attempt.
  const tplKey = randomUUID();
  const tplBody = JSON.stringify({ kind: "document", parentId: ROOT_A, name: "RestartNote", onConflict: "fail" });
  const tpl1 = await sendRaw(
    s1.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s1.authA, "Atum-Operation-Key": tplKey, "Content-Type": "application/json" },
    tplBody,
  );
  assert.equal(tpl1.status, 202);
  assert.equal((await s1.store.read("https://mas.test/", SUB_A, tplKey))?.phase, "finalizing");

  // Simulate FULL PROCESS RESTART: new UploadLedger + new DriveWriteEngine wired to the SAME durable SQL store!
  const freshUploads = new UploadLedger(1024 * MIB, s1.now);
  const restartedConfig: DriveIngressConfig = {
    issuer: "https://mas.test/",
    companionClientId: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
    introspectionClientId: "reader",
    introspectionClientSecret: "fixture",
    openCloudOrigin: "http://127.0.0.1:1/",
    publicOrigin: "https://drive.test/",
    openCloudTransferOrigin: "http://127.0.0.1:9140/",
    supabaseUrl: "https://sql.test/",
    supabaseApiKey: "public",
    authorityToken: "narrow",
    allowInsecureTransport: true,
  };
  const restartedEngine = createDriveWriteEngine({
    config: restartedConfig,
    store: s1.store,
    uploads: freshUploads,
    provider: s1.provider,
    enabled: true,
    grants: new Set(["upload", "document", "spreadsheet", "folder"]),
    now: s1.now,
    log: () => {},
  });
  const restartedIngress = createDriveIngress(restartedConfig, {
    introspect: async () => SUB_A,
    subjectCheck: async () => ({ known: true, kind: "human", state: "active", boundAsAgent: false, mappingState: "active", personalSpaceId: SPACE_A }),
    uploads: freshUploads,
    driveWrite: restartedEngine,
    log: () => {},
  });
  const restartedUrl = await listen(restartedIngress);
  t.after(async () => { await close(restartedIngress); });

  // After restart, provider returns 409 conflict / 412 stale_parent on replay of the already-finalizing rows!
  // Neither upload nor template replay may EVER settle immutable `conflict` or `failed`!
  s1.provider.patchOverride = () => ({ status: "conflict" });
  const upReplayAfterRestart = await sendRaw(
    restartedUrl,
    "PATCH",
    `/atum/drive-write/v1/operations/${uploadKey}/transfer`,
    { ...s1.authA, "Tus-Resumable": "1.0.0", "Upload-Offset": "0", "Content-Type": "application/offset+octet-stream" },
    uploadBytes,
  );
  assert.equal(upReplayAfterRestart.status, 503);
  const upRowAfter = await s1.store.read("https://mas.test/", SUB_A, uploadKey);
  assert.equal(upRowAfter?.state, "pending");
  assert.equal(upRowAfter?.phase, "finalizing", "post-restart upload replay must NEVER settle conflict/failed");

  s1.provider.patchOverride = () => ({ status: "stale_parent" });
  const tplReplayAfterRestart = await sendRaw(
    restartedUrl,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s1.authA, "Atum-Operation-Key": tplKey, "Content-Type": "application/json" },
    tplBody,
  );
  assert.equal(tplReplayAfterRestart.status, 202);
  const tplRowAfter = await s1.store.read("https://mas.test/", SUB_A, tplKey);
  assert.equal(tplRowAfter?.state, "pending");
  assert.equal(tplRowAfter?.phase, "finalizing", "post-restart template replay must NEVER settle failed");

  // Part B: Strict structured 409 parsing (real XML element tree; NEVER match comments, CDATA, nested/non-error elements, or free-text!)
  const freeTextXml = `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>Sabre\\DAV\\Exception\\Conflict</s:exception><s:message>Resource already_exists or locked</s:message></d:error>`;
  assert.equal(classify409Error(new Response(freeTextXml, { status: 409 }), freeTextXml), "ambiguous");

  const commentSpoofXml = `<?xml version="1.0" encoding="utf-8"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><!-- <s:error-code>already_exists</s:error-code> --><s:message>busy</s:message></d:error>`;
  assert.equal(classify409Error(new Response(commentSpoofXml, { status: 409 }), commentSpoofXml), "ambiguous");

  const cdataSpoofXml = `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:message><![CDATA[<s:error-code>already_exists</s:error-code><d:item-already-exists/>]]></s:message></d:error>`;
  assert.equal(classify409Error(new Response(cdataSpoofXml, { status: 409 }), cdataSpoofXml), "ambiguous");

  const rootCdataSpoofXml = `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><![CDATA[<s:error-code>already_exists</s:error-code>]]></d:error>`;
  assert.equal(classify409Error(new Response(rootCdataSpoofXml, { status: 409 }), rootCdataSpoofXml), "ambiguous");

  const nonDavRootSpoofXml = `<html xmlns:s="http://sabredav.org/ns"><body><s:error-code>already_exists</s:error-code></body></html>`;
  assert.equal(classify409Error(new Response(nonDavRootSpoofXml, { status: 409 }), nonDavRootSpoofXml), "ambiguous");

  const nestedSpoofXml = `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:message><s:error-code>already_exists</s:error-code></s:message></d:error>`;
  assert.equal(classify409Error(new Response(nestedSpoofXml, { status: 409 }), nestedSpoofXml), "ambiguous");

  const malformedXml = `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:error-code>already_exists</s:error-code>`;
  assert.equal(classify409Error(new Response(malformedXml, { status: 409 }), malformedXml), "ambiguous");

  const dupRawAttrXml = `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns" a="1" a="2"><s:error-code>already_exists</s:error-code></d:error>`;
  assert.equal(classify409Error(new Response(dupRawAttrXml, { status: 409 }), dupRawAttrXml), "ambiguous");

  const dupExpandedAttrXml = `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns" xmlns:a="urn:same" xmlns:b="urn:same" a:k="1" b:k="2"><s:error-code>already_exists</s:error-code></d:error>`;
  assert.equal(classify409Error(new Response(dupExpandedAttrXml, { status: 409 }), dupExpandedAttrXml), "ambiguous");

  const foreignRootXml = `<x:error xmlns:x="urn:foreign"><x:error-code>already_exists</x:error-code></x:error>`;
  assert.equal(classify409Error(new Response(foreignRootXml, { status: 409 }), foreignRootXml), "ambiguous");

  const foreignChildXml = `<d:error xmlns:d="DAV:" xmlns:x="urn:foreign"><x:error-code>already_exists</x:error-code></d:error>`;
  assert.equal(classify409Error(new Response(foreignChildXml, { status: 409 }), foreignChildXml), "ambiguous");

  const unboundPrefixXml = `<d:error xmlns:d="DAV:"><s:error-code>already_exists</s:error-code></d:error>`;
  assert.equal(classify409Error(new Response(unboundPrefixXml, { status: 409 }), unboundPrefixXml), "ambiguous");

  // Sol R4: malformed PIs, uppercase/late XMLDecl, and illegal XML 1.0 control chars / lone surrogates -> null & ambiguous!
  for (const badXml of [
    `<? bad?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:error-code>already_exists</s:error-code></d:error>`,
    `<?XML version="1.0"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:error-code>already_exists</s:error-code></d:error>`,
    ` <?xml version="1.0"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:error-code>already_exists</s:error-code></d:error>`,
    `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><?xml version="1.0"?><s:error-code>already_exists</s:error-code></d:error>`,
    `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:error-code>already_exists</s:error-code>\u0001</d:error>`,
    `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:error-code>already_exists</s:error-code>\u0000</d:error>`,
    `<d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:error-code>already_exists</s:error-code>\uD800</d:error>`,
  ]) {
    assert.equal(parseXmlDocument(badXml), null);
    assert.equal(classify409Error(new Response(badXml, { status: 409 }), badXml), "ambiguous");
  }

  const freeTextJson = JSON.stringify({ message: "file already_exists in parent" });
  assert.equal(classify409Error(new Response(freeTextJson, { status: 409 }), freeTextJson), "ambiguous");

  const structuredXml = `<?xml version="1.0" encoding="utf-8"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:error-code>item_already_exists</s:error-code><s:message>exists</s:message></d:error>`;
  assert.equal(classify409Error(new Response(structuredXml, { status: 409 }), structuredXml), "conflict");

  const structuredJson = JSON.stringify({ code: "ERR_OFFSET_MISMATCH", message: "offset differs" });
  assert.equal(classify409Error(new Response(structuredJson, { status: 409 }), structuredJson), "offset_mismatch");
});

test("P1-5: folder receipt requires provider creation proof (no ingress clock fallback) and mismatched parentIdAtCreation seals unknown + latches grant off", async t => {
  const s = await setupHarness(t);

  // (a) Echo-only 201 with NO inline proof and NO by-ID proof yet -> MUST NOT commit with ingress clock!
  const op1 = randomUUID();
  let node1 = "";
  s.provider.folderOverride = (_leaf, _op, nodeId) => {
    node1 = nodeId;
    return { status: "created", proof: null };
  };
  const r1 = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": op1, "Content-Type": "application/json" },
    JSON.stringify({ kind: "folder", parentId: ROOT_A, name: "NeedsProof", onConflict: "fail" }),
  );
  assert.equal(r1.status, 202, "echo-only 201 without creation proof must stay pending/dispatched");
  const d1 = JSON.parse(r1.body);
  assert.equal(d1.state, "pending");
  assert.equal(d1.phase, "dispatched");
  assert.equal(d1.receipt, null);

  // Once provider creation proof becomes readable by ID F, GET commits with exact provider timestamp!
  const providerTimestamp = "2026-12-13T12:34:56Z";
  s.provider.evidence.set(node1, {
    status: "found",
    inTrash: false,
    proof: { kind: "folder", operationKey: op1, parentIdAtCreation: ROOT_A, createdAt: providerTimestamp },
    current: { present: true, inTrash: false, name: "NeedsProof", parentId: ROOT_A, etag: `"e"`, size: 0, sameContentAsReceipt: null },
    currentChecksum: null,
  });
  const r1Get = await sendRaw(s.url, "GET", `/atum/drive-write/v1/operations/${op1}`, s.authA);
  const d1Committed = JSON.parse(r1Get.body);
  assert.equal(d1Committed.state, "committed");
  assert.equal(d1Committed.receipt.createdAt, providerTimestamp);
  assert.equal(d1Committed.receipt.parentIdAtCreation, ROOT_A);

  // (b) Provider proof carries DIFFERENT parentIdAtCreation -> sealed unknown + folder grant latched OFF!
  const op2 = randomUUID();
  const wrongParent = `${SPACE_A}!99999999-9999-4999-8999-999999999999`;
  s.provider.folderOverride = (_leaf, opKey) => ({
    status: "created",
    proof: { kind: "folder", operationKey: opKey, parentIdAtCreation: wrongParent, createdAt: providerTimestamp },
  });
  const r2 = await sendRaw(
    s.url,
    "POST",
    "/atum/drive-write/v1/operations",
    { ...s.authA, "Atum-Operation-Key": op2, "Content-Type": "application/json" },
    JSON.stringify({ kind: "folder", parentId: ROOT_A, name: "WrongParentProof", onConflict: "fail" }),
  );
  assert.equal(r2.status, 200);
  const d2 = JSON.parse(r2.body);
  assert.equal(d2.state, "unknown");
  assert.equal(d2.sealed, true);
  assert.equal(d2.reason, "proof_mismatch");
  assert.ok(s.driveWrite.latchedOffGrants().has("folder"), "proof mismatch MUST latch folder grant off");
});

test("P1-6: openCloudDriveWriteProvider parent preflight fails closed on missing <path> for non-root parent and empty/parentless 207 listing", async t => {
  const nonRootParent = `${SPACE_A}!55555555-5555-4555-8555-555555555555`;
  let metaXmlResponse = "";
  let listXmlResponse = "";

  const davServer = createServer(async (req, res) => {
    for await (const _ of req) { /* drain */ }
    if (req.method === "PROPFIND" && req.headers.depth === "0") {
      res.writeHead(207, { "content-type": "application/xml" });
      res.end(metaXmlResponse);
      return;
    }
    if (req.method === "PROPFIND" && req.headers.depth === "1") {
      res.writeHead(207, { "content-type": "application/xml" });
      res.end(listXmlResponse);
      return;
    }
    res.writeHead(404);
    res.end();
  });
  const davOrigin = await listen(davServer);
  t.after(async () => { await close(davServer); });

  const cfg: DriveIngressConfig = {
    issuer: "https://mas.test/",
    companionClientId: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
    introspectionClientId: "reader",
    introspectionClientSecret: "fixture",
    openCloudOrigin: davOrigin,
    publicOrigin: "https://drive.test/",
    openCloudTransferOrigin: davOrigin,
    supabaseUrl: "https://sql.test/",
    supabaseApiKey: "public",
    authorityToken: "narrow",
    allowInsecureTransport: true,
  };
  const realProvider = openCloudDriveWriteProvider(cfg);

  // (a) Non-root parent missing <path> -> MUST fail closed (`stale_parent`)!
  metaXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response></d:multistatus>`;
  listXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id></d:prop></d:propstat></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "stale_parent" },
    "missing <path> on non-root parent must fail closed",
  );

  // (b) Non-root parent with valid <path>, but Depth: 1 207 has ZERO <d:response> entries -> MUST fail closed (`listing_incomplete`)!
  metaXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id><oc:path>/Projects/Sub</oc:path><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response></d:multistatus>`;
  listXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "listing_incomplete" },
    "empty 207 multistatus with zero response entries must fail closed",
  );

  // (c) Depth: 1 207 missing parent's own matching <oc:id> entry -> MUST fail closed (`listing_incomplete`)!
  listXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${ROOT_A}</oc:id><d:displayname>Other</d:displayname></d:prop></d:propstat></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "listing_incomplete" },
    "207 missing parent's own matching response entry must fail closed",
  );

  // (c2) Depth: 1 207 whose ONLY matching parent <d:response> is inside an XML comment -> MUST fail closed!
  listXmlResponse = `<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><!-- <d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id></d:prop></d:propstat></d:response> --></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "listing_incomplete" },
    "commented-out parent <d:response> in 207 must fail closed",
  );

  // (c3) Depth: 1 207 whose ONLY matching parent <d:response> is inside CDATA -> MUST fail closed!
  listXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><![CDATA[<d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id></d:prop></d:propstat></d:response>]]></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "listing_incomplete" },
    "CDATA parent <d:response> in 207 must fail closed",
  );

  // (c4) Depth: 0 metadata whose <oc:path> or <d:collection/> only appears inside an XML comment -> MUST fail closed!
  metaXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id><!-- <oc:path>/Projects/Sub</oc:path><d:resourcetype><d:collection/></d:resourcetype> --></d:prop></d:propstat></d:response></d:multistatus>`;
  listXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id></d:prop></d:propstat></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "stale_parent" },
    "commented-out <oc:path> and <d:collection/> in Depth:0 meta must fail closed",
  );

  // (c5) Sol R3: Duplicate attribute in 207 listing XML -> MUST fail closed!
  metaXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id><oc:path>/Projects/Sub</oc:path><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response></d:multistatus>`;
  listXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" dup="1" dup="2"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id></d:prop></d:propstat></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "listing_incomplete" },
    "duplicate attribute in 207 listing must fail closed",
  );

  // (c6) Sol R3: Foreign namespace <x:multistatus xmlns:x="urn:foreign"> -> MUST fail closed!
  listXmlResponse = `<x:multistatus xmlns:x="urn:foreign" xmlns:oc="http://owncloud.org/ns"><x:response><x:propstat><x:status>HTTP/1.1 200 OK</x:status><x:prop><oc:id>${nonRootParent}</oc:id></x:prop></x:propstat></x:response></x:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "listing_incomplete" },
    "foreign namespace multistatus must fail closed",
  );

  // (c7) Sol R3: Foreign namespace <x:id> inside valid DAV:multistatus -> MUST fail closed!
  listXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:x="urn:foreign"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><x:id>${nonRootParent}</x:id></d:prop></d:propstat></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "listing_incomplete" },
    "foreign namespace property id must not satisfy parent check",
  );

  // (d) Valid non-root parent with explicit <path> + matching parent <d:response> + child -> succeeds!
  listXmlResponse = `<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id></d:prop></d:propstat></d:response><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:name>Existing.md</oc:name></d:prop></d:propstat></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "ok", childNames: ["Existing.md"] },
  );

  // (e) Sol R3: readNodeEvidence receiving <d:response> with NO <d:propstat>/<d:prop> (or non-200 propstat)
  // MUST fail closed (`unreachable`) and NEVER report `present: true`!
  metaXmlResponse = `<d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/meta/${nonRootParent}</d:href></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.readNodeEvidence("tok", SPACE_A, nonRootParent, "folder"),
    { status: "unreachable" },
    "readNodeEvidence without DAV:propstat/DAV:prop must never report present: true",
  );

  metaXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 404 Not Found</d:status><d:prop><oc:id>${nonRootParent}</oc:id></d:prop></d:propstat></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.readNodeEvidence("tok", SPACE_A, nonRootParent, "folder"),
    { status: "unreachable" },
    "readNodeEvidence with only 404 propstat must never report present: true",
  );

  // (f) Sol R4: <d:status>HTTP/1.1 404 Object 200 missing</d:status> MUST be rejected in BOTH parent preflight and readNodeEvidence!
  metaXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 404 Object 200 missing</d:status><d:prop><oc:id>${nonRootParent}</oc:id><oc:path>/Projects/Sub</oc:path><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response></d:multistatus>`;
  assert.deepEqual(
    await realProvider.verifyParentAndList("tok", SPACE_A, nonRootParent),
    { status: "stale_parent" },
    "404 status containing '200' in reason phrase must be rejected in parent preflight",
  );
  assert.deepEqual(
    await realProvider.readNodeEvidence("tok", SPACE_A, nonRootParent, "folder"),
    { status: "unreachable" },
    "404 status containing '200' in reason phrase must be rejected in readNodeEvidence",
  );

  // (g) Sol R4: Vendor-namespace <oc:getetag> MUST NOT populate DAV:getetag!
  metaXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id><oc:name>Sub</oc:name><oc:getetag>"spoofed-vendor-etag"</oc:getetag></d:prop></d:propstat></d:response></d:multistatus>`;
  const evVendorEtag = await realProvider.readNodeEvidence("tok", SPACE_A, nonRootParent, "folder");
  assert.equal(evVendorEtag.status, "found");
  if (evVendorEtag.status === "found") {
    assert.equal(evVendorEtag.current.etag, "", "vendor <oc:getetag> must never populate DAV:getetag");
  }

  metaXmlResponse = `<d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:response><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:id>${nonRootParent}</oc:id><oc:name>Sub</oc:name><d:getetag>"real-dav-etag"</d:getetag></d:prop></d:propstat></d:response></d:multistatus>`;
  const evRealEtag = await realProvider.readNodeEvidence("tok", SPACE_A, nonRootParent, "folder");
  assert.equal(evRealEtag.status, "found");
  if (evRealEtag.status === "found") {
    assert.equal(evRealEtag.current.etag, `"real-dav-etag"`);
  }
});

test("P1-5 cross-seam: readNodeEvidence recovers S6 proof from native POSIX trashbin using opaque node ID key", async () => {
  const opaqueNodeId = "99999999-9999-4999-8999-999999999999";
  const compoundNodeId = `${SPACE_A}!${opaqueNodeId}`;
  const opKey = "aaaaaaaa-1111-4222-8333-bbbbbbbbbbbb";
  const sha1 = "2ef7bde608ce5404e97d5f042f95f89f1c232871";
  const proofStr = `v1:${opKey}:${ROOT_A}:${sha1}:11:2026-12-13T12:34:56.000000Z`;
  const folderProofStr = `v1:${opKey}:${ROOT_A}:2026-12-13T12:34:56.000000Z`;

  const seenPaths: string[] = [];
  let mode: "file" | "folder" = "file";

  // Emulate real OpenCloud 7.2.5 ocdav/trashbin.go + posix/trashbin/trashbin.go:
  // /dav/meta/<compound> returns 404 once trashed;
  // /dav/spaces/trash-bin/<spaceId>/<opaqueKey> returns 207 ONLY for the opaque
  // node ID key (404 for compound IDs!), using exact formatTrashPropfind XML!
  const trashXml = () =>
    mode === "file"
      ? `<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/spaces/trash-bin/${encodeURIComponent(SPACE_A)}/${opaqueNodeId}</d:href><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:trashbin-original-filename>trashed-note.md</oc:trashbin-original-filename><oc:trashbin-original-location>Docs/trashed-note.md</oc:trashbin-original-location><oc:trashbin-delete-timestamp>1765629296</oc:trashbin-delete-timestamp><oc:trashbin-delete-datetime>Sun, 13 Dec 2026 12:34:56 +0000</oc:trashbin-delete-datetime><d:resourcetype></d:resourcetype><d:getcontentlength>11</d:getcontentlength><oc:spaceid>${SPACE_A}</oc:spaceid><atum-create-proof xmlns="https://atumplatform.com/ns">${proofStr}</atum-create-proof></d:prop></d:propstat></d:response></d:multistatus>`
      : `<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns" xmlns:oc="http://owncloud.org/ns"><d:response><d:href>/dav/spaces/trash-bin/${encodeURIComponent(SPACE_A)}/${opaqueNodeId}/</d:href><d:propstat><d:status>HTTP/1.1 200 OK</d:status><d:prop><oc:trashbin-original-filename>TrashedFolder</oc:trashbin-original-filename><oc:trashbin-original-location>TrashedFolder</oc:trashbin-original-location><oc:trashbin-delete-timestamp>1765629296</oc:trashbin-delete-timestamp><oc:trashbin-delete-datetime>Sun, 13 Dec 2026 12:34:56 +0000</oc:trashbin-delete-datetime><d:resourcetype><d:collection/></d:resourcetype><oc:size>0</oc:size><oc:spaceid>${SPACE_A}</oc:spaceid><atum-create-proof xmlns="https://atumplatform.com/ns">${folderProofStr}</atum-create-proof></d:prop></d:propstat></d:response></d:multistatus>`;

  const provider = openCloudDriveWriteProvider(
    {
      issuer: "https://mas.test/",
      companionClientId: "01JDRVCMPNXQ7R8S9T0V2W3X4Y",
      introspectionClientId: "reader",
      introspectionClientSecret: "fixture",
      openCloudOrigin: "http://127.0.0.1:9200",
      publicOrigin: "https://drive.test",
      openCloudTransferOrigin: "http://127.0.0.1:9140",
      supabaseUrl: "https://sql.test",
      supabaseApiKey: "k",
      authorityToken: "t",
      allowInsecureTransport: true,
    },
    (async (input: string | URL, init?: RequestInit) => {
      const u = new URL(typeof input === "string" ? input : input.toString());
      assert.equal(init?.body, '<d:propfind xmlns:d="DAV:"><d:allprop/><d:include><atum-create-proof xmlns="https://atumplatform.com/ns"/></d:include></d:propfind>');
      seenPaths.push(u.pathname);
      if (u.pathname === `/dav/meta/${encodeURIComponent(compoundNodeId)}`) {
        return new Response("", { status: 404 });
      }
      if (u.pathname === `/dav/spaces/trash-bin/${encodeURIComponent(SPACE_A)}/${encodeURIComponent(opaqueNodeId)}`) {
        return new Response(trashXml(), { status: 207, headers: { "content-type": "application/xml; charset=utf-8" } });
      }
      // Compound ID at trash-bin returns 404 exactly like native posix/trashbin.go!
      return new Response("", { status: 404 });
    }) as typeof fetch,
  );

  // 1. Trashed file proof recovery
  const fileEv = await provider.readNodeEvidence("tok", SPACE_A, compoundNodeId, "upload");
  assert.deepEqual(seenPaths, [
    `/dav/meta/${encodeURIComponent(compoundNodeId)}`,
    `/dav/spaces/trash-bin/${encodeURIComponent(SPACE_A)}/${opaqueNodeId}`,
  ]);
  assert.equal(fileEv.status, "found");
  if (fileEv.status === "found") {
    assert.equal(fileEv.inTrash, true);
    assert.equal(fileEv.current.inTrash, true);
    assert.equal(fileEv.current.name, "trashed-note.md");
    assert.equal(fileEv.current.size, 11);
    assert.deepEqual(fileEv.proof, {
      kind: "file",
      operationKey: opKey,
      parentIdAtCreation: ROOT_A,
      checksum: `sha1 ${sha1}`,
      size: 11,
      publishedAt: "2026-12-13T12:34:56.000000Z",
    });
  }

  // 2. Trashed folder proof recovery
  mode = "folder";
  seenPaths.length = 0;
  const folderEv = await provider.readNodeEvidence("tok", SPACE_A, compoundNodeId, "folder");
  assert.deepEqual(seenPaths, [
    `/dav/meta/${encodeURIComponent(compoundNodeId)}`,
    `/dav/spaces/trash-bin/${encodeURIComponent(SPACE_A)}/${opaqueNodeId}`,
  ]);
  assert.equal(folderEv.status, "found");
  if (folderEv.status === "found") {
    assert.equal(folderEv.inTrash, true);
    assert.equal(folderEv.current.name, "TrashedFolder");
    assert.deepEqual(folderEv.proof, {
      kind: "folder",
      operationKey: opKey,
      parentIdAtCreation: ROOT_A,
      createdAt: "2026-12-13T12:34:56.000000Z",
    });
  }
});
