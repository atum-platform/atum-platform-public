import { sha256 } from "@noble/hashes/sha2.js";
import { bytesToHex } from "@noble/hashes/utils.js";
import { getDomain } from "tldts";
import { z } from "zod";
import { utf16Length, utf16Max, utf16Min } from "./utf16-string-bounds.ts";

import {
  CloudEraseReceiptSchema,
  CloudOwnerBindingSchema,
  CloudSignedMetaSchema,
} from "./cloud-computer.js";

export const CLOUD_EXECUTION_V21_PROFILE = "atum.cloud-execution/2.1" as const;
export const AGENT_HOME_PLACEMENT_V22_PROFILE = "atum.agent-home/2.2" as const;
export const BROWSER_IMPORT_HPKE_INFO = "atum.browser-import/v1" as const;
export const BROWSER_IMPORT_MAX_TTL_MS = 900_000;
export const BROWSER_IMPORT_MAX_FUTURE_SKEW_MS = 30_000;
export const BROWSER_IMPORT_MAX_COOKIES = 20_000;
export const BROWSER_IMPORT_MAX_COOKIE_VALUE_BYTES = 4_096;
export const BROWSER_IMPORT_MAX_CIPHERTEXT_BYTES = 134_217_728;
export const RETAINED_BROWSER_SESSION_IDLE_MS = 7_776_000_000;
export const BROWSER_IMPORT_DEFAULT_SKIP_CATEGORIES = [
  "banking", "wallet", "password_manager",
] as const;

export const BROWSER_IMPORT_DECISIONS = [
  "accepted", "tombstoned", "erase_pending_offline", "replayed_import_id",
  "wrong_owner", "wrong_agent", "wrong_recipient", "wrong_recipient_epoch",
  "stale_attachment_epoch", "expired", "created_in_future", "forged_sender",
  "admission_mismatch", "revoked_signer", "unknown_signer", "consent_revoked",
  "removed_after_seal", "sites_digest_mismatch", "site_removed_during_load",
] as const;

const maxSafeIntegerSchema = z.number().int().min(0).max(Number.MAX_SAFE_INTEGER);
const positiveSafeIntegerSchema = z.number().int().min(1).max(Number.MAX_SAFE_INTEGER);
const uuidSchema = z.string().regex(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/u);
const userIdSchema = z.string().check(utf16Min(4)).check(utf16Max(1_024)).regex(/^@[!-9;-~]+:[!-~]+$/u);
const sha256Schema = z.string().regex(/^[0-9a-f]{64}$/u);
const keyIdSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const sitesDigestSchema = z.string().regex(/^[A-Za-z0-9_-]{43}$/u);
const signatureSchema = z.string().regex(/^[A-Za-z0-9_-]{86}$/u);
const base64urlSchema = z.string().check(utf16Min(2)).regex(/^[A-Za-z0-9_-]+$/u)
  .refine((value) => value.length % 4 !== 1, "invalid unpadded base64url length");
const encodedCiphertextSchema = base64urlSchema.check(utf16Max(178_956_971))
  .refine((value) => Math.floor(value.length * 3 / 4) <= BROWSER_IMPORT_MAX_CIPHERTEXT_BYTES,
    "ciphertext exceeds 128 MiB");
