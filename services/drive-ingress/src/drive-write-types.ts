import { createHash } from "node:crypto";
import type { IncomingMessage, ServerResponse } from "node:http";
import type { IngressFacts } from "./ingress.ts";
import { excluded } from "./workspace-rules.ts";

export const DRIVE_WRITE_CONTRACT = "atum.drive-write/1" as const;
export const MOBILE_DRIVE_V2_PROFILE = "atum.mobile-drive/2" as const;
export const DRIVE_WRITE_PREFIX = "/atum/drive-write/v1" as const;

export const DRIVE_WRITE_LIMITS = Object.freeze({
  maxUploadBytes: 1_073_741_824,
  maxChunkBytes: 16_777_216,
  maxNameBytes: 255,
  maxLiveOperations: 64,
  maxUnclaimedIntents: 128,
  maxKeepBothSuffix: 50,
} as const);

export interface FrozenTemplateSpec {
  readonly extension: "md" | "csv";
  readonly version: "md-empty/1" | "csv-empty/1";
  readonly bytes: Buffer;
  readonly byteLength: number;
  readonly sha1: string;
  readonly checksum: string;
  readonly mediaType: string;
}

export const FROZEN_TEMPLATES: Readonly<{
  document: FrozenTemplateSpec;
  spreadsheet: FrozenTemplateSpec;
}> = Object.freeze({
  document: Object.freeze({
    extension: "md",
    version: "md-empty/1",
    bytes: Buffer.from("\n", "utf8"),
    byteLength: 1,
    sha1: "adc83b19e793491b1c6ea0fd8b46cd9f32e592fc",
    checksum: "sha1 adc83b19e793491b1c6ea0fd8b46cd9f32e592fc",
    mediaType: "text/markdown",
  }),
  spreadsheet: Object.freeze({
    extension: "csv",
    version: "csv-empty/1",
    bytes: Buffer.from("\r\n", "utf8"),
    byteLength: 2,
    sha1: "ba8ab5a0280b953aa97435ff8946cbcbb2755a27",
    checksum: "sha1 ba8ab5a0280b953aa97435ff8946cbcbb2755a27",
    mediaType: "text/csv",
  }),
});

export type WriteKind = "upload" | "document" | "spreadsheet" | "folder";
export const WRITE_KINDS: readonly WriteKind[] = ["upload", "document", "spreadsheet", "folder"];
export type OnConflict = "fail" | "keep_both";
export type OperationState = "pending" | "committed" | "conflict" | "failed" | "unknown";
export type OperationPhase =
  | "opened"
  | "reserved"
  | "dispatched"
  | "uploading"
  | "finalizing"
  | "cancelling"
  | "committed"
  | "conflict"
  | "failed"
  | "unknown";

export interface FileReceipt {
  id: string;
  parentIdAtCreation: string;
  size: number;
  checksum: string;
  publishedAt: string;
}

export interface FolderReceipt {
  id: string;
  parentIdAtCreation: string;
  createdAt: string;
}

export type OperationReceipt = FileReceipt | FolderReceipt;

export interface CurrentObservation {
  present: boolean;
  inTrash: boolean;
  name: string;
  parentId: string;
  etag: string;
  size: number;
  sameContentAsReceipt: boolean | null;
}

export interface TransferView {
  offset: number;
  length: number;
  expiresAt: string;
}

export interface OperationDocument {
  schemaVersion: 1;
  operationKey: string;
  kind: WriteKind;
  version: number;
  state: OperationState;
  phase: OperationPhase;
  sealed: boolean;
  transfer: TransferView | null;
  receipt: OperationReceipt | null;
  current: CurrentObservation | null;
  reason: string | null;
  retryAfterSeconds: number | null;
  resume: "repost" | null;
}

export interface CapabilityDocument {
  schemaVersion: 1;
  contract: typeof DRIVE_WRITE_CONTRACT;
  profiles: [typeof MOBILE_DRIVE_V2_PROFILE];
  rollout: "on" | "off";
  space: {
    kind: "personal";
    eligible: boolean;
    id: string;
    rootId: string;
  };
  grants: WriteKind[];
  templates: {
    document: { extension: "md"; version: "md-empty/1" };
    spreadsheet: { extension: "csv"; version: "csv-empty/1" };
  };
  limits: {
    maxUploadBytes: number;
    maxChunkBytes: number;
    maxNameBytes: number;
    maxLiveOperations: number;
  };
  quota: {
    state: "finite" | "unlimited" | "unknown";
    remainingBytes: number | null;
  };
  teamSpace: {
    grants: [];
  };
}

