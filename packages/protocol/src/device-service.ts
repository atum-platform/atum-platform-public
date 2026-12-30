import { z } from "zod";
import { utf16Max, utf16Min } from "./utf16-string-bounds.ts";

import { canonicalJson } from "./host-fs.js";

/**
 * `atum.device-service/1` — the protocol between a Mac's device service and the cloud
 * controller's device hub, plus the DA enrollment registry and controller signing keys
 * (S1 build plan §3.3; frozen in `spec/device-service/v1`).
 *
 * Device keys are P-256 in the Secure Enclave (a deliberate departure from the plan's Ed25519,
 * which the Secure Enclave does not support); the controller key is Ed25519. Every frame is a
 * signed envelope; the signed bytes and hashes use the one platform `canonicalJson`. These
 * schemas mirror the pack and must stay byte-identical to its fixtures.
 */
export const DEVICE_SERVICE_PROFILE = "atum.device-service/1" as const;
export const DEVICE_SERVICE_SIGNING_DOMAIN = "atum.device-service.v1\0" as const;
export const DEVICE_HUB_URL = "wss://devices.atumplatform.com/v1" as const;
export const DEVICE_HUB_MAX_PAYLOAD_BYTES = 1_048_576;

export const DEVICE_SERVICE_TIMINGS = {
  admissionMs: 15_000,
  approvalMs: 60_000,
  heartbeatMs: 5_000,
  authorityWindowMs: 15_000,
  clockSkewMs: 30_000,
  dedupeDays: 7,
  grantMaxMs: 1_800_000,
  preauthMs: 10_000,
  migrationWaitMs: 600_000, migrationDecideMs: 3_600_000, migrationReconcileMs: 600_000,
  migrationCommitMs: 600_000, migrationHoldMs: 5_400_000,
} as const;

export const CAPABILITIES = ["terminal", "files", "computer", "send_file"] as const;
export const PROTECTED_CAPABILITIES = [
  "ssh_agent", "keychain", "browser_store", "cloud_cli", "persistence", "network_new_host",
  "sudo", "other_agent_write", "exec_downloaded", "bulk_destructive", "gui_upload",
] as const;
export const LEDGER_STATES = ["not_started", "started", "completed", "failed_no_effect", "unknown", "refused"] as const;
export const DEVICE_REFUSALS = [
  "wrong_owner", "wrong_agent", "wrong_device", "stale_enrollment", "stale_account_epoch", "stale_connection",
  "bad_signature", "unpinned_controller_key", "expired", "replayed", "seq_gap", "args_hash_mismatch",
  "origin_not_mine", "scope", "protected_needs_approval", "approval_denied", "approval_timeout", "stopped",
  "signed_out", "rate_limited", "paused",
] as const;
export const DEVICE_MESSAGE_TYPES = [
  "Hello", "Challenge", "Proof", "Ready", "TurnGrant", "GrantAck", "Execute", "Renew", "Receipt",
  "StatusQuery", "Status", "Cancel", "Revoke", "Stop", "OriginReceipt",
  "MigrationOffer", "MigrationDecline", "MigrationChoose", "MigrationCancel", "MigrationRequest", "MigrationAck", "MigrationReport", "MigrationResult",
] as const;
export const DEVICE_TOOLS = ["terminal", "read_file", "write_file", "patch", "search_files", "computer_use", "send_file", "mac_source"] as const;

export const CapabilitySchema = z.enum(CAPABILITIES);
export type Capability = z.infer<typeof CapabilitySchema>;
export const ProtectedCapabilitySchema = z.enum(PROTECTED_CAPABILITIES);
export type ProtectedCapability = z.infer<typeof ProtectedCapabilitySchema>;
export const LedgerStateSchema = z.enum(LEDGER_STATES);
export type LedgerState = z.infer<typeof LedgerStateSchema>;
export const DeviceRefusalSchema = z.enum(DEVICE_REFUSALS);
export type DeviceRefusal = z.infer<typeof DeviceRefusalSchema>;

const keyIdSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const sig64Schema = z.string().regex(/^[A-Za-z0-9_-]{86}$/u);
const rand32Schema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const b64uSha256Schema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const uuidSchema = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const userIdSchema = z.string().check(utf16Min(4)).check(utf16Max(1_024)).regex(/^@[!-9;-~]+:[!-~]+$/u);
const roomIdSchema = z.string().check(utf16Min(2)).check(utf16Max(1_024)).regex(/^![!-~]+$/u);
const eventIdSchema = z.string().check(utf16Min(2)).check(utf16Max(1_024)).regex(/^[$][!-~]+$/u);
const deviceIdSchema = z.string().min(1).check(utf16Max(255)).regex(/^[!-~]+$/u);
const epochSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const seqSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const timestampSchema = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const capabilitiesSchema = z.array(CapabilitySchema).min(1).max(4);

/** Advisory source metadata. Receivers ignore invalid metadata without mutating signed bytes. */
export const MacSourceStatusSchema = z.object({
  messages: z.enum(["ready", "needs_permission", "off"]),
  browser: z.enum(["ready", "needs_permission", "off"]),
  location: z.enum(["ready", "needs_permission", "off"]),
  folders: z.enum(["ready", "needs_permission", "off"]),
}).strict();
export const DEVICE_SOURCE_LIMITS = { requestMaxBytes: 65_536, cursorMaxChars: 16_384, resultMaxBytes: 262_144 } as const;
const encodedObject = (max: number) => z.record(z.string(), z.unknown()).refine(value => {
  try { return new TextEncoder().encode(canonicalJson(value)).length <= max; } catch { return false; }
}, "canonical JSON exceeds byte limit");
export const MacSourceArgsSchema = z.discriminatedUnion("mode", [
  z.object({ mode: z.literal("read"), request: encodedObject(DEVICE_SOURCE_LIMITS.requestMaxBytes) }).strict(),
  z.object({ mode: z.literal("scan"), operationRef: z.enum([
    "mac.list_message_conversations", "mac.list_browser_history", "mac.read_city_location", "mac.list_recent_files",
  ]), cursor: z.string().check(utf16Max(DEVICE_SOURCE_LIMITS.cursorMaxChars)).optional() }).strict(),
]);
export const MacSourceResultSchema = encodedObject(DEVICE_SOURCE_LIMITS.resultMaxBytes);
export const HelloSchema = z.object({
  deviceServiceId: uuidSchema, enrollmentEpoch: epochSchema, accountEpoch: epochSchema,
  bootId: z.string().regex(/^[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$/u),
  connectionNonce: rand32Schema, policyVersion: z.number().int().min(1).max(1_000_000),
  appVersion: z.string().min(1).check(utf16Max(64)).regex(/^[0-9A-Za-z.+-]+$/u), matrixDeviceId: deviceIdSchema,
  capabilities: z.object({ terminal: z.boolean(), files: z.boolean(),
    computer: z.object({ available: z.boolean(), reason: z.string().min(1).check(utf16Max(200)).optional() }).strict() }).strict(),
  sentAt: timestampSchema, workspaceProtocol: z.literal(1).optional(),
  sourceProtocol: z.literal(1).optional(), sources: MacSourceStatusSchema.optional(),
  // device-service 1.8: whether this Mac keeps itself awake (its own keep-awake setting). Absent means "not reported".
  power: z.object({ keepAwake: z.boolean() }).strict().optional(),
}).strict();
export const ReadySchema = z.object({
  connectionId: uuidSchema, connectionEpoch: epochSchema, heartbeatMs: z.literal(5_000), serverTime: timestampSchema,
  workspaceProtocol: z.literal(1).optional(), sourceProtocol: z.literal(1).optional(),
}).strict();
export type Hello = z.infer<typeof HelloSchema>;
export type Ready = z.infer<typeof ReadySchema>;
export type MacSourceStatus = z.infer<typeof MacSourceStatusSchema>;

export const TurnGrantSchema = z.object({
  grantId: uuidSchema,
  ownerUserId: userIdSchema,
  agentPrincipal: uuidSchema,
  agentUserId: userIdSchema,
  invocationId: uuidSchema.optional(),
  occurrenceId: uuidSchema.optional(),
  roomId: roomIdSchema.optional(),
  eventId: eventIdSchema.optional(),
  originKind: z.enum(["device", "other", "schedule"]),
  originAssertionHash: b64uSha256Schema.nullable(),
  writerEpoch: z.object({ leaseGeneration: epochSchema, leaseTokenHash: b64uSha256Schema }).strict(),
  targetDeviceServiceId: uuidSchema,
  enrollmentEpoch: epochSchema,
  accountEpoch: epochSchema,
  scopes: capabilitiesSchema,
  connectionId: uuidSchema,
  issuedAt: timestampSchema,
  expiresAt: timestampSchema,
}).strict();
export type TurnGrant = z.infer<typeof TurnGrantSchema>;

export const ExecuteSchema = z.object({
  commandId: uuidSchema,
  grantId: uuidSchema,
  seq: seqSchema,
  connectionId: uuidSchema,
  connectionEpoch: epochSchema,
  deviceServiceId: uuidSchema,
  enrollmentEpoch: epochSchema,
  accountEpoch: epochSchema,
  tool: z.enum(DEVICE_TOOLS),
  toolVersion: z.literal(1),
  args: z.record(z.string(), z.unknown()),
  argsHash: b64uSha256Schema,
  inputManifestHash: b64uSha256Schema.nullable(),
  needs: z.array(ProtectedCapabilitySchema).max(11),
  proposedEffect: z.union([z.literal("ordinary"), ProtectedCapabilitySchema]),
  admitBy: timestampSchema,
  timeoutMs: z.number().int().min(1_000).max(900_000),
  issuedAt: timestampSchema,
}).strict().superRefine((value, ctx) => {
  if (value.tool === "mac_source") {
    const result = MacSourceArgsSchema.safeParse(value.args);
    if (!result.success) ctx.addIssue({ code: "custom", path: ["args"], message: "invalid mac_source arguments" });
  }
});
export type Execute = z.infer<typeof ExecuteSchema>;

export const ReceiptSchema = z.object({
  commandId: uuidSchema,
  commandHash: b64uSha256Schema,
  seq: seqSchema,
  state: LedgerStateSchema,
  refusal: DeviceRefusalSchema.optional(),
  result: z.object({
    exitCode: z.number().int().min(-1_000).max(1_000).optional(),
    output: z.string().check(utf16Max(65_536)).optional(),
    data: z.unknown().optional(),
  }).strict().optional(),
  artifacts: z.array(z.object({ name: z.string().min(1).check(utf16Max(255)), size: z.number().int().min(0).max(8_388_608), sha256: b64uSha256Schema }).strict()).max(16),
  approvalHash: b64uSha256Schema.optional(),
  startedAt: timestampSchema.optional(),
  endedAt: timestampSchema.optional(),
}).strict();
export type Receipt = z.infer<typeof ReceiptSchema>;

/** The envelope every frame travels in. `kid` is the signer; `sig` is over the signed bytes. */
export interface DeviceEnvelope<T extends (typeof DEVICE_MESSAGE_TYPES)[number], B> {
  v: 1;
  type: T;
  body: B;
  kid: string;
  sig: string;
}
export const DeviceEnvelopeSchema = z.object({
  v: z.literal(1),
  type: z.enum(DEVICE_MESSAGE_TYPES),
  body: z.record(z.string(), z.unknown()),
  kid: keyIdSchema,
  sig: sig64Schema,
}).strict();

export const ControllerKeySchema = z.object({
  kid: keyIdSchema,
  alg: z.literal("Ed25519"),
  publicKey: z.string().regex(/^[A-Za-z0-9_-]{59}$/u),
  state: z.enum(["active", "retired"]),
  createdAt: timestampSchema,
}).strict();
export type ControllerKey = z.infer<typeof ControllerKeySchema>;

const utf8 = (text: string) => new TextEncoder().encode(text);
function base64url(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/u, "");
}
async function sha256(bytes: Uint8Array): Promise<Uint8Array> {
  return new Uint8Array(await crypto.subtle.digest("SHA-256", bytes as unknown as BufferSource));
}