const registrableDomainPattern = /^(?![0-9]+(?:[.][0-9]+){3}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:[.][a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/u;
const siteDomainSchema = z.string().check(utf16Min(3)).check(utf16Max(253)).regex(registrableDomainPattern)
  .refine((value) => getDomain(value, { allowPrivateDomains: true }) === value,
    "site must be a Public Suffix List registrable domain, not a public suffix");
const cookieDomainSchema = z.string().check(utf16Min(3)).check(utf16Max(254))
  .refine((value) => registrableDomainPattern.test(value.startsWith(".") ? value.slice(1) : value),
    "cookie domain must be lowercase DNS with a registrable suffix; localhost and IP literals are forbidden");
const cookieValueSchema = z.string().refine(
  (value) => new TextEncoder().encode(value).byteLength <= BROWSER_IMPORT_MAX_COOKIE_VALUE_BYTES,
  "cookie value exceeds 4096 UTF-8 bytes",
);
const PlatformSignedMetaSchema = CloudSignedMetaSchema.extend({ signer: z.literal("platform_controller") }).strict();
const OwnerSignedMetaSchema = CloudSignedMetaSchema.extend({ signer: z.literal("owner_client") }).strict();
const DeviceIdentitySignedMetaSchema = z.object({
  deviceServiceId: uuidSchema,
  signer: z.literal("device_identity"),
  signerKeyId: keyIdSchema,
  sequence: positiveSafeIntegerSchema,
  issuedAt: maxSafeIntegerSchema,
  expiresAt: maxSafeIntegerSchema,
  nonce: keyIdSchema,
  signature: signatureSchema,
}).strict();

export const BrowserImportAgentSchema = z.object({
  agentPrincipal: uuidSchema,
  profileIsolation: z.literal("separate"),
}).strict();
export type BrowserImportAgent = z.infer<typeof BrowserImportAgentSchema>;

const StandardSiteSchema = z.object({
  domain: siteDomainSchema,
  category: z.literal("standard"),
  disposition: z.literal("included"),
  ownerOverride: z.literal(false),
}).strict();
const SkippedSensitiveSiteSchema = z.object({
  domain: siteDomainSchema,
  category: z.enum(BROWSER_IMPORT_DEFAULT_SKIP_CATEGORIES),
  disposition: z.literal("skipped_default"),
  ownerOverride: z.literal(false),
}).strict();
const OverriddenSensitiveSiteSchema = z.object({
  domain: siteDomainSchema,
  category: z.enum(BROWSER_IMPORT_DEFAULT_SKIP_CATEGORIES),
  disposition: z.literal("included_owner_override"),
  ownerOverride: z.literal(true),
}).strict();

export const BrowserImportSiteSelectionSchema = z.union([
  StandardSiteSchema,
  SkippedSensitiveSiteSchema,
  OverriddenSensitiveSiteSchema,
]);
export const BrowserImportIncludedSiteSchema = z.union([
  StandardSiteSchema,
  OverriddenSensitiveSiteSchema,
]);
export type BrowserImportSiteSelection = z.infer<typeof BrowserImportSiteSelectionSchema>;

export const BrowserImportSiteSelectionsSchema = z.array(BrowserImportSiteSelectionSchema).min(1).max(1_000)
  .refine((items) => new Set(items.map(({ domain }) => domain)).size === items.length, "sites must be unique by domain");

export const BrowserImportSourceSchema = z.object({
  browser: z.enum(["chrome", "arc", "brave", "edge", "safari"]),
  profileOrdinal: positiveSafeIntegerSchema.max(1_024),
}).strict();

export const BrowserCookieSchema = z.object({
  name: z.string().min(1).check(utf16Max(4_096)),
  value: cookieValueSchema,
  domain: cookieDomainSchema,
  path: z.string().min(1).check(utf16Max(4_096)),
  expires: z.number().int().min(-1).max(253_402_300_799),
  httpOnly: z.boolean(),
  secure: z.boolean(),
  sameSite: z.enum(["Strict", "Lax", "None"]),
}).strict().superRefine((value, context) => {
  if (!value.name.startsWith("__Host-")) return;
  if (!value.secure) context.addIssue({ code: "custom", path: ["secure"], message: "__Host- cookies must be secure" });
  if (value.path !== "/") context.addIssue({ code: "custom", path: ["path"], message: "__Host- cookies require path /" });
  if (value.domain.startsWith(".")) context.addIssue({ code: "custom", path: ["domain"], message: "__Host- cookies must be host-only" });
});

export const BrowserStorageStateBundleSchema = z.object({
  siteSelections: BrowserImportSiteSelectionsSchema,
  cookies: z.array(BrowserCookieSchema).max(BROWSER_IMPORT_MAX_COOKIES),
  origins: z.array(z.never()).max(0),
}).strict();
export type BrowserStorageStateBundle = z.infer<typeof BrowserStorageStateBundleSchema>;

export const BrowserImportAuthenticatedDataSchema = z.object({
  ownerUserId: userIdSchema,
  selectedAgents: z.array(BrowserImportAgentSchema).min(1).max(32)
    .refine((items) => new Set(items.map(({ agentPrincipal }) => agentPrincipal)).size === items.length, "agents must be unique"),
  recipientBasis: z.enum(["primary_default", "owner_shared"]),
  computerId: uuidSchema,
  attachmentEpoch: positiveSafeIntegerSchema,
  sitesDigest: sitesDigestSchema,
  siteCount: positiveSafeIntegerSchema.max(1_000),
  importId: uuidSchema,
  expiresAt: maxSafeIntegerSchema,
  createdAt: maxSafeIntegerSchema,
  hpkeKeyId: keyIdSchema,
  contentType: z.literal("playwright_storage_state_cookies_only"),
  plaintextEncoding: z.literal("RFC8785_JCS_UTF8"),
}).strict().superRefine((value, context) => {
  if (value.recipientBasis === "primary_default" && value.selectedAgents.length !== 1) {
    context.addIssue({ code: "custom", path: ["selectedAgents"], message: "primary_default addresses exactly the primary agent" });
  }
});
export type BrowserImportAuthenticatedData = z.infer<typeof BrowserImportAuthenticatedDataSchema>;

export const BrowserImportEnvelopeSchema = z.object({
  authenticatedData: BrowserImportAuthenticatedDataSchema,
  admissionDigest: sha256Schema,
  ciphertextDigest: sha256Schema,
  recipient: z.object({
    computerId: uuidSchema,
    attachmentEpoch: positiveSafeIntegerSchema,
  }).strict(),
  signer: z.object({
    deviceServiceId: uuidSchema,
    approvalKeyId: keyIdSchema,
  }).strict(),
  signatureAlgorithm: z.literal("ECDSA_P256_SHA256_P1363"),
  signature: signatureSchema,
  hpke: z.object({
    mode: z.literal("base"),
    info: z.literal(BROWSER_IMPORT_HPKE_INFO),
    aadEncoding: z.literal("RFC8785_JCS_UTF8"),
    kem: z.literal("DHKEM_X25519_HKDF_SHA256"),
    kdf: z.literal("HKDF_SHA256"),
    aead: z.literal("AES_256_GCM"),
    encapsulatedKey: base64urlSchema.check(utf16Length(43)),
    ciphertext: encodedCiphertextSchema,
  }).strict(),
  relayAccess: z.literal("ciphertext_only"),
}).strict().superRefine((value, context) => {
  const aad = value.authenticatedData;
  if (aad.expiresAt <= aad.createdAt) {
    context.addIssue({ code: "custom", path: ["authenticatedData", "expiresAt"], message: "import expiry must follow creation" });
  }
  if (aad.expiresAt > aad.createdAt + BROWSER_IMPORT_MAX_TTL_MS) {
    context.addIssue({ code: "custom", path: ["authenticatedData", "expiresAt"], message: "import lifetime exceeds limit" });
  }
  if (value.recipient.computerId !== aad.computerId) {
    context.addIssue({ code: "custom", path: ["recipient", "computerId"], message: "recipient computer must be bound in authenticated data" });
  }
  if (value.recipient.attachmentEpoch !== aad.attachmentEpoch) {
    context.addIssue({ code: "custom", path: ["recipient", "attachmentEpoch"], message: "recipient epoch must be bound in authenticated data" });
  }
  if (digestBase64url(value.hpke.ciphertext) !== value.ciphertextDigest) {
    context.addIssue({ code: "custom", path: ["ciphertextDigest"], message: "ciphertext digest mismatch" });
  }
});
export type BrowserImportEnvelope = z.infer<typeof BrowserImportEnvelopeSchema>;

export const BrowserImportAdmissionSchema = z.object({
  importId: uuidSchema,
  ownerUserId: userIdSchema,
  approvedBy: userIdSchema,
  approvedAt: maxSafeIntegerSchema,
  source: BrowserImportSourceSchema,
  sitesDigest: sitesDigestSchema,
  siteCount: positiveSafeIntegerSchema.max(1_000),
  skippedSiteCount: maxSafeIntegerSchema.max(1_000),
  selectedAgents: z.array(BrowserImportAgentSchema).min(1).max(32),
  recipientBasis: z.enum(["primary_default", "owner_shared"]),
  recipient: z.object({ computerId: uuidSchema, attachmentEpoch: positiveSafeIntegerSchema }).strict(),
  expiresAt: maxSafeIntegerSchema,
  consent: z.literal("explicit_owner_approval"),
}).strict().superRefine((value, context) => {
  if (value.approvedBy !== value.ownerUserId) {
    context.addIssue({ code: "custom", path: ["approvedBy"], message: "only the owner may approve import" });
  }
  if (value.expiresAt <= value.approvedAt) {
    context.addIssue({ code: "custom", path: ["expiresAt"], message: "consent expiry must follow approval" });
  }
  if (value.skippedSiteCount > value.siteCount) {
    context.addIssue({ code: "custom", path: ["skippedSiteCount"], message: "skipped count cannot exceed site count" });
  }
  if (new Set(value.selectedAgents.map(({ agentPrincipal }) => agentPrincipal)).size !== value.selectedAgents.length) {
    context.addIssue({ code: "custom", path: ["selectedAgents"], message: "agents must be unique" });
  }
  if (value.recipientBasis === "primary_default" && value.selectedAgents.length !== 1) {
    context.addIssue({ code: "custom", path: ["selectedAgents"], message: "primary_default addresses exactly the primary agent" });
  }
});
export type BrowserImportAdmission = z.infer<typeof BrowserImportAdmissionSchema>;

const BrowserCountSummarySchema = z.object({
  siteCount: maxSafeIntegerSchema,
  cookieCount: maxSafeIntegerSchema.max(BROWSER_IMPORT_MAX_COOKIES),
  originCount: z.literal(0),
}).strict();

export const BrowserImportLoadReceiptSchema = z.object({
  importId: uuidSchema,
  binding: CloudOwnerBindingSchema,
  attachmentEpoch: positiveSafeIntegerSchema,
  outcome: z.literal("loaded"),
  counts: BrowserCountSummarySchema,
  loadedAt: maxSafeIntegerSchema,
  valuesRecorded: z.literal(false),
}).strict();

export const BrowserImportAuditSchema = z.object({
  auditId: uuidSchema,
  importId: uuidSchema,
  ownerUserId: userIdSchema,
  event: z.enum(["consent_approved", "transfer_admitted", "loaded", "refused", "removed", "erased"]),
  source: BrowserImportSourceSchema,
  sitesDigest: sitesDigestSchema,
  siteCount: maxSafeIntegerSchema.max(1_000),
  skippedSiteCount: maxSafeIntegerSchema.max(1_000),
  selectedAgents: z.array(BrowserImportAgentSchema).min(1).max(32),
  recipientBasis: z.enum(["primary_default", "owner_shared"]),
  computerId: uuidSchema,
  attachmentEpoch: positiveSafeIntegerSchema,
  counts: BrowserCountSummarySchema,
  decision: z.enum(BROWSER_IMPORT_DECISIONS),
  recordedAt: maxSafeIntegerSchema,
  valuesRecorded: z.literal(false),
}).strict().superRefine((value, context) => {
  if (value.skippedSiteCount > value.siteCount) {
    context.addIssue({ code: "custom", path: ["skippedSiteCount"], message: "skipped count cannot exceed site count" });
  }
});

const RestoredBrowserSessionSchema = z.object({
  binding: CloudOwnerBindingSchema,
  sourceSnapshotId: uuidSchema,
  restoredGeneration: positiveSafeIntegerSchema,
  browserSessionsOnRestore: z.literal("restored"),
  freshBrowserSignInRequired: z.literal(false),
  retainedSession: z.object({
    lastUsedAt: maxSafeIntegerSchema,
    idleExpiresAt: maxSafeIntegerSchema,
    restoredAt: maxSafeIntegerSchema,
    idleClockLastUsedAt: maxSafeIntegerSchema,
    idleClockReset: z.literal(false),
    revocationState: z.literal("not_revoked"),
    restoredSiteCount: positiveSafeIntegerSchema.max(1_000),
    removedSiteCount: maxSafeIntegerSchema.max(1_000),
  }).strict(),
}).strict();
const LoginRequiredBrowserSessionSchema = z.object({
  binding: CloudOwnerBindingSchema,
  sourceSnapshotId: uuidSchema,
  restoredGeneration: positiveSafeIntegerSchema,
  browserSessionsOnRestore: z.literal("login_required"),
  freshBrowserSignInRequired: z.literal(true),
  reason: z.enum(["no_retained_session", "retained_store_unavailable", "idle_expired", "server_revoked", "all_sites_removed"]),
  retainedSessionLastUsedAt: maxSafeIntegerSchema.nullable(),
  idleClockReset: z.literal(false),
}).strict();

export const BrowserRestoreRecord21Schema = z.discriminatedUnion("browserSessionsOnRestore", [
  RestoredBrowserSessionSchema,
  LoginRequiredBrowserSessionSchema,
]).superRefine((value, context) => {
  if (value.browserSessionsOnRestore !== "restored") return;
  if (value.retainedSession.restoredAt < value.retainedSession.lastUsedAt) {
    context.addIssue({ code: "custom", path: ["retainedSession", "restoredAt"], message: "restore cannot precede last use" });
  }
  if (value.retainedSession.restoredAt >= value.retainedSession.lastUsedAt + RETAINED_BROWSER_SESSION_IDLE_MS) {
    context.addIssue({ code: "custom", path: ["retainedSession", "restoredAt"], message: "retained session is idle-expired" });
  }
  if (value.retainedSession.idleClockLastUsedAt !== value.retainedSession.lastUsedAt) {
    context.addIssue({ code: "custom", path: ["retainedSession", "idleClockLastUsedAt"], message: "restore must not reset idle clock" });
  }
  if (value.retainedSession.idleExpiresAt !== value.retainedSession.lastUsedAt + RETAINED_BROWSER_SESSION_IDLE_MS) {
    context.addIssue({ code: "custom", path: ["retainedSession", "idleExpiresAt"], message: "idle expiry must derive from last use" });
  }
});
export type BrowserRestoreRecord21 = z.infer<typeof BrowserRestoreRecord21Schema>;

export const BrowserImportRecipientKeyRecordSchema = z.object({
  meta: PlatformSignedMetaSchema,
  binding: CloudOwnerBindingSchema,
  attachmentEpoch: positiveSafeIntegerSchema,
  hpkeKeyId: keyIdSchema,
  hpkePublicKey: base64urlSchema.check(utf16Length(43)),
  kem: z.literal("DHKEM_X25519_HKDF_SHA256"),
  publishedAt: maxSafeIntegerSchema,
  pinning: z.literal("computer_attachment_epoch"),
}).strict().superRefine((value, context) => {
  if (browserImportHpkeKeyId(value.hpkePublicKey) !== value.hpkeKeyId) {
    context.addIssue({ code: "custom", path: ["hpkeKeyId"], message: "HPKE key id must hash the raw public key" });
  }
});

export const BrowserImportRecipientKeyReadRequestSchema = z.object({
  meta: OwnerSignedMetaSchema,
  ownerUserId: userIdSchema,
  computerId: uuidSchema,
  attachmentEpoch: positiveSafeIntegerSchema,
}).strict();

export const BrowserSessionRemovalRequestSchema = z.object({
  meta: PlatformSignedMetaSchema,
  removalId: uuidSchema,
  ownerUserId: userIdSchema,
  selectedAgents: z.array(uuidSchema).min(1).max(32)
    .refine((items) => new Set(items).size === items.length, "agents must be unique"),
  expectedAttachmentEpoch: positiveSafeIntegerSchema,
  scope: z.union([
    z.object({
      kind: z.literal("sites"),
      sitesDigest: sitesDigestSchema,
      siteCount: positiveSafeIntegerSchema.max(1_000),
      encryptedSites: z.object({
        hpkeKeyId: keyIdSchema,
        plaintextEncoding: z.literal("RFC8785_JCS_UTF8"),
        ciphertext: encodedCiphertextSchema,
        ciphertextDigest: sha256Schema,
      }).strict(),
    }).strict(),
    z.object({ kind: z.literal("all") }).strict(),
  ]),
}).strict();

const BrowserSessionRemovalReceiptBaseSchema = z.object({
  removalId: uuidSchema,
  ownerUserId: userIdSchema,
  counts: BrowserCountSummarySchema,
  removalTombstoneCommitted: z.literal(true),
  valuesRecorded: z.literal(false),
});
export const BrowserSessionRemovalReceiptSchema = z.discriminatedUnion("outcome", [
  BrowserSessionRemovalReceiptBaseSchema.extend({
    outcome: z.literal("removed"),
    removedAt: maxSafeIntegerSchema,
    pendingAcknowledgements: z.array(uuidSchema).length(0),
  }).strict(),
  BrowserSessionRemovalReceiptBaseSchema.extend({
    outcome: z.literal("pending_offline"),
    removedAt: maxSafeIntegerSchema,
    pendingAcknowledgements: z.array(uuidSchema).min(1).max(128)
      .refine((items) => new Set(items).size === items.length, "pending devices must be unique"),
  }).strict(),
]);

export const BrowserSessionRemovalAcknowledgementSchema = z.object({
  meta: DeviceIdentitySignedMetaSchema,
  removalId: uuidSchema,
  deviceId: uuidSchema,
  acknowledgedAt: maxSafeIntegerSchema,
  scope: z.union([
    z.object({ kind: z.literal("sites"), sitesDigest: sitesDigestSchema, siteCount: positiveSafeIntegerSchema.max(1_000) }).strict(),
    z.object({ kind: z.literal("all") }).strict(),
  ]),
  valuesRecorded: z.literal(false),
}).strict().superRefine((value, context) => {
  if (value.meta.deviceServiceId !== value.deviceId) {
    context.addIssue({ code: "custom", path: ["meta", "deviceServiceId"], message: "identity signer must be the acknowledging device" });
  }
});

export const BrowserEraseRequestSchema = z.object({
  meta: PlatformSignedMetaSchema,
  erasureId: uuidSchema,
  storageEraseRequestId: uuidSchema,
  ownerUserId: userIdSchema,
  eraseEpoch: positiveSafeIntegerSchema,
  scope: z.enum(["agent_deletion", "account_deletion"]),
  selectedAgents: z.array(uuidSchema).min(1).max(32)
    .refine((items) => new Set(items).size === items.length, "agents must be unique"),
}).strict();

export const BROWSER_ERASE_SCOPES = [
  "browser_profiles", "retained_bundles", "snapshots",
  "backups", "pending_transfers", "mac_scratch",
] as const;
const BrowserEraseStepSchema = z.object({
  scope: z.enum(BROWSER_ERASE_SCOPES),
  outcome: z.enum(["erased", "pending_offline"]),
  completedAt: maxSafeIntegerSchema.nullable(),
}).strict().superRefine((value, context) => {
  if (value.outcome === "erased" && value.completedAt === null) {
    context.addIssue({ code: "custom", path: ["completedAt"], message: "erased step needs completion time" });
  }
  if (value.outcome === "pending_offline" && value.completedAt !== null) {
    context.addIssue({ code: "custom", path: ["completedAt"], message: "pending step has no completion time" });
  }
});
const BrowserEraseReceiptBaseSchema = z.object({
  erasureId: uuidSchema,
  storageEraseRequestId: uuidSchema,
  ownerUserId: userIdSchema,
  eraseEpoch: positiveSafeIntegerSchema,
  scope: z.enum(["agent_deletion", "account_deletion"]),
  steps: z.array(BrowserEraseStepSchema).length(6)
    .refine((items) => new Set(items.map(({ scope }) => scope)).size === BROWSER_ERASE_SCOPES.length, "every erase scope must appear once"),
  tombstoneCommitted: z.literal(true),
});
export const BrowserEraseReceiptSchema = z.discriminatedUnion("outcome", [
  BrowserEraseReceiptBaseSchema.extend({
    outcome: z.literal("complete"),
    pendingAcknowledgements: z.array(uuidSchema).length(0),
  }).strict(),
  BrowserEraseReceiptBaseSchema.extend({
    outcome: z.literal("pending_offline"),
    pendingAcknowledgements: z.array(uuidSchema).min(1).max(128)
      .refine((items) => new Set(items).size === items.length, "pending devices must be unique"),
  }).strict(),
]).superRefine((value, context) => {
  const hasPending = value.steps.some(({ outcome }) => outcome === "pending_offline");
  if (value.outcome === "complete" && hasPending) {
    context.addIssue({ code: "custom", path: ["steps"], message: "complete receipt cannot contain pending work" });
  }
  if (value.outcome === "pending_offline" && !hasPending) {
    context.addIssue({ code: "custom", path: ["steps"], message: "pending receipt must identify pending work" });
  }
});

export const BrowserEraseTombstoneSchema = z.object({
  erasureId: uuidSchema,
  ownerUserId: userIdSchema,
  eraseEpoch: positiveSafeIntegerSchema,
  selectedAgents: z.array(uuidSchema).min(1).max(32),
  committedAt: maxSafeIntegerSchema,
  state: z.literal("authoritative"),
  resurrection: z.literal("forbidden"),
}).strict();

export const BrowserEraseAcknowledgementSchema = z.object({
  meta: DeviceIdentitySignedMetaSchema,
  erasureId: uuidSchema,
  deviceId: uuidSchema,
  eraseEpoch: positiveSafeIntegerSchema,
  acknowledgedAt: maxSafeIntegerSchema,
  erasedScopes: z.array(z.enum(BROWSER_ERASE_SCOPES)).min(1).max(6)
    .refine((items) => new Set(items).size === items.length, "scopes must be unique"),
  valuesRecorded: z.literal(false),
}).strict().superRefine((value, context) => {
  if (value.meta.deviceServiceId !== value.deviceId) {
    context.addIssue({ code: "custom", path: ["meta", "deviceServiceId"], message: "identity signer must be the acknowledging device" });
  }
});

export const BrowserEncryptedSitesPlaintextSchema = z.object({
  sites: z.array(siteDomainSchema).min(1).max(1_000)
    .refine((items) => new Set(items).size === items.length, "sites must be unique"),
}).strict();
export type BrowserEncryptedSitesPlaintext = z.infer<typeof BrowserEncryptedSitesPlaintextSchema>;

export const BrowserRemovedSiteEntrySchema = z.object({
  site: siteDomainSchema,
  removedAt: maxSafeIntegerSchema,
}).strict();
export type BrowserRemovedSiteEntry = z.infer<typeof BrowserRemovedSiteEntrySchema>;

export const BrowserStorageEraseCompletionSchema = z.object({
  storageReceipt: CloudEraseReceiptSchema,
  browserEraseReceipt: BrowserEraseReceiptSchema,
}).strict().superRefine((value, context) => {
  const browser = value.browserEraseReceipt;
  if (browser.outcome !== "complete") {
    context.addIssue({ code: "custom", path: ["browserEraseReceipt", "outcome"], message: "storage erase cannot complete while browser erase is pending" });
  }
  if (browser.storageEraseRequestId !== value.storageReceipt.requestId) {
    context.addIssue({ code: "custom", path: ["browserEraseReceipt", "storageEraseRequestId"], message: "browser erase must bind the storage erase request" });
  }
  if (browser.ownerUserId !== value.storageReceipt.binding.ownerUserId) {
    context.addIssue({ code: "custom", path: ["browserEraseReceipt", "ownerUserId"], message: "browser and storage erase owners must match" });
  }
  if (browser.scope !== value.storageReceipt.scope) {
    context.addIssue({ code: "custom", path: ["browserEraseReceipt", "scope"], message: "browser and storage erase scopes must match" });
  }
});

export const AgentHomeBrowserSessionBoundarySchema = z.object({
  homeId: uuidSchema,
  browserProfilesInPortableCheckpoints: z.literal(false),
  retainedSessionStore: z.literal("separate_encrypted_store"),
  retainedSessionRestoreContract: z.literal(CLOUD_EXECUTION_V21_PROFILE),
  retainedSessionRestoreOutcome: z.literal("restored_when_current"),
  accountRestoreBrowserMessage: z.literal("browser.restore.record"),
  cloudRestoreRecordBrowserState: z.literal("forbidden"),
}).strict();

function requireUnicodeScalarString(value: string): void {
  for (let index = 0; index < value.length; index += 1) {
    const code = value.charCodeAt(index);
    if (code >= 0xd800 && code <= 0xdbff) {
      const next = value.charCodeAt(index + 1);
      if (next < 0xdc00 || next > 0xdfff) throw new TypeError("JCS requires Unicode scalar strings");
      index += 1;
    } else if (code >= 0xdc00 && code <= 0xdfff) {
      throw new TypeError("JCS requires Unicode scalar strings");
    }
  }
}

function jcsJson(value: unknown): string {
  if (value === null || typeof value === "boolean") return JSON.stringify(value);
  if (typeof value === "string") {
    requireUnicodeScalarString(value);
    return JSON.stringify(value);
  }
  if (typeof value === "number") {
    if (!Number.isFinite(value)) throw new TypeError("JCS forbids non-finite numbers");
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) return `[${value.map(jcsJson).join(",")}]`;
  if (typeof value !== "object" || value === undefined) throw new TypeError("value is not JSON");
  const object = value as Record<string, unknown>;
  const keys = Object.keys(object).sort();
  for (const key of keys) requireUnicodeScalarString(key);
  return `{${keys.map((key) => `${JSON.stringify(key)}:${jcsJson(object[key])}`).join(",")}}`;
}

function decodeBase64url(value: string): Uint8Array {
  const base64 = value.replace(/-/gu, "+").replace(/_/gu, "/") + "=".repeat((4 - value.length % 4) % 4);
  const binary = atob(base64);
  return Uint8Array.from(binary, (character) => character.charCodeAt(0));
}

function encodeBase64url(value: Uint8Array): string {
  return btoa(String.fromCharCode(...value)).replace(/=/gu, "").replace(/\+/gu, "-").replace(/\//gu, "_");
}

function digestBase64url(value: string): string {
  return bytesToHex(sha256(decodeBase64url(value)));
}

function concatBytes(...parts: Uint8Array[]): Uint8Array {
  const output = new Uint8Array(parts.reduce((total, part) => total + part.byteLength, 0));
  let offset = 0;
  for (const part of parts) {
    output.set(part, offset);
    offset += part.byteLength;
  }
  return output;
}

function hexBytes(value: string): Uint8Array {
  return Uint8Array.from(value.match(/../gu) ?? [], (byte) => Number.parseInt(byte, 16));
}

/** RFC 8785 JCS UTF-8 bytes used verbatim as HPKE AAD. */
export function browserImportAadBytes(authenticatedData: BrowserImportAuthenticatedData): Uint8Array {
  return new TextEncoder().encode(jcsJson(BrowserImportAuthenticatedDataSchema.parse(authenticatedData)));
}

/** SHA-256 hex of RFC 8785 JCS UTF-8 for the complete consent/admission record. */
export function browserImportAdmissionDigest(admission: BrowserImportAdmission): string {
  return bytesToHex(sha256(new TextEncoder().encode(jcsJson(BrowserImportAdmissionSchema.parse(admission)))));
}

/** SHA-256 over JCS [{site,decision}] sorted by site, encoded as unpadded base64url. */
export function browserImportSitesDigest(siteSelections: readonly BrowserImportSiteSelection[]): string {
  const selections = BrowserImportSiteSelectionsSchema.parse(siteSelections);
  const digestInput = selections
    .map(({ domain, disposition }) => ({ site: domain, decision: disposition }))
    .sort((left, right) => left.site < right.site ? -1 : left.site > right.site ? 1 : 0);
  return encodeBase64url(sha256(new TextEncoder().encode(jcsJson(digestInput))));
}

/** Canonical plaintext bytes sealed by the browser-import HPKE envelope. */
export function browserImportBundleBytes(bundle: BrowserStorageStateBundle): Uint8Array {
  return new TextEncoder().encode(jcsJson(BrowserStorageStateBundleSchema.parse(bundle)));
}

/** Canonical plaintext bytes sealed inside a selected-site removal request. */
export function browserImportEncryptedSitesBytes(sites: BrowserEncryptedSitesPlaintext): Uint8Array {
  return new TextEncoder().encode(jcsJson(BrowserEncryptedSitesPlaintextSchema.parse(sites)));
}

/** base64url(SHA-256(raw X25519 public key)). */
export function browserImportHpkeKeyId(hpkePublicKey: string): string {
  const publicKey = base64urlSchema.check(utf16Length(43)).parse(hpkePublicKey);
  return encodeBase64url(sha256(decodeBase64url(publicKey)));
}

/** P-256 approval-key signature input: domain, AAD, admission digest and ciphertext digest. */
export function browserImportSignatureBytes(envelope: BrowserImportEnvelope): Uint8Array {
  const parsed = BrowserImportEnvelopeSchema.parse(envelope);
  return concatBytes(
    new TextEncoder().encode(`${BROWSER_IMPORT_HPKE_INFO}\0`),
    browserImportAadBytes(parsed.authenticatedData),
    Uint8Array.of(0),
    hexBytes(parsed.admissionDigest),
    hexBytes(parsed.ciphertextDigest),
  );
}

export interface BrowserImportVerifiedControllerSignatureFact {
  valid: boolean;
  signerKeyId: string;
}

export interface BrowserImportRecipientKeyContext {
  authenticatedOwnerUserId: string | null;
  ownerUserId: string;
  computerId: string;
  attachmentEpoch: number;
  pinnedControllerKeyIds: string[];
  verifiedSignature: BrowserImportVerifiedControllerSignatureFact;
}

export type BrowserImportRecipientKeyDecision =
  | { outcome: "accepted"; reason: "owner_authenticated_controller_key"; hpkeKeyId: string; hpkePublicKey: string }
  | { outcome: "refused"; reason: "owner_unauthenticated" | "wrong_owner" | "wrong_computer" | "stale_attachment_epoch" | "unpinned_controller_key" | "forged_controller_signature" | "hpke_key_id_mismatch" };

/** Mac-side recipient-key admission against owner auth and its enrollment-pinned controller keys. */
export function decideBrowserImportRecipientKey(
  request: z.infer<typeof BrowserImportRecipientKeyReadRequestSchema>,
  record: z.input<typeof BrowserImportRecipientKeyRecordSchema>,
  context: BrowserImportRecipientKeyContext,
): BrowserImportRecipientKeyDecision {
  const parsedRequest = BrowserImportRecipientKeyReadRequestSchema.parse(request);
  if (context.authenticatedOwnerUserId === null) return { outcome: "refused", reason: "owner_unauthenticated" };
  if (context.authenticatedOwnerUserId !== context.ownerUserId) return { outcome: "refused", reason: "wrong_owner" };
  if (parsedRequest.ownerUserId !== context.ownerUserId) return { outcome: "refused", reason: "wrong_owner" };
  if (parsedRequest.computerId !== context.computerId) return { outcome: "refused", reason: "wrong_computer" };
  if (parsedRequest.attachmentEpoch !== context.attachmentEpoch) return { outcome: "refused", reason: "stale_attachment_epoch" };
  if (!context.pinnedControllerKeyIds.includes(record.meta.signerKeyId)) {
    return { outcome: "refused", reason: "unpinned_controller_key" };
  }
  if (!context.verifiedSignature.valid || context.verifiedSignature.signerKeyId !== record.meta.signerKeyId) {
    return { outcome: "refused", reason: "forged_controller_signature" };
  }
  if (record.binding.ownerUserId !== context.ownerUserId) return { outcome: "refused", reason: "wrong_owner" };
  if (record.binding.computerId !== context.computerId) return { outcome: "refused", reason: "wrong_computer" };
  if (record.attachmentEpoch !== context.attachmentEpoch) return { outcome: "refused", reason: "stale_attachment_epoch" };
  if (browserImportHpkeKeyId(record.hpkePublicKey) !== record.hpkeKeyId) {
    return { outcome: "refused", reason: "hpke_key_id_mismatch" };
  }
  const parsedRecord = BrowserImportRecipientKeyRecordSchema.parse(record);
  return {
    outcome: "accepted",
    reason: "owner_authenticated_controller_key",
    hpkeKeyId: parsedRecord.hpkeKeyId,
    hpkePublicKey: parsedRecord.hpkePublicKey,
  };
}

export interface BrowserImportVerifiedSites {
  sitesDigest: string;
  siteCount: number;
  skippedSiteCount: number;
  includedSites: string[];
  skippedSites: string[];
}

export type BrowserImportSiteVerificationDecision =
  | { outcome: "accepted"; reason: "sites_digest_verified"; verifiedSites: BrowserImportVerifiedSites }
  | { outcome: "refused"; reason: "sites_digest_mismatch" };

/** Post-decryption verification. No cookie may load until this succeeds. */
export function decideBrowserImportSites(
  bundle: BrowserStorageStateBundle,
  envelope: BrowserImportEnvelope,
  admission: BrowserImportAdmission,
): BrowserImportSiteVerificationDecision {
  const parsedBundle = BrowserStorageStateBundleSchema.parse(bundle);
  const parsedEnvelope = BrowserImportEnvelopeSchema.parse(envelope);
  const parsedAdmission = BrowserImportAdmissionSchema.parse(admission);
  const sitesDigest = browserImportSitesDigest(parsedBundle.siteSelections);
  const includedSites = parsedBundle.siteSelections
    .filter(({ disposition }) => disposition !== "skipped_default")
    .map(({ domain }) => domain);
  const skippedSites = parsedBundle.siteSelections
    .filter(({ disposition }) => disposition === "skipped_default")
    .map(({ domain }) => domain);
  if (sitesDigest !== parsedEnvelope.authenticatedData.sitesDigest
    || sitesDigest !== parsedAdmission.sitesDigest
    || parsedBundle.siteSelections.length !== parsedEnvelope.authenticatedData.siteCount
    || parsedBundle.siteSelections.length !== parsedAdmission.siteCount
    || skippedSites.length !== parsedAdmission.skippedSiteCount) {
    return { outcome: "refused", reason: "sites_digest_mismatch" };
  }
  return {
    outcome: "accepted",
    reason: "sites_digest_verified",
    verifiedSites: {
      sitesDigest,
      siteCount: parsedBundle.siteSelections.length,
      skippedSiteCount: skippedSites.length,
      includedSites,
      skippedSites,
    },
  };
}

export interface BrowserImportVerifiedSignatureFact {
  valid: boolean;
  signerState: "active" | "revoked" | "unknown";
  ownerUserId: string;
  deviceServiceId: string;
  approvalKeyId: string;
}

export interface BrowserImportAdmissionContext {
  ownerUserId: string;
  allowedAgents: string[];
  primaryAgentPrincipal: string;
  computerId: string;
  authenticatedAttachmentEpoch: number;
  currentAttachmentEpoch: number;
  now: number;
  admittedAt: number;
  importIdSeen: boolean;
  eraseState: "none" | "pending_offline" | "complete";
  removedAfter: number | null;
  consentRevoked: boolean;
  verifiedSignature: BrowserImportVerifiedSignatureFact;
}
export type BrowserImportAdmissionDecision =
  | { outcome: "accepted"; reason: "current_recipient" }
  | { outcome: "refused"; reason: Exclude<(typeof BROWSER_IMPORT_DECISIONS)[number], "accepted"> };

function admissionMatchesAad(admission: BrowserImportAdmission, aad: BrowserImportAuthenticatedData): boolean {
  return admission.importId === aad.importId
    && admission.ownerUserId === aad.ownerUserId
    && admission.approvedAt <= aad.createdAt
    && admission.expiresAt === aad.expiresAt
    && admission.sitesDigest === aad.sitesDigest
    && admission.siteCount === aad.siteCount
    && admission.recipientBasis === aad.recipientBasis
    && admission.recipient.computerId === aad.computerId
    && admission.recipient.attachmentEpoch === aad.attachmentEpoch
    && jcsJson(admission.selectedAgents) === jcsJson(aad.selectedAgents);
}

export function decideBrowserImportAdmission(
  envelope: BrowserImportEnvelope,
  admission: BrowserImportAdmission,
  context: BrowserImportAdmissionContext,
): BrowserImportAdmissionDecision {
  if (context.eraseState === "complete") return { outcome: "refused", reason: "tombstoned" };
  if (context.eraseState === "pending_offline") return { outcome: "refused", reason: "erase_pending_offline" };
  if (envelope.authenticatedData.ownerUserId !== context.ownerUserId) {
    return { outcome: "refused", reason: "wrong_owner" };
  }
  if (context.verifiedSignature.signerState === "revoked") return { outcome: "refused", reason: "revoked_signer" };
  if (context.verifiedSignature.signerState === "unknown") return { outcome: "refused", reason: "unknown_signer" };
  if (!context.verifiedSignature.valid
    || context.verifiedSignature.ownerUserId !== context.ownerUserId
    || context.verifiedSignature.deviceServiceId !== envelope.signer.deviceServiceId
    || context.verifiedSignature.approvalKeyId !== envelope.signer.approvalKeyId) {
    return { outcome: "refused", reason: "forged_sender" };
  }
  if (browserImportAdmissionDigest(admission) !== envelope.admissionDigest
    || !admissionMatchesAad(admission, envelope.authenticatedData)) {
    return { outcome: "refused", reason: "admission_mismatch" };
  }
  if (context.importIdSeen) return { outcome: "refused", reason: "replayed_import_id" };
  if (context.consentRevoked) return { outcome: "refused", reason: "consent_revoked" };
  if (context.removedAfter !== null && context.removedAfter >= context.admittedAt) {
    return { outcome: "refused", reason: "removed_after_seal" };
  }
  const agents = envelope.authenticatedData.selectedAgents.map(({ agentPrincipal }) => agentPrincipal);
  if (agents.some((agentPrincipal) => !context.allowedAgents.includes(agentPrincipal))
    || (envelope.authenticatedData.recipientBasis === "primary_default"
      && (agents.length !== 1 || agents[0] !== context.primaryAgentPrincipal))) {
    return { outcome: "refused", reason: "wrong_agent" };
  }
  if (envelope.recipient.computerId !== context.computerId) {
    return { outcome: "refused", reason: "wrong_recipient" };
  }
  if (envelope.recipient.attachmentEpoch !== context.authenticatedAttachmentEpoch) {
    return { outcome: "refused", reason: "wrong_recipient_epoch" };
  }
  if (envelope.authenticatedData.attachmentEpoch !== context.currentAttachmentEpoch) {
    return { outcome: "refused", reason: "stale_attachment_epoch" };
  }
  if (envelope.authenticatedData.createdAt > context.now + BROWSER_IMPORT_MAX_FUTURE_SKEW_MS) {
    return { outcome: "refused", reason: "created_in_future" };
  }
  if (context.now >= envelope.authenticatedData.expiresAt) {
    return { outcome: "refused", reason: "expired" };
  }
  return { outcome: "accepted", reason: "current_recipient" };
}

export interface BrowserSessionRestoreInput {
  now: number;
  eraseState: "none" | "pending_offline" | "complete";
  retainedSessionPresent: boolean;
  recoveryAvailable: boolean;
  lastUsedAt: number | null;
  serverRevoked: boolean;
  retainedSites: string[];
  removedSites: string[];
}
export type BrowserSessionRestoreDecision =
  | { outcome: "restored"; reason: "retained_session_current"; idleClockLastUsedAt: number; idleClockReset: false; restoredSites: string[] }
  | { outcome: "login_required"; reason: "no_retained_session" | "retained_store_unavailable" | "idle_expired" | "server_revoked" | "all_sites_removed" }
  | { outcome: "refused"; reason: "tombstoned" | "erase_pending_offline" };

export function decideBrowserSessionRestore(input: BrowserSessionRestoreInput): BrowserSessionRestoreDecision {
  if (input.eraseState === "complete") return { outcome: "refused", reason: "tombstoned" };
  if (input.eraseState === "pending_offline") return { outcome: "refused", reason: "erase_pending_offline" };
  if (!input.retainedSessionPresent || input.lastUsedAt === null) {
    return { outcome: "login_required", reason: "no_retained_session" };
  }
  if (input.serverRevoked) return { outcome: "login_required", reason: "server_revoked" };
  if (input.now >= input.lastUsedAt + RETAINED_BROWSER_SESSION_IDLE_MS) {
    return { outcome: "login_required", reason: "idle_expired" };
  }
  if (!input.recoveryAvailable) return { outcome: "login_required", reason: "retained_store_unavailable" };
  const removed = new Set(input.removedSites);
  const restoredSites = input.retainedSites.filter((site) => !removed.has(site));
  if (restoredSites.length === 0) return { outcome: "login_required", reason: "all_sites_removed" };
  return {
    outcome: "restored",
    reason: "retained_session_current",
    idleClockLastUsedAt: input.lastUsedAt,
    idleClockReset: false,
    restoredSites,
  };
}

function normalizedCookieDomain(domain: string): string {
  return domain.startsWith(".") ? domain.slice(1) : domain;
}

function domainWithinSite(domain: string, site: string): boolean {
  return domain === site || domain.endsWith(`.${site}`);
}

/** Post-decryption cookie gate. Sites can only come from decideBrowserImportSites(). */
export function isBrowserCookieDomainAllowed(
  cookieDomain: string,
  verifiedSites: BrowserImportVerifiedSites,
): boolean {
  const domain = normalizedCookieDomain(cookieDomain);
  if (verifiedSites.skippedSites.some((site) => domainWithinSite(domain, site))) return false;
  return verifiedSites.includedSites.some((site) => domainWithinSite(domain, site));
}

export type BrowserImportCookieLoadDecision =
  | { outcome: "loaded"; reason: "verified_current_sites"; cookies: z.infer<typeof BrowserCookieSchema>[] }
  | { outcome: "revoked"; reason: "site_removed_during_load"; removedSites: string[] };

/** Final load-time gate. A removal at/after server admission revokes; older removal yields to fresh consent. */
export function decideBrowserImportCookieLoad(
  bundle: BrowserStorageStateBundle,
  verifiedSites: BrowserImportVerifiedSites,
  currentRemovedSites: readonly BrowserRemovedSiteEntry[],
  admittedAt: number,
): BrowserImportCookieLoadDecision {
  const parsedBundle = BrowserStorageStateBundleSchema.parse(bundle);
  const removed = z.array(BrowserRemovedSiteEntrySchema).max(1_000).parse(currentRemovedSites)
    .filter(({ site, removedAt }) => removedAt >= admittedAt && verifiedSites.includedSites.includes(site))
    .map(({ site }) => site);
  if (removed.length > 0) {
    return { outcome: "revoked", reason: "site_removed_during_load", removedSites: [...new Set(removed)].sort() };
  }
  return {
    outcome: "loaded",
    reason: "verified_current_sites",
    cookies: parsedBundle.cookies.filter(({ domain }) => isBrowserCookieDomainAllowed(domain, verifiedSites)),
  };
}

export interface BrowserDeviceVerifiedSignatureFact {
  valid: boolean;
  signerState: "active" | "revoked" | "unknown";
  deviceServiceId: string;
  signerKeyId: string;
}

export interface BrowserAcknowledgementSequenceFloor {
  deviceId: string;
  sequence: number;
}

export interface BrowserEraseAcknowledgementContext {
  erasureId: string;
  eraseEpoch: number;
  pendingAcknowledgements: string[];
  pendingScopes: (typeof BROWSER_ERASE_SCOPES)[number][];
  ackSequenceFloors: BrowserAcknowledgementSequenceFloor[];
  verifiedSignature: BrowserDeviceVerifiedSignatureFact;
}
export type BrowserEraseAcknowledgementDecision =
  | { outcome: "accepted"; remainingScopes: (typeof BROWSER_ERASE_SCOPES)[number][]; deviceStillPending: boolean; nextAckSequenceFloor: number }
  | { outcome: "refused"; reason: "wrong_erasure" | "wrong_erase_epoch" | "device_not_pending" | "ack_sequence_replay" | "forged_acknowledgement" | "revoked_signer" | "unknown_signer" | "scope_not_pending" };

export function decideBrowserEraseAcknowledgement(
  acknowledgement: z.infer<typeof BrowserEraseAcknowledgementSchema>,
  context: BrowserEraseAcknowledgementContext,
): BrowserEraseAcknowledgementDecision {
  if (acknowledgement.erasureId !== context.erasureId) {
    return { outcome: "refused", reason: "wrong_erasure" };
  }
  if (acknowledgement.eraseEpoch !== context.eraseEpoch) {
    return { outcome: "refused", reason: "wrong_erase_epoch" };
  }
  if (!context.pendingAcknowledgements.includes(acknowledgement.deviceId)) {
    return { outcome: "refused", reason: "device_not_pending" };
  }
  const floor = context.ackSequenceFloors.find(({ deviceId }) => deviceId === acknowledgement.deviceId)?.sequence;
  if (floor === undefined || acknowledgement.meta.sequence < floor) {
    return { outcome: "refused", reason: "ack_sequence_replay" };
  }
  if (context.verifiedSignature.signerState === "revoked") return { outcome: "refused", reason: "revoked_signer" };
  if (context.verifiedSignature.signerState === "unknown") return { outcome: "refused", reason: "unknown_signer" };
  if (!context.verifiedSignature.valid
    || context.verifiedSignature.deviceServiceId !== acknowledgement.deviceId
    || context.verifiedSignature.deviceServiceId !== acknowledgement.meta.deviceServiceId
    || context.verifiedSignature.signerKeyId !== acknowledgement.meta.signerKeyId) {
    return { outcome: "refused", reason: "forged_acknowledgement" };
  }
  if (acknowledgement.erasedScopes.some((scope) => !context.pendingScopes.includes(scope))) {
    return { outcome: "refused", reason: "scope_not_pending" };
  }
  const acknowledged = new Set(acknowledgement.erasedScopes);
  const remainingScopes = context.pendingScopes.filter((scope) => !acknowledged.has(scope));
  return {
    outcome: "accepted",
    remainingScopes,
    deviceStillPending: remainingScopes.length > 0,
    nextAckSequenceFloor: acknowledgement.meta.sequence + 1,
  };
}

export interface BrowserSessionRemovalAcknowledgementContext {
  removalId: string;
  scope: z.infer<typeof BrowserSessionRemovalAcknowledgementSchema>["scope"];
  pendingAcknowledgements: string[];
  ackSequenceFloors: BrowserAcknowledgementSequenceFloor[];
  verifiedSignature: BrowserDeviceVerifiedSignatureFact;
}

export type BrowserSessionRemovalAcknowledgementDecision =
  | { outcome: "accepted"; state: "pending_offline" | "complete"; remainingAcknowledgements: string[]; nextAckSequenceFloor: number }
  | { outcome: "refused"; reason: "wrong_removal" | "device_not_pending" | "ack_sequence_replay" | "forged_acknowledgement" | "revoked_signer" | "unknown_signer" | "scope_mismatch" };

/** A pending removal completes only after every pending device acknowledges the exact removal scope. */
export function decideBrowserSessionRemovalAcknowledgement(
  acknowledgement: z.infer<typeof BrowserSessionRemovalAcknowledgementSchema>,
  context: BrowserSessionRemovalAcknowledgementContext,
): BrowserSessionRemovalAcknowledgementDecision {
  if (acknowledgement.removalId !== context.removalId) return { outcome: "refused", reason: "wrong_removal" };
  if (!context.pendingAcknowledgements.includes(acknowledgement.deviceId)) {
    return { outcome: "refused", reason: "device_not_pending" };
  }
  const floor = context.ackSequenceFloors.find(({ deviceId }) => deviceId === acknowledgement.deviceId)?.sequence;
  if (floor === undefined || acknowledgement.meta.sequence < floor) {
    return { outcome: "refused", reason: "ack_sequence_replay" };
  }
  if (context.verifiedSignature.signerState === "revoked") return { outcome: "refused", reason: "revoked_signer" };
  if (context.verifiedSignature.signerState === "unknown") return { outcome: "refused", reason: "unknown_signer" };
  if (!context.verifiedSignature.valid
    || context.verifiedSignature.deviceServiceId !== acknowledgement.deviceId
    || context.verifiedSignature.deviceServiceId !== acknowledgement.meta.deviceServiceId
    || context.verifiedSignature.signerKeyId !== acknowledgement.meta.signerKeyId) {
    return { outcome: "refused", reason: "forged_acknowledgement" };
  }
  const sameScope = acknowledgement.scope.kind === context.scope.kind
    && (acknowledgement.scope.kind === "all"
      || (context.scope.kind === "sites"
        && acknowledgement.scope.sitesDigest === context.scope.sitesDigest
        && acknowledgement.scope.siteCount === context.scope.siteCount));
  if (!sameScope) return { outcome: "refused", reason: "scope_mismatch" };
  const remainingAcknowledgements = context.pendingAcknowledgements
    .filter((deviceId) => deviceId !== acknowledgement.deviceId);
  return {
    outcome: "accepted",
    state: remainingAcknowledgements.length === 0 ? "complete" : "pending_offline",
    remainingAcknowledgements,
    nextAckSequenceFloor: acknowledgement.meta.sequence + 1,
  };
}