export interface ParsedOperationIntent {
  kind: WriteKind;
  parentId: string;
  name: string;
  onConflict: OnConflict;
  byteLength: number;
  mediaType: string | null;
  checksum: string | null;
  templateVersion: "md-empty/1" | "csv-empty/1" | null;
  fingerprintHex: string;
}

export interface DriveWriteRow {
  operationKey: string;
  fingerprintHex: string;
  kind: WriteKind;
  spaceId: string;
  parentId: string;
  onConflict: OnConflict;
  declaredLength: number;
  checksum: string | null;
  templateVersion: string | null;
  suffixN: number | null;
  leafKeyHex: string | null;
  nodeId: string | null;
  state: OperationState;
  phase: OperationPhase;
  sealed: boolean;
  version: number;
  reason: string | null;
  transferUrl: string | null;
  providerSessionId: string | null;
  dispatchDeadlineMs: number | null;
  sessionDeadlineMs: number | null;
  finalizeDeadlineMs: number | null;
  parentIdAtCreation: string | null;
  publishedSize: number | null;
  publishedChecksum: string | null;
  publishedAt: string | null;
  createdAtMs: number;
  updatedAtMs: number;
  finalAtMs: number | null;
}

export type OpenResult =
  | { status: "ok"; row: DriveWriteRow; created: boolean }
  | { status: "key_reused" }
  | { status: "too_many_intents" }
  | { status: "suspended" };

export type ClaimResult =
  | { status: "claimed"; row: DriveWriteRow }
  | { status: "name_taken" }
  | { status: "too_many_operations" }
  | { status: "quota_exceeded" }
  | { status: "version_conflict"; row: DriveWriteRow }
  | { status: "suspended" };

export type InvalidateUnclaimedResult =
  | { status: "invalidated"; row: DriveWriteRow }
  | { status: "version_conflict"; row: DriveWriteRow }
  | { status: "not_found" }
  | { status: "suspended" };

export type AdvanceStep =
  | { step: "session"; transferUrl: string }
  | { step: "bind"; nodeId: string; providerSessionId: string; sessionDeadlineMs: number }
  | { step: "dispatch"; dispatchDeadlineMs: number }
  | { step: "finalize"; finalizeDeadlineMs: number }
  | { step: "cancel" };

export type AdvanceResult =
  | { status: "advanced"; row: DriveWriteRow }
  | { status: "version_conflict"; row: DriveWriteRow }
  | { status: "invalid_phase"; row: DriveWriteRow }
  | { status: "not_found" }
  | { status: "suspended" };

export type SettleInput =
  | {
      outcome: "committed";
      expectedVersion: number;
      nodeId: string;
      parentIdAtCreation: string;
      publishedSize: number | null;
      publishedChecksum: string | null;
      publishedAt: string;
    }
  | {
      outcome: "conflict";
      expectedVersion: number;
      ground: "no_finish_possible" | "authoritative_refusal";
      reason?: string;
    }
  | {
      outcome: "failed";
      expectedVersion: number;
      ground: "no_finish_possible" | "authoritative_refusal";
      reason: string;
    }
  | {
      outcome: "unknown_sealed";
      expectedVersion: number;
      reason: string;
    };

export type SettleResult =
  | { status: "settled"; row: DriveWriteRow }
  | { status: "version_conflict"; row: DriveWriteRow }
  | { status: "rejected"; row: DriveWriteRow; reason: string }
  | { status: "not_found" }
  | { status: "suspended" };

export interface LiveReservationRecord {
  subject: string;
  operationKey: string;
  byteLength: number;
  createdAtMs: number;
}

export interface DriveWriteStore {
  open(
    issuer: string,
    subject: string,
    input: {
      operationKey: string;
      fingerprintHex: string;
      kind: WriteKind;
      spaceId: string;
      parentId: string;
      onConflict: OnConflict;
      declaredLength: number;
      checksum: string | null;
      templateVersion: string | null;
    },
  ): Promise<OpenResult>;

  claim(
    issuer: string,
    subject: string,
    input: {
      operationKey: string;
      expectedVersion: number;
      suffixN: number | null;
      leafKeyHex: string;
      folderNodeId: string | null;
      budgetBytes: number;
      providerRemainingBytes: number | null;
    },
  ): Promise<ClaimResult>;

  /**
   * Binding Amendment D: atomically invalidate an unclaimed `opened` row version
   * so a timed-out in-flight SQL `claim` can never commit afterwards.
   */
  invalidateUnclaimed(
    issuer: string,
    subject: string,
    operationKey: string,
    expectedVersion: number,
  ): Promise<InvalidateUnclaimedResult>;