/** The signed bytes for a message: `utf8(domain + type + "\0") || utf8(canonicalJson(body))`. */
export function deviceSignedBytes(type: string, body: unknown): Uint8Array {
  return utf8(`${DEVICE_SERVICE_SIGNING_DOMAIN}${type}\0${canonicalJson(body)}`);
}
/** `helloHash`, `commandHash`, `approvalHash`: unpadded base64url SHA-256 of the signed bytes. */
export async function deviceMessageHash(type: string, body: unknown): Promise<string> {
  return base64url(await sha256(deviceSignedBytes(type, body)));
}
/** A key ID: unpadded base64url SHA-256 of the SPKI DER. */
export async function keyId(spkiDer: Uint8Array): Promise<string> {
  return base64url(await sha256(spkiDer));
}
/** `argsHash`: unpadded base64url SHA-256 of the canonical args. */
export async function argsHash(args: Record<string, unknown>): Promise<string> {
  return base64url(await sha256(utf8(canonicalJson(args))));
}
/** `leaseTokenHash`: unpadded base64url SHA-256 of the lease token. */
export async function leaseTokenHash(leaseToken: string): Promise<string> {
  return base64url(await sha256(utf8(leaseToken)));
}

/** Additive device-service/1.1 migration mirrors. The signing domain and wire v stay at 1. */
export const DEVICE_MIGRATION_LIMITS = { archiveMaxBytes: 545_259_521, filesMax: 20_000, snapshotsMax: 2, chunkMaxBytes: 1_048_000 } as const;

export const ArchiveSchema = z.object({
  "v": z.literal(1),
  "sha256": z.string().regex(/^[0-9a-f]{64}$/u),
  "bytes": z.number().int().min(1).max(9007199254740991),
  "files": z.number().int().min(0).max(1000000)
}).strict();
export type Archive = z.infer<typeof ArchiveSchema>;

export const MigrationOfferSchema = z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "agentUserId": userIdSchema,
  "deviceServiceId": uuidSchema,
  "enrollmentEpoch": epochSchema,
  "accountEpoch": epochSchema,
  "connectionId": uuidSchema,
  "role": z.enum(["initiator", "participant"]),
  "archive": ArchiveSchema,
  "createdAt": timestampSchema
}).strict();
export type MigrationOffer = z.infer<typeof MigrationOfferSchema>;

export const MigrationOfferFrameSchema = z.object({
  "v": z.literal(1),
  "type": z.literal("MigrationOffer"),
  "body": MigrationOfferSchema,
  "kid": keyIdSchema,
  "sig": sig64Schema
}).strict();

export const MigrationDeclineSchema = z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "deviceServiceId": uuidSchema,
  "enrollmentEpoch": epochSchema,
  "accountEpoch": epochSchema,
  "connectionId": uuidSchema,
  "reason": z.enum(["no_local_home", "owner_declined", "busy", "export_failed", "too_large", "expired"])
}).strict();
export type MigrationDecline = z.infer<typeof MigrationDeclineSchema>;

export const MigrationDeclineFrameSchema = z.object({
  "v": z.literal(1),
  "type": z.literal("MigrationDecline"),
  "body": MigrationDeclineSchema,
  "kid": keyIdSchema,
  "sig": sig64Schema
}).strict();

export const HomePathSchema = z.string().regex(new RegExp("^(?:[^\\u0000-\\u001f]+)$", "u")).min(1).check(utf16Max(512));
export type HomePath = z.infer<typeof HomePathSchema>;

export const MigrationChooseSchema = z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "deviceServiceId": uuidSchema,
  "enrollmentEpoch": epochSchema,
  "accountEpoch": epochSchema,
  "connectionId": uuidSchema,
  "reportSha256": z.union([z.string().regex(/^[0-9a-f]{64}$/u), z.null()]),
  "drop": z.array(HomePathSchema).max(512).refine(items => new Set(items.map(item => canonicalJson(item))).size === items.length),
  "takeOther": z.array(HomePathSchema).max(16).refine(items => new Set(items.map(item => canonicalJson(item))).size === items.length),
  "decidedAt": timestampSchema
}).strict();
export type MigrationChoose = z.infer<typeof MigrationChooseSchema>;

export const MigrationChooseFrameSchema = z.object({
  "v": z.literal(1),
  "type": z.literal("MigrationChoose"),
  "body": MigrationChooseSchema,
  "kid": keyIdSchema,
  "sig": sig64Schema
}).strict();

export const MigrationCancelSchema = z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "deviceServiceId": uuidSchema,
  "enrollmentEpoch": epochSchema,
  "accountEpoch": epochSchema,
  "connectionId": uuidSchema,
  "reason": z.enum(["owner_cancelled", "sign_out", "account_switch"])
}).strict();
export type MigrationCancel = z.infer<typeof MigrationCancelSchema>;