  advance(
    issuer: string,
    subject: string,
    input: { operationKey: string; expectedVersion: number } & AdvanceStep,
  ): Promise<AdvanceResult>;

  settle(
    issuer: string,
    subject: string,
    input: { operationKey: string } & SettleInput,
  ): Promise<SettleResult>;

  read(issuer: string, subject: string, operationKey: string): Promise<DriveWriteRow | null>;

  reap(limit: number): Promise<{ released: Array<{ subject: string; operationKey: string }> }>;

  liveReservations(): Promise<LiveReservationRecord[]>;
}

export interface DriveWriteRequestContext {
  request: IncomingMessage;
  response: ServerResponse;
  method: string;
  path: string;
  token: string;
  subject: string;
  facts: IngressFacts;
  checkedAt: number;
  abandoned: AbortSignal;
  recheckAuthority(): Promise<boolean>;
}

export interface DriveWriteHandler {
  handle(ctx: DriveWriteRequestContext): Promise<void>;
  sweep(): Promise<void>;
  ensureLoaded(): Promise<boolean>;
  latchedOffGrants(): ReadonlySet<WriteKind>;
}

export class DriveWriteRefusal extends Error {
  readonly status: 400 | 403 | 404 | 409 | 411 | 413 | 429 | 503 | 507;
  readonly reason: string;
  readonly retryAfterSeconds?: number;
  constructor(
    status: 400 | 403 | 404 | 409 | 411 | 413 | 429 | 503 | 507,
    reason: string,
    retryAfterSeconds?: number,
  ) {
    super(reason);
    this.status = status;
    this.reason = reason;
    if (retryAfterSeconds !== undefined) this.retryAfterSeconds = retryAfterSeconds;
  }
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const SHA1_CHECKSUM_RE = /^sha1 ([0-9a-f]{40})$/;
const MEDIA_TYPE_RE = /^[A-Za-z0-9!#$&^_.+-]{1,64}\/[A-Za-z0-9!#$&^_.+-]{1,63}$/;
const SPACE_ID_RE = /^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\$([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$/;
const WINDOWS_DEVICE_RE = /^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i;
const FORBIDDEN_LEAF_CHAR_RE = /[/\\\u0000-\u001f\u007f<>:"|?*]/u;

export function isUuid(value: unknown): value is string {
  return typeof value === "string" && UUID_RE.test(value);
}

export function isSha1Checksum(value: unknown): value is string {
  return typeof value === "string" && SHA1_CHECKSUM_RE.test(value);
}

export function personalRootId(spaceId: string): string | null {
  const match = SPACE_ID_RE.exec(spaceId);
  if (!match) return null;
  return `${spaceId}!${match[2]}`;
}

export function isPersonalNodeId(spaceId: string | undefined, nodeId: unknown): nodeId is string {
  if (!spaceId || typeof nodeId !== "string") return false;
  if (!nodeId.startsWith(`${spaceId}!`)) return false;
  return UUID_RE.test(nodeId.slice(spaceId.length + 1));
}

/**
 * Leaf validation per Plan §4.9:
 * NFC, 1-255 UTF-8 bytes, no /, \, NUL, control chars, not . or ..,
 * no leading dot, no trailing dot or space, no Windows device names or <>:"|?*,
 * and not excluded by workspace-rules.ts.
 */
export function validateLeafName(raw: unknown): string | null {
  if (typeof raw !== "string" || raw.length === 0) return null;
  const nfc = raw.normalize("NFC");
  if (nfc.length === 0 || Buffer.byteLength(nfc, "utf8") > DRIVE_WRITE_LIMITS.maxNameBytes) return null;
  if (nfc === "." || nfc === "..") return null;
  if (nfc.startsWith(".") || nfc.endsWith(".") || nfc.endsWith(" ")) return null;
  if (FORBIDDEN_LEAF_CHAR_RE.test(nfc)) return null;
  if (WINDOWS_DEVICE_RE.test(nfc)) return null;
  if (excluded(nfc)) return null;
  return nfc;
}

export function buildFinalLeaf(kind: WriteKind, requestedNameNfc: string, suffixN: number | null): string | null {
  let base = requestedNameNfc;
  if (kind === "document" && !base.toLowerCase().endsWith(".md")) {
    base = `${base}.md`;
  } else if (kind === "spreadsheet" && !base.toLowerCase().endsWith(".csv")) {
    base = `${base}.csv`;
  }
  let candidate = base;
  if (suffixN !== null) {
    if (!Number.isSafeInteger(suffixN) || suffixN < 2 || suffixN > DRIVE_WRITE_LIMITS.maxKeepBothSuffix) return null;
    const dot = base.lastIndexOf(".");
    if (dot > 0) {
      candidate = `${base.slice(0, dot)} (${suffixN})${base.slice(dot)}`;
    } else {
      candidate = `${base} (${suffixN})`;
    }
  }
  return validateLeafName(candidate);
}

export function foldLeafName(leaf: string): string {
  return leaf.normalize("NFC").toLowerCase();
}

export function computeLeafKeyHex(parentId: string, finalLeaf: string): string {
  return createHash("sha256").update(`${parentId}\0${foldLeafName(finalLeaf)}`, "utf8").digest("hex");
}

export function computeFingerprintHex(intent: Omit<ParsedOperationIntent, "fingerprintHex">): string {
  const canonical = JSON.stringify({
    v: 1,
    kind: intent.kind,
    parentId: intent.parentId,
    name: intent.name,
    onConflict: intent.onConflict,
    byteLength: intent.byteLength,
    mediaType: intent.mediaType,
    checksum: intent.checksum,
    templateVersion: intent.templateVersion,
  });
  return createHash("sha256").update(canonical, "utf8").digest("hex");
}

const UPLOAD_KEYS = new Set(["kind", "parentId", "name", "byteLength", "mediaType", "onConflict", "checksum"]);
const NON_UPLOAD_KEYS = new Set(["kind", "parentId", "name", "onConflict"]);

export function parseOperationIntent(
  rawBody: unknown,
  maxUploadBytes: number = DRIVE_WRITE_LIMITS.maxUploadBytes,
): ParsedOperationIntent {
  if (!rawBody || typeof rawBody !== "object" || Array.isArray(rawBody)) {
    throw new DriveWriteRefusal(400, "invalid_request");
  }
  const body = rawBody as Record<string, unknown>;
  const kind = body.kind;
  if (kind !== "upload" && kind !== "document" && kind !== "spreadsheet" && kind !== "folder") {
    throw new DriveWriteRefusal(400, "invalid_request");
  }
  const allowedKeys = kind === "upload" ? UPLOAD_KEYS : NON_UPLOAD_KEYS;
  for (const key of Object.keys(body)) {
    if (!allowedKeys.has(key)) throw new DriveWriteRefusal(400, "invalid_request");
  }
  if (typeof body.parentId !== "string" || body.parentId.length < 5 || body.parentId.length > 1024) {
    throw new DriveWriteRefusal(400, "invalid_request");
  }
  const name = validateLeafName(body.name);
  if (name === null) throw new DriveWriteRefusal(400, "invalid_name");

  if (kind === "upload") {
    if (body.onConflict !== "keep_both") throw new DriveWriteRefusal(400, "invalid_request");
    if (typeof body.byteLength !== "number" || !Number.isSafeInteger(body.byteLength) || body.byteLength < 1) {
      throw new DriveWriteRefusal(400, "invalid_request");
    }
    if (body.byteLength > maxUploadBytes) throw new DriveWriteRefusal(413, "too_large");
    if (typeof body.mediaType !== "string" || !MEDIA_TYPE_RE.test(body.mediaType)) {
      throw new DriveWriteRefusal(400, "invalid_request");
    }
    if (!isSha1Checksum(body.checksum)) throw new DriveWriteRefusal(400, "invalid_request");
    const base: Omit<ParsedOperationIntent, "fingerprintHex"> = {
      kind: "upload",
      parentId: body.parentId,
      name,
      onConflict: "keep_both",
      byteLength: body.byteLength,
      mediaType: body.mediaType,
      checksum: body.checksum,
      templateVersion: null,
    };
    return { ...base, fingerprintHex: computeFingerprintHex(base) };
  }

  if (body.onConflict !== "fail") throw new DriveWriteRefusal(400, "invalid_request");
  if (kind === "document" || kind === "spreadsheet") {
    const template = FROZEN_TEMPLATES[kind];
    if (buildFinalLeaf(kind, name, null) === null) throw new DriveWriteRefusal(400, "invalid_name");
    const base: Omit<ParsedOperationIntent, "fingerprintHex"> = {
      kind,
      parentId: body.parentId,
      name,
      onConflict: "fail",
      byteLength: template.byteLength,
      mediaType: template.mediaType,
      checksum: template.checksum,
      templateVersion: template.version,
    };
    return { ...base, fingerprintHex: computeFingerprintHex(base) };
  }

  const base = {
    kind: "folder" as const,
    parentId: body.parentId,
    name,
    onConflict: "fail" as const,
    byteLength: 0,
    mediaType: null,
    checksum: null,
    templateVersion: null,
  };
  return { ...base, fingerprintHex: computeFingerprintHex(base) };
}