export const MigrationCancelFrameSchema = z.object({
  "v": z.literal(1),
  "type": z.literal("MigrationCancel"),
  "body": MigrationCancelSchema,
  "kid": keyIdSchema,
  "sig": sig64Schema
}).strict();

export const MigrationRequestSchema = z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "agentUserId": userIdSchema,
  "initiatorDeviceServiceId": uuidSchema,
  "targetDeviceServiceId": uuidSchema,
  "enrollmentEpoch": epochSchema,
  "accountEpoch": epochSchema,
  "connectionId": uuidSchema,
  "issuedAt": timestampSchema,
  "expiresAt": timestampSchema,
  "holdUntil": timestampSchema
}).strict().refine(value => value.issuedAt <= value.expiresAt && value.expiresAt - value.issuedAt <= DEVICE_SERVICE_TIMINGS.migrationWaitMs
  && value.expiresAt <= value.holdUntil && value.holdUntil - value.issuedAt <= DEVICE_SERVICE_TIMINGS.migrationHoldMs);
export type MigrationRequest = z.infer<typeof MigrationRequestSchema>;

export const MigrationRequestFrameSchema = z.object({
  "v": z.literal(1),
  "type": z.literal("MigrationRequest"),
  "body": MigrationRequestSchema,
  "kid": keyIdSchema,
  "sig": sig64Schema
}).strict();

export const MigrationRefusalSchema = z.enum(["bad_signature", "wrong_device", "stale_connection", "stale_enrollment", "stale_account_epoch", "not_enrolled", "home_exists", "too_large", "not_requested", "migration_closed", "duplicate", "too_many_snapshots", "size_mismatch", "hash_mismatch", "chunk_invalid"]);
export type MigrationRefusal = z.infer<typeof MigrationRefusalSchema>;

export const MigrationAckSchema = z.union([z.object({
  "migrationId": uuidSchema,
  "deviceServiceId": uuidSchema,
  "outcome": z.literal("send"),
  "holdUntil": timestampSchema
}).strict(), z.object({
  "migrationId": uuidSchema,
  "deviceServiceId": uuidSchema,
  "outcome": z.literal("staged"),
  "sha256": z.string().regex(/^[0-9a-f]{64}$/u),
  "bytes": z.number().int().min(1).max(545259521)
}).strict(), z.object({
  "migrationId": uuidSchema,
  "deviceServiceId": uuidSchema,
  "outcome": z.literal("refused"),
  "refusal": MigrationRefusalSchema
}).strict()]);
export type MigrationAck = z.infer<typeof MigrationAckSchema>;

export const MigrationAckFrameSchema = z.object({
  "v": z.literal(1),
  "type": z.literal("MigrationAck"),
  "body": MigrationAckSchema,
  "kid": keyIdSchema,
  "sig": sig64Schema
}).strict();

export const SnapshotSummarySchema = z.object({
  "deviceServiceId": uuidSchema,
  "sha256": z.string().regex(/^[0-9a-f]{64}$/u),
  "bytes": z.number().int().min(1).max(545259521),
  "files": z.number().int().min(0).max(20000)
}).strict();
export type SnapshotSummary = z.infer<typeof SnapshotSummarySchema>;

export const MissingSnapshotSchema = z.object({
  "deviceServiceId": uuidSchema,
  "reason": z.enum(["declined", "refused", "offline", "expired"])
}).strict();
export type MissingSnapshot = z.infer<typeof MissingSnapshotSchema>;

export const SkillNameSchema = z.string().regex(new RegExp("^(?:[^/\\u0000-\\u001f]+)$", "u")).min(1).check(utf16Max(255));
export type SkillName = z.infer<typeof SkillNameSchema>;

export const ReconcileReportSchema = z.object({
  "base": uuidSchema,
  "other": uuidSchema,
  "sessions": z.object({
  "merged": z.boolean(),
  "added": z.number().int().min(0).max(9007199254740991),
  "skipped": z.number().int().min(0).max(9007199254740991),
  "reason": z.enum(["schema_differs", "one_side"]).optional()
}).strict(),
  "memories": z.array(z.object({
  "path": HomePathSchema,
  "addedFromOther": z.number().int().min(0).max(1000000)
}).strict()).max(128),
  "skills": z.object({
  "bothKept": z.array(z.object({
  "name": SkillNameSchema,
  "otherName": SkillNameSchema
}).strict()).max(64),
  "onlyBase": z.array(SkillNameSchema).max(64).refine(items => new Set(items.map(item => canonicalJson(item))).size === items.length),
  "onlyOther": z.array(SkillNameSchema).max(64).refine(items => new Set(items.map(item => canonicalJson(item))).size === items.length)
}).strict(),
  "oneSided": z.array(z.object({
  "path": HomePathSchema,
  "side": z.enum(["base", "other"]),
  "default": z.literal("keep")
}).strict()).max(256),
  "replaced": z.array(z.object({
  "path": HomePathSchema,
  "kept": z.literal("base")
}).strict()).max(16).refine(items => new Set(items.map(item => canonicalJson(item))).size === items.length),
  "omitted": z.number().int().min(0).max(20000)
}).strict();
export type ReconcileReport = z.infer<typeof ReconcileReportSchema>;

export const MigrationReportSchema = z.union([z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "snapshots": z.array(SnapshotSummarySchema).min(1).max(1),
  "missing": z.array(MissingSnapshotSchema).max(8),
  "report": z.null(),
  "reportSha256": z.null(),
  "issuedAt": timestampSchema,
  "expiresAt": timestampSchema,
  "holdUntil": timestampSchema
}).strict(), z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "snapshots": z.array(SnapshotSummarySchema).min(2).max(2),
  "missing": z.array(MissingSnapshotSchema).max(8),
  "report": ReconcileReportSchema,
  "reportSha256": z.string().regex(/^[0-9a-f]{64}$/u),
  "issuedAt": timestampSchema,
  "expiresAt": timestampSchema,
  "holdUntil": timestampSchema
}).strict()]).refine(value => value.issuedAt <= value.expiresAt && value.expiresAt - value.issuedAt <= DEVICE_SERVICE_TIMINGS.migrationDecideMs
  && value.expiresAt <= value.holdUntil - DEVICE_SERVICE_TIMINGS.migrationCommitMs);
export type MigrationReport = z.infer<typeof MigrationReportSchema>;

export const MigrationReportFrameSchema = z.object({
  "v": z.literal(1),
  "type": z.literal("MigrationReport"),
  "body": MigrationReportSchema,
  "kid": keyIdSchema,
  "sig": sig64Schema
}).strict();

export const MigrationResultSchema = z.union([z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "outcome": z.literal("committed"),
  "homeGeneration": z.literal(1),
  "manifestSha256": z.string().regex(/^[0-9a-f]{64}$/u)
}).strict(), z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "outcome": z.literal("refused"),
  "reason": z.enum(["bad_signature", "wrong_device", "stale_connection", "stale_enrollment", "stale_account_epoch", "unknown_migration", "not_initiator", "not_participant", "wrong_state", "expired", "stale_report", "invalid_choice"])
}).strict(), z.object({
  "migrationId": uuidSchema,
  "agentPrincipal": uuidSchema,
  "outcome": z.enum(["failed", "abandoned"]),
  "reason": z.enum(["home_exists", "reconcile_failed", "commit_failed", "not_enrolled", "expired", "cancelled"])
}).strict()]);
export type MigrationResult = z.infer<typeof MigrationResultSchema>;

export const MigrationResultFrameSchema = z.object({
  "v": z.literal(1),
  "type": z.literal("MigrationResult"),
  "body": MigrationResultSchema,
  "kid": keyIdSchema,
  "sig": sig64Schema
}).strict();

export const MigrationChunkHeaderSchema = z.object({
  "migrationId": uuidSchema,
  "offset": z.number().int().min(0).max(545259520),
  "size": z.number().int().min(1).max(1048000)
}).strict();
export type MigrationChunkHeader = z.infer<typeof MigrationChunkHeaderSchema>;

export const MigrationFrameSchema = z.union([MigrationOfferFrameSchema, MigrationDeclineFrameSchema, MigrationChooseFrameSchema, MigrationCancelFrameSchema, MigrationRequestFrameSchema, MigrationAckFrameSchema, MigrationReportFrameSchema, MigrationResultFrameSchema]);
