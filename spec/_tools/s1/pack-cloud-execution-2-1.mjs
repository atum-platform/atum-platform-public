// atum.cloud-execution/2.1 — encrypted browser import, restore and erasure.
import {
  T, arr, bool, constant, enumOf, fixture, int, machineFixture, meta, nullable, obj,
  oneOf, readme, ref, str, tuple,
} from "./cloud-computer-common.mjs";
import { canonicalJson } from "./lib.mjs";
import { createHash } from "node:crypto";

const DIR = "spec/cloud-execution/v2.1";
const BASE = "spec/cloud-execution/v2";
const MAX = 9_007_199_254_740_991;
const IMPORT_TTL_MS = 900_000;
const FUTURE_SKEW_MS = 30_000;
const RETAINED_IDLE_MS = 7_776_000_000;
const MAX_COOKIES = 20_000;
const MAX_COOKIE_VALUE_BYTES = 4_096;
const MAX_CIPHERTEXT_BYTES = 134_217_728;
const MAX_CIPHERTEXT_B64U = 178_956_971;
const HPKE_INFO = "atum.browser-import/v1";
const importId = "12121212-1212-4212-8212-121212121212";
const removalId = "13131313-1313-4313-8313-131313131313";
const erasureId = "14141414-1414-4414-8414-141414141414";
const otherComputer = "15151515-1515-4515-8515-151515151515";
const owner = T.ownerUserId;
const agent = T.agentPrincipal;
const computer = T.computerId;

const siteDomain = str(3, 253, "(?![0-9]+(?:[.][0-9]+){3}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:[.][a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+");
const cookieDomain = str(3, 254, "[.]?(?![0-9]+(?:[.][0-9]+){3}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:[.][a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+");
const b64u = str(2, MAX_CIPHERTEXT_B64U, "[A-Za-z0-9_-]+");
const sourceSchema = obj({
  browser: enumOf(["chrome", "arc", "brave", "edge", "safari"]),
  profileOrdinal: int(1, 1_024),
});
const selectedAgentSchema = obj({ agentPrincipal: ref("uuid"), profileIsolation: constant("separate") });
const siteSelectionSchema = oneOf(
  obj({ domain: siteDomain, category: constant("standard"), disposition: constant("included"), ownerOverride: constant(false) }),
  obj({ domain: siteDomain, category: enumOf(["banking", "wallet", "password_manager"]), disposition: constant("skipped_default"), ownerOverride: constant(false) }),
  obj({ domain: siteDomain, category: enumOf(["banking", "wallet", "password_manager"]), disposition: constant("included_owner_override"), ownerOverride: constant(true) }),
);
const includedSiteSchema = oneOf(
  obj({ domain: siteDomain, category: constant("standard"), disposition: constant("included"), ownerOverride: constant(false) }),
  obj({ domain: siteDomain, category: enumOf(["banking", "wallet", "password_manager"]), disposition: constant("included_owner_override"), ownerOverride: constant(true) }),
);
const countSchema = obj({ siteCount: int(0, MAX), cookieCount: int(0, MAX_COOKIES), originCount: constant(0) });
const erased = (scope) => obj({ scope: constant(scope), outcome: constant("erased"), completedAt: ref("timestamp_ms") });
const offline = (scope) => obj({ scope: constant(scope), outcome: constant("pending_offline"), completedAt: constant(null) });
const maybePending = (scope) => oneOf(erased(scope), offline(scope));
const eraseScopes = ["browser_profiles", "retained_bundles", "snapshots", "backups", "pending_transfers", "mac_scratch"];
const pendingEraseSteps = () => oneOf(...eraseScopes.map((pendingScope) => tuple(
  ...eraseScopes.map((scope) => scope === pendingScope ? offline(scope) : maybePending(scope)),
)));
const deviceIdentityMeta = obj({
  deviceServiceId: ref("uuid"), signer: constant("device_identity"), signerKeyId: ref("key_id"),
  sequence: ref("sequence"), issuedAt: ref("timestamp_ms"), expiresAt: ref("timestamp_ms"),
  nonce: ref("b64u_sha256"), signature: ref("sig64"),
});
const verifiedDeviceSignatureSchema = obj({
  valid: bool, signerState: enumOf(["active", "revoked", "unknown"]),
  deviceServiceId: ref("uuid"), signerKeyId: ref("key_id"),
});
const acknowledgementFloorsSchema = arr(obj({ deviceId: ref("uuid"), sequence: ref("sequence") }), { min: 1, max: 128, unique: true });
const verifiedSitesSchema = obj({
  sitesDigest: ref("b64u_sha256"), siteCount: int(1, 1_000), skippedSiteCount: int(0, 1_000),
  includedSites: arr(siteDomain, { min: 1, max: 1_000, unique: true }),
  skippedSites: arr(siteDomain, { max: 1_000, unique: true }),
});
const removalScopeSchema = oneOf(
  obj({ kind: constant("sites"), sitesDigest: ref("b64u_sha256"), siteCount: int(1, 1_000) }),
  obj({ kind: constant("all") }),
);
const decisions = [
  "accepted", "tombstoned", "erase_pending_offline", "replayed_import_id", "wrong_owner",
  "wrong_agent", "wrong_recipient", "wrong_recipient_epoch", "stale_attachment_epoch", "expired",
  "created_in_future", "forged_sender", "admission_mismatch", "revoked_signer", "unknown_signer",
  "consent_revoked", "removed_after_seal", "sites_digest_mismatch", "site_removed_during_load",
];

const TYPES = {
  browser_import_agent: selectedAgentSchema,
  browser_import_site_selection: siteSelectionSchema,
  browser_import_included_site: includedSiteSchema,
  browser_import_source: sourceSchema,
  browser_cookie: obj({
    name: str(1, 4_096), value: str(0, MAX_COOKIE_VALUE_BYTES), domain: cookieDomain, path: str(1, 4_096),
    expires: int(-1, 253_402_300_799), httpOnly: bool, secure: bool, sameSite: enumOf(["Strict", "Lax", "None"]),
  }),
  browser_import_bundle: obj({
    siteSelections: arr(ref("browser_import_site_selection"), { min: 1, max: 1_000, unique: true }),
    cookies: arr(ref("browser_cookie"), { max: MAX_COOKIES }),
    origins: arr(obj({}), { max: 0 }),
  }),
  browser_import_aad: obj({
    ownerUserId: ref("user_id"),
    selectedAgents: arr(ref("browser_import_agent"), { min: 1, max: 32, unique: true }),
    recipientBasis: enumOf(["primary_default", "owner_shared"]),
    computerId: ref("uuid"),
    attachmentEpoch: ref("epoch"),
    sitesDigest: ref("b64u_sha256"),
    siteCount: int(1, 1_000),
    importId: ref("uuid"),
    expiresAt: ref("timestamp_ms"),
    createdAt: ref("timestamp_ms"),
    hpkeKeyId: ref("key_id"),
    contentType: constant("playwright_storage_state_cookies_only"),
    plaintextEncoding: constant("RFC8785_JCS_UTF8"),
  }),
  browser_import_envelope: obj({
    authenticatedData: ref("browser_import_aad"),
    admissionDigest: ref("sha256_hex"), ciphertextDigest: ref("sha256_hex"),
    recipient: obj({ computerId: ref("uuid"), attachmentEpoch: ref("epoch") }),
    signer: obj({ deviceServiceId: ref("uuid"), approvalKeyId: ref("key_id") }),
    signatureAlgorithm: constant("ECDSA_P256_SHA256_P1363"), signature: ref("sig64"),
    hpke: obj({
      mode: constant("base"), info: constant(HPKE_INFO), aadEncoding: constant("RFC8785_JCS_UTF8"),
      kem: constant("DHKEM_X25519_HKDF_SHA256"), kdf: constant("HKDF_SHA256"),
      aead: constant("AES_256_GCM"), encapsulatedKey: str(43, 43, "[A-Za-z0-9_-]{43}"), ciphertext: b64u,
    }),
    relayAccess: constant("ciphertext_only"),
  }),
  browser_import_admission: obj({
    importId: ref("uuid"), ownerUserId: ref("user_id"), approvedBy: ref("user_id"),
    approvedAt: ref("timestamp_ms"), source: ref("browser_import_source"),
    sitesDigest: ref("b64u_sha256"), siteCount: int(1, 1_000), skippedSiteCount: int(0, 1_000),
    selectedAgents: arr(ref("browser_import_agent"), { min: 1, max: 32, unique: true }),
    recipientBasis: enumOf(["primary_default", "owner_shared"]),
    recipient: obj({ computerId: ref("uuid"), attachmentEpoch: ref("epoch") }),
    expiresAt: ref("timestamp_ms"), consent: constant("explicit_owner_approval"),
  }),
  browser_import_load_receipt: obj({
    importId: ref("uuid"), binding: ref("owner_binding"), attachmentEpoch: ref("epoch"),
    outcome: constant("loaded"), counts: countSchema, loadedAt: ref("timestamp_ms"),
    valuesRecorded: constant(false),
  }),
  browser_import_audit: obj({
    auditId: ref("uuid"), importId: ref("uuid"), ownerUserId: ref("user_id"),
    event: enumOf(["consent_approved", "transfer_admitted", "loaded", "refused", "removed", "erased"]),
    source: ref("browser_import_source"),
    sitesDigest: ref("b64u_sha256"), siteCount: int(0, 1_000), skippedSiteCount: int(0, 1_000),
    selectedAgents: arr(ref("browser_import_agent"), { min: 1, max: 32, unique: true }),
    recipientBasis: enumOf(["primary_default", "owner_shared"]),
    computerId: ref("uuid"), attachmentEpoch: ref("epoch"), counts: countSchema,
    decision: enumOf(decisions), recordedAt: ref("timestamp_ms"), valuesRecorded: constant(false),
  }),
  browser_restore_record_2_1: oneOf(
    obj({
      binding: ref("owner_binding"), sourceSnapshotId: ref("uuid"), restoredGeneration: ref("epoch"),
      browserSessionsOnRestore: constant("restored"), freshBrowserSignInRequired: constant(false),
      retainedSession: obj({
        lastUsedAt: ref("timestamp_ms"), idleExpiresAt: ref("timestamp_ms"),
        restoredAt: ref("timestamp_ms"), idleClockLastUsedAt: ref("timestamp_ms"),
        idleClockReset: constant(false), revocationState: constant("not_revoked"),
        restoredSiteCount: int(1, 1_000), removedSiteCount: int(0, 1_000),
      }),
    }),
    obj({
      binding: ref("owner_binding"), sourceSnapshotId: ref("uuid"), restoredGeneration: ref("epoch"),
      browserSessionsOnRestore: constant("login_required"), freshBrowserSignInRequired: constant(true),
      reason: enumOf(["no_retained_session", "retained_store_unavailable", "idle_expired", "server_revoked", "all_sites_removed"]),
      retainedSessionLastUsedAt: nullable(ref("timestamp_ms")), idleClockReset: constant(false),
    }),
  ),
  browser_import_recipient_key: obj({
    meta: ref("platform_meta"), binding: ref("owner_binding"), attachmentEpoch: ref("epoch"),
    hpkeKeyId: ref("key_id"), hpkePublicKey: str(43, 43, "[A-Za-z0-9_-]{43}"),
    kem: constant("DHKEM_X25519_HKDF_SHA256"), publishedAt: ref("timestamp_ms"),
    pinning: constant("computer_attachment_epoch"),
  }),
  browser_import_recipient_key_read: obj({
    meta: obj({
      requestId: ref("uuid"), commandId: ref("uuid"), signer: constant("owner_client"),
      signerKeyId: ref("key_id"), sequence: ref("sequence"), issuedAt: ref("timestamp_ms"),
      expiresAt: ref("timestamp_ms"), nonce: ref("b64u_sha256"), signature: ref("sig64"),
    }),
    ownerUserId: ref("user_id"), computerId: ref("uuid"), attachmentEpoch: ref("epoch"),
  }),
  browser_session_removal_request: obj({
    meta: ref("platform_meta"), removalId: ref("uuid"), ownerUserId: ref("user_id"),
    selectedAgents: arr(ref("uuid"), { min: 1, max: 32, unique: true }),
    expectedAttachmentEpoch: ref("epoch"),
    scope: oneOf(
      obj({
        kind: constant("sites"), sitesDigest: ref("b64u_sha256"), siteCount: int(1, 1_000),
        encryptedSites: obj({ hpkeKeyId: ref("key_id"), plaintextEncoding: constant("RFC8785_JCS_UTF8"), ciphertext: b64u, ciphertextDigest: ref("sha256_hex") }),
      }),
      obj({ kind: constant("all") }),
    ),
  }),
  browser_session_removal_receipt: oneOf(
    obj({ removalId: ref("uuid"), ownerUserId: ref("user_id"), outcome: constant("removed"),
      counts: countSchema, removedAt: ref("timestamp_ms"), pendingAcknowledgements: arr(ref("uuid"), { max: 0 }),
      removalTombstoneCommitted: constant(true), valuesRecorded: constant(false) }),
    obj({ removalId: ref("uuid"), ownerUserId: ref("user_id"), outcome: constant("pending_offline"),
      counts: countSchema, removedAt: ref("timestamp_ms"), pendingAcknowledgements: arr(ref("uuid"), { min: 1, max: 128, unique: true }),
      removalTombstoneCommitted: constant(true), valuesRecorded: constant(false) }),
  ),
  browser_session_removal_acknowledgement: obj({
    meta: deviceIdentityMeta, removalId: ref("uuid"), deviceId: ref("uuid"), acknowledgedAt: ref("timestamp_ms"),
    scope: oneOf(
      obj({ kind: constant("sites"), sitesDigest: ref("b64u_sha256"), siteCount: int(1, 1_000) }),
      obj({ kind: constant("all") }),
    ), valuesRecorded: constant(false),
  }),
  browser_erase_request: obj({
    meta: ref("platform_meta"), erasureId: ref("uuid"), storageEraseRequestId: ref("uuid"), ownerUserId: ref("user_id"),
    eraseEpoch: ref("epoch"), scope: enumOf(["agent_deletion", "account_deletion"]),
    selectedAgents: arr(ref("uuid"), { min: 1, max: 32, unique: true }),
  }),
  browser_erase_receipt: oneOf(
    obj({
      erasureId: ref("uuid"), storageEraseRequestId: ref("uuid"), ownerUserId: ref("user_id"), eraseEpoch: ref("epoch"),
      scope: enumOf(["agent_deletion", "account_deletion"]), outcome: constant("complete"),
      steps: tuple(...eraseScopes.map((scope) => erased(scope))),
      pendingAcknowledgements: arr(ref("uuid"), { max: 0 }), tombstoneCommitted: constant(true),
    }),
    obj({
      erasureId: ref("uuid"), storageEraseRequestId: ref("uuid"), ownerUserId: ref("user_id"), eraseEpoch: ref("epoch"),
      scope: enumOf(["agent_deletion", "account_deletion"]), outcome: constant("pending_offline"),
      steps: pendingEraseSteps(),
      pendingAcknowledgements: arr(ref("uuid"), { min: 1, max: 128, unique: true }),
      tombstoneCommitted: constant(true),
    }),
  ),
  browser_erase_tombstone: obj({
    erasureId: ref("uuid"), ownerUserId: ref("user_id"), eraseEpoch: ref("epoch"),
    selectedAgents: arr(ref("uuid"), { min: 1, max: 32, unique: true }),
    committedAt: ref("timestamp_ms"), state: constant("authoritative"),
    resurrection: constant("forbidden"),
  }),
  browser_erase_acknowledgement: obj({
    meta: deviceIdentityMeta, erasureId: ref("uuid"), deviceId: ref("uuid"), eraseEpoch: ref("epoch"),
    acknowledgedAt: ref("timestamp_ms"),
    erasedScopes: arr(enumOf(eraseScopes), { min: 1, max: 6, unique: true }),
    valuesRecorded: constant(false),
  }),
  browser_storage_erase_completion: obj({
    storageReceipt: ref("erase_receipt"),
    browserEraseReceipt: obj({
      erasureId: ref("uuid"), storageEraseRequestId: ref("uuid"), ownerUserId: ref("user_id"),
      eraseEpoch: ref("epoch"), scope: enumOf(["agent_deletion", "account_deletion"]), outcome: constant("complete"),
      steps: tuple(...eraseScopes.map((scope) => erased(scope))),
      pendingAcknowledgements: arr(ref("uuid"), { max: 0 }), tombstoneCommitted: constant(true),
    }),
  }),
  browser_import_admission_case: obj({
    envelope: ref("browser_import_envelope"),
    admission: ref("browser_import_admission"),
    trusted: obj({
      ownerUserId: ref("user_id"), allowedAgents: arr(ref("uuid"), { min: 1, max: 32, unique: true }),
      primaryAgentPrincipal: ref("uuid"),
      computerId: ref("uuid"), authenticatedAttachmentEpoch: ref("epoch"),
      currentAttachmentEpoch: ref("epoch"), now: ref("timestamp_ms"), admittedAt: ref("timestamp_ms"),
      importIdSeen: bool, eraseState: enumOf(["none", "pending_offline", "complete"]),
      removedAfter: nullable(ref("timestamp_ms")), consentRevoked: bool,
      verifiedSignature: obj({
        valid: bool, signerState: enumOf(["active", "revoked", "unknown"]),
        ownerUserId: ref("user_id"), deviceServiceId: ref("uuid"), approvalKeyId: ref("key_id"),
      }),
    }),
    expect: oneOf(
      obj({ outcome: constant("accepted"), reason: constant("current_recipient") }),
      obj({ outcome: constant("refused"), reason: enumOf(decisions.filter((value) => value !== "accepted")) }),
    ),
  }),
  browser_restore_admission_case: obj({
    input: obj({
      now: ref("timestamp_ms"), eraseState: enumOf(["none", "pending_offline", "complete"]), retainedSessionPresent: bool,
      recoveryAvailable: bool, lastUsedAt: nullable(ref("timestamp_ms")), serverRevoked: bool,
      retainedSites: arr(siteDomain, { min: 1, max: 1_000, unique: true }),
      removedSites: arr(siteDomain, { max: 1_000, unique: true }),
    }),
    expect: oneOf(
      obj({
        outcome: constant("restored"), reason: constant("retained_session_current"),
        idleClockLastUsedAt: ref("timestamp_ms"), idleClockReset: constant(false),
        restoredSites: arr(siteDomain, { min: 1, max: 1_000, unique: true }),
      }),
      obj({ outcome: constant("login_required"), reason: enumOf([
        "no_retained_session", "retained_store_unavailable", "idle_expired", "server_revoked", "all_sites_removed",
      ]) }),
      obj({ outcome: constant("refused"), reason: enumOf(["tombstoned", "erase_pending_offline"]) }),
    ),
  }),
  browser_cookie_site_filter_case: obj({
    cookieDomain, verifiedSites: verifiedSitesSchema, allowed: bool,
  }),
  browser_site_validation_case: obj({ site: str(3, 253), valid: bool }),
  browser_import_sites_case: obj({
    bundle: ref("browser_import_bundle"), envelope: ref("browser_import_envelope"), admission: ref("browser_import_admission"),
    expect: oneOf(
      obj({ outcome: constant("accepted"), reason: constant("sites_digest_verified"), verifiedSites: verifiedSitesSchema }),
      obj({ outcome: constant("refused"), reason: constant("sites_digest_mismatch") }),
    ),
  }),
  browser_cookie_load_case: obj({
    bundle: ref("browser_import_bundle"), verifiedSites: verifiedSitesSchema,
    currentRemovedSites: arr(obj({ site: siteDomain, removedAt: ref("timestamp_ms") }), { max: 1_000, unique: true }),
    admittedAt: ref("timestamp_ms"),
    expect: oneOf(
      obj({ outcome: constant("loaded"), reason: constant("verified_current_sites"), cookies: arr(ref("browser_cookie"), { max: MAX_COOKIES }) }),
      obj({ outcome: constant("revoked"), reason: constant("site_removed_during_load"), removedSites: arr(siteDomain, { min: 1, max: 1_000, unique: true }) }),
    ),
  }),
  browser_recipient_key_case: obj({
    request: ref("browser_import_recipient_key_read"), record: ref("browser_import_recipient_key"),
    trusted: obj({
      authenticatedOwnerUserId: nullable(ref("user_id")), ownerUserId: ref("user_id"), computerId: ref("uuid"), attachmentEpoch: ref("epoch"),
      pinnedControllerKeyIds: arr(ref("key_id"), { min: 1, max: 8, unique: true }),
      verifiedSignature: obj({ valid: bool, signerKeyId: ref("key_id") }),
    }),
    expect: oneOf(
      obj({ outcome: constant("accepted"), reason: constant("owner_authenticated_controller_key"), hpkeKeyId: ref("key_id"), hpkePublicKey: ref("key_id") }),
      obj({ outcome: constant("refused"), reason: enumOf(["owner_unauthenticated", "wrong_owner", "wrong_computer", "stale_attachment_epoch", "unpinned_controller_key", "forged_controller_signature", "hpke_key_id_mismatch"]) }),
    ),
  }),
  browser_erase_acknowledgement_case: obj({
    acknowledgement: ref("browser_erase_acknowledgement"),
    trusted: obj({
      erasureId: ref("uuid"), eraseEpoch: ref("epoch"),
      pendingAcknowledgements: arr(ref("uuid"), { min: 1, max: 128, unique: true }),
      pendingScopes: arr(enumOf(eraseScopes), { min: 1, max: 6, unique: true }),
      ackSequenceFloors: acknowledgementFloorsSchema, verifiedSignature: verifiedDeviceSignatureSchema,
    }),
    expect: oneOf(
      obj({ outcome: constant("accepted"), remainingScopes: arr(enumOf(eraseScopes), { max: 6, unique: true }), deviceStillPending: bool, nextAckSequenceFloor: ref("sequence") }),
      obj({ outcome: constant("refused"), reason: enumOf(["wrong_erasure", "wrong_erase_epoch", "device_not_pending", "ack_sequence_replay", "forged_acknowledgement", "revoked_signer", "unknown_signer", "scope_not_pending"]) }),
    ),
  }),
  browser_removal_acknowledgement_case: obj({
    acknowledgement: ref("browser_session_removal_acknowledgement"),
    trusted: obj({
      removalId: ref("uuid"), scope: removalScopeSchema,
      pendingAcknowledgements: arr(ref("uuid"), { min: 1, max: 128, unique: true }),
      ackSequenceFloors: acknowledgementFloorsSchema, verifiedSignature: verifiedDeviceSignatureSchema,
    }),
    expect: oneOf(
      obj({ outcome: constant("accepted"), state: enumOf(["pending_offline", "complete"]), remainingAcknowledgements: arr(ref("uuid"), { max: 128, unique: true }), nextAckSequenceFloor: ref("sequence") }),
      obj({ outcome: constant("refused"), reason: enumOf(["wrong_removal", "device_not_pending", "ack_sequence_replay", "forged_acknowledgement", "revoked_signer", "unknown_signer", "scope_mismatch"]) }),
    ),
  }),
  browser_import_known_answer: obj({
    inputs: obj({
      authenticatedData: ref("browser_import_aad"), admission: ref("browser_import_admission"),
      siteSelections: arr(ref("browser_import_site_selection"), { min: 1, max: 1_000, unique: true }),
      hpkePublicKey: ref("key_id"), ciphertextDigest: ref("sha256_hex"),
      bundle: ref("browser_import_bundle"), encryptedSites: obj({ sites: arr(siteDomain, { min: 1, max: 1_000, unique: true }) }),
    }),
    outputs: obj({
      aadJcsUtf8Base64url: b64u, signatureInputBase64url: b64u, admissionDigest: ref("sha256_hex"),
      sitesDigest: ref("b64u_sha256"), hpkeKeyId: ref("key_id"),
      bundleJcsUtf8Base64url: b64u, encryptedSitesJcsUtf8Base64url: b64u,
    }),
  }),
};

const MESSAGES = {
  "browser.import.bundle": { direction: "browser_import_plaintext", schema: ref("browser_import_bundle") },
  "browser.import.envelope": { direction: "browser_import_transfer", schema: ref("browser_import_envelope") },
  "browser.import.admission": { direction: "browser_import_audit", schema: ref("browser_import_admission") },
  "browser.import.load-receipt": { direction: "browser_import_receipt", schema: ref("browser_import_load_receipt") },
  "browser.import.audit": { direction: "browser_import_audit", schema: ref("browser_import_audit") },
  "browser.import.recipient-key": { direction: "platform_internal", schema: ref("browser_import_recipient_key") },
  "browser.import.recipient-key.read": { direction: "owner_to_controller", schema: ref("browser_import_recipient_key_read") },
  "browser.restore.record": { direction: "platform_internal", schema: ref("browser_restore_record_2_1") },
  "browser.session.removal.request": { direction: "platform_internal", schema: ref("browser_session_removal_request") },
  "browser.session.removal.receipt": { direction: "browser_import_receipt", schema: ref("browser_session_removal_receipt") },
  "browser.session.removal.acknowledgement": { direction: "browser_import_receipt", schema: ref("browser_session_removal_acknowledgement") },
  "browser.erase.request": { direction: "platform_internal", schema: ref("browser_erase_request") },
  "browser.erase.receipt": { direction: "browser_import_receipt", schema: ref("browser_erase_receipt") },
  "browser.erase.tombstone": { direction: "browser_import_audit", schema: ref("browser_erase_tombstone") },
  "browser.erase.acknowledgement": { direction: "browser_import_receipt", schema: ref("browser_erase_acknowledgement") },
  "storage.erase.completion": { direction: "platform_internal", schema: ref("browser_storage_erase_completion") },
  "case.browser_import_admission": { direction: "conformance", schema: ref("browser_import_admission_case") },
  "case.browser_restore_admission": { direction: "conformance", schema: ref("browser_restore_admission_case") },
  "case.browser_cookie_site_filter": { direction: "conformance", schema: ref("browser_cookie_site_filter_case") },
  "case.browser_site_validation": { direction: "conformance", schema: ref("browser_site_validation_case") },
  "case.browser_import_sites": { direction: "conformance", schema: ref("browser_import_sites_case") },
  "case.browser_cookie_load": { direction: "conformance", schema: ref("browser_cookie_load_case") },
  "case.browser_recipient_key": { direction: "conformance", schema: ref("browser_recipient_key_case") },
  "case.browser_erase_acknowledgement": { direction: "conformance", schema: ref("browser_erase_acknowledgement_case") },
  "case.browser_removal_acknowledgement": { direction: "conformance", schema: ref("browser_removal_acknowledgement_case") },
  "browser.import.known-answer": { direction: "conformance", schema: ref("browser_import_known_answer") },
};

const inv = (id, message, op, left, right, extra = {}) => ({ id, message, op, left, right, required: true, ...extra });
const INVARIANTS = [
  inv("browser_import.envelope_positive_window", "browser.import.envelope", "le", "authenticatedData.createdAt", ["authenticatedData.expiresAt"], { offset: -1 }),
  inv("browser_import.envelope_bounded_window", "browser.import.envelope", "le", "authenticatedData.expiresAt", ["authenticatedData.createdAt"], { offset: IMPORT_TTL_MS }),
  inv("browser_import.recipient_computer_bound", "browser.import.envelope", "same", "recipient.computerId", "authenticatedData.computerId"),
  inv("browser_import.recipient_epoch_bound", "browser.import.envelope", "same", "recipient.attachmentEpoch", "authenticatedData.attachmentEpoch"),
  inv("browser_import.approved_by_owner", "browser.import.admission", "same", "approvedBy", "ownerUserId"),
  inv("browser_import.consent_positive_window", "browser.import.admission", "le", "approvedAt", ["expiresAt"], { offset: -1 }),
  inv("browser_import.audit_skip_count_bounded", "browser.import.audit", "le", "skippedSiteCount", ["siteCount"]),
  inv("browser_restore.within_idle_window", "browser.restore.record", "le", "retainedSession.restoredAt", ["retainedSession.lastUsedAt"], { offset: RETAINED_IDLE_MS - 1, when: { path: "browserSessionsOnRestore", equals: "restored" } }),
  inv("browser_restore.not_before_last_use", "browser.restore.record", "le", "retainedSession.lastUsedAt", ["retainedSession.restoredAt"], { when: { path: "browserSessionsOnRestore", equals: "restored" } }),
  inv("browser_restore.idle_clock_preserved", "browser.restore.record", "same", "retainedSession.idleClockLastUsedAt", "retainedSession.lastUsedAt", { when: { path: "browserSessionsOnRestore", equals: "restored" } }),
  inv("browser_erase.acknowledging_device_signs", "browser.erase.acknowledgement", "same", "meta.deviceServiceId", "deviceId"),
  inv("browser_removal.acknowledging_device_signs", "browser.session.removal.acknowledgement", "same", "meta.deviceServiceId", "deviceId"),
  inv("browser_erase.storage_request_bound", "storage.erase.completion", "same", "browserEraseReceipt.storageEraseRequestId", "storageReceipt.requestId"),
  inv("browser_erase.storage_owner_bound", "storage.erase.completion", "same", "browserEraseReceipt.ownerUserId", "storageReceipt.binding.ownerUserId"),
  inv("browser_erase.storage_scope_bound", "storage.erase.completion", "same", "browserEraseReceipt.scope", "storageReceipt.scope"),
];

const MACHINES = {
  browser_import_transfer: {
    states: ["consented", "sealed", "delivered", "loading", "loaded", "refused", "expired", "revoked", "erased"],
    initial: ["consented"], terminal: ["loaded", "refused", "expired", "revoked", "erased"],
    transitions: [
      ["consented", "sealed", "hpke_sealed"], ["consented", "refused", "consent_withdrawn"],
      ["sealed", "delivered", "recipient_authenticated"], ["sealed", "expired", "ttl_elapsed"],
      ["sealed", "revoked", "consent_or_removal_revoked"], ["sealed", "erased", "erase_committed"],
      ["delivered", "loading", "current_epoch_admitted"],
      ["delivered", "refused", "admission_refused"], ["delivered", "expired", "ttl_elapsed"],
      ["delivered", "revoked", "consent_or_removal_revoked"], ["delivered", "erased", "erase_committed"],
      ["loading", "loaded", "counts_receipted"],
      ["loading", "refused", "load_failed"], ["loading", "revoked", "site_removed_during_load"],
      ["loading", "erased", "erase_committed"],
    ],
  },
  browser_restore: {
    states: ["retained", "assessing", "restored", "login_required", "erased"],
    initial: ["retained", "erased"], terminal: ["restored", "login_required", "erased"],
    transitions: [
      ["retained", "assessing", "restore_requested"],
      ["assessing", "restored", "current_and_recoverable"],
      ["assessing", "login_required", "expired_revoked_or_missing"],
      ["retained", "erased", "erase_committed"],
    ],
  },
  browser_session_removal: {
    states: ["requested", "removing", "pending_offline", "complete", "failed"],
    initial: ["requested"], terminal: ["complete", "failed"],
    transitions: [
      ["requested", "removing", "removal_tombstone_committed"], ["removing", "complete", "all_targets_removed"],
      ["removing", "pending_offline", "offline_device"], ["removing", "failed", "removal_failed"],
      ["pending_offline", "complete", "offline_acknowledged"],
    ],
  },
  browser_erase: {
    states: ["requested", "sweeping", "pending_offline", "complete"],
    initial: ["requested"], terminal: ["complete"],
    transitions: [
      ["requested", "sweeping", "tombstone_committed"], ["sweeping", "pending_offline", "offline_device"],
      ["sweeping", "complete", "all_copies_erased"],
      ["pending_offline", "complete", "remaining_acknowledged"],
    ],
  },
};

const sha256Hex = (value) => createHash("sha256").update(value).digest("hex");
const sha256Base64url = (value) => createHash("sha256").update(value).digest("base64url");
const source = { browser: "chrome", profileOrdinal: 1 };
const standard = { domain: "github.com", category: "standard", disposition: "included", ownerOverride: false };
const google = { domain: "google.com", category: "standard", disposition: "included", ownerOverride: false };
const skippedBank = { domain: "bank.example", category: "banking", disposition: "skipped_default", ownerOverride: false };
const overrideWallet = { domain: "wallet.example", category: "wallet", disposition: "included_owner_override", ownerOverride: true };
const selectedAgents = [{ agentPrincipal: agent, profileIsolation: "separate" }];
const siteSelections = [standard, google, skippedBank, overrideWallet];
const sitesDigestInput = (selections) => selections
  .map(({ domain: site, disposition: decision }) => ({ site, decision }))
  .sort((left, right) => left.site < right.site ? -1 : left.site > right.site ? 1 : 0);
const sitesDigest = sha256Base64url(canonicalJson(sitesDigestInput(siteSelections)));
const hpkePublicKey = "D".repeat(43);
const hpkeKeyId = sha256Base64url(Buffer.from(hpkePublicKey, "base64url"));
const admission = {
  importId, ownerUserId: owner, approvedBy: owner, approvedAt: T.now - 1_000, source,
  sitesDigest, siteCount: siteSelections.length, skippedSiteCount: 1, selectedAgents,
  recipientBasis: "primary_default", recipient: { computerId: computer, attachmentEpoch: 7 },
  expiresAt: T.now + IMPORT_TTL_MS, consent: "explicit_owner_approval",
};
const ciphertext = "B".repeat(86);
const ciphertextDigest = sha256Hex(Buffer.from(ciphertext, "base64url"));
const makeEnvelope = (admissionValue = admission, aadOverrides = {}) => ({
  authenticatedData: {
    ownerUserId: admissionValue.ownerUserId, selectedAgents: admissionValue.selectedAgents,
    recipientBasis: admissionValue.recipientBasis, computerId: admissionValue.recipient.computerId,
    attachmentEpoch: admissionValue.recipient.attachmentEpoch, sitesDigest: admissionValue.sitesDigest,
    siteCount: admissionValue.siteCount, importId: admissionValue.importId, expiresAt: admissionValue.expiresAt,
    createdAt: T.now, hpkeKeyId, contentType: "playwright_storage_state_cookies_only",
    plaintextEncoding: "RFC8785_JCS_UTF8",
    ...aadOverrides,
  },
  admissionDigest: sha256Hex(canonicalJson(admissionValue)), ciphertextDigest,
  recipient: { computerId: computer, attachmentEpoch: 7 },
  signer: { deviceServiceId: otherComputer, approvalKeyId: T.keyId },
  signatureAlgorithm: "ECDSA_P256_SHA256_P1363", signature: T.signature,
  hpke: {
    mode: "base", info: HPKE_INFO, aadEncoding: "RFC8785_JCS_UTF8",
    kem: "DHKEM_X25519_HKDF_SHA256", kdf: "HKDF_SHA256", aead: "AES_256_GCM",
    encapsulatedKey: "A".repeat(43), ciphertext,
  },
  relayAccess: "ciphertext_only",
});
const envelope = makeEnvelope();
const counts = { siteCount: 3, cookieCount: 4, originCount: 0 };
const binding = { ownerUserId: owner, agentPrincipal: agent, computerId: computer };
const restored = {
  binding, sourceSnapshotId: T.sessionId, restoredGeneration: 12,
  browserSessionsOnRestore: "restored", freshBrowserSignInRequired: false,
  retainedSession: {
    lastUsedAt: T.now - 1_000, idleExpiresAt: T.now - 1_000 + RETAINED_IDLE_MS,
    restoredAt: T.now, idleClockLastUsedAt: T.now - 1_000,
    idleClockReset: false, revocationState: "not_revoked", restoredSiteCount: 2, removedSiteCount: 1,
  },
};
const verifiedSignature = {
  valid: true, signerState: "active", ownerUserId: owner, deviceServiceId: otherComputer, approvalKeyId: T.keyId,
};
const trusted = {
  ownerUserId: owner, allowedAgents: [agent], primaryAgentPrincipal: agent, computerId: computer,
  authenticatedAttachmentEpoch: 7, currentAttachmentEpoch: 7, now: T.now, admittedAt: T.now,
  importIdSeen: false, eraseState: "none", removedAfter: null, consentRevoked: false,
  verifiedSignature,
};
const importCase = (overrides = {}, admissionValue = admission, envelopeValue = envelope) => ({
  envelope: envelopeValue, admission: admissionValue, trusted: { ...trusted, ...overrides },
});
const restoreCase = (overrides, expect) => ({
  input: {
    now: T.now, eraseState: "none", retainedSessionPresent: true, recoveryAvailable: true,
    lastUsedAt: T.now - 1_000, serverRevoked: false,
    retainedSites: ["github.com", "google.com"], removedSites: [], ...overrides,
  },
  expect,
});
const deviceMeta = (deviceServiceId = otherComputer) => ({
  deviceServiceId, signer: "device_identity", signerKeyId: T.keyId, sequence: 4,
  issuedAt: T.now - 1_000, expiresAt: T.now + 15_000, nonce: T.nonce, signature: T.signature,
});
const verifiedDeviceSignature = {
  valid: true, signerState: "active", deviceServiceId: otherComputer, signerKeyId: T.keyId,
};
const verifiedSites = {
  sitesDigest, siteCount: 4, skippedSiteCount: 1,
  includedSites: ["github.com", "google.com", "wallet.example"], skippedSites: ["bank.example"],
};
const recipientKeyRead = {
  meta: meta({ signer: "owner_client" }), ownerUserId: owner, computerId: computer, attachmentEpoch: 7,
};
const recipientKeyRecord = {
  meta: meta(), binding, attachmentEpoch: 7, hpkeKeyId, hpkePublicKey,
  kem: "DHKEM_X25519_HKDF_SHA256", publishedAt: T.now, pinning: "computer_attachment_epoch",
};
const steps = (outcome = "erased") => eraseScopes.map((scope) => ({
  scope, outcome, completedAt: outcome === "erased" ? T.now : null,
}));
const browserEraseComplete = {
  erasureId, storageEraseRequestId: T.requestId, ownerUserId: owner, eraseEpoch: 3,
  scope: "agent_deletion", outcome: "complete", steps: steps(), pendingAcknowledgements: [],
  tombstoneCommitted: true,
};
const storageReceipt = {
  requestId: T.requestId, commandId: T.commandId, binding, scope: "agent_deletion", outcome: "erased",
  steps: ["per_agent_disk", "all_sealed_checkpoint_generations", "all_snapshots", "package_layers", "retained_browser_session_store"]
    .map((scope) => ({ scope, outcome: "erased", erasedAt: T.now })),
};
const cookie = (overrides = {}) => ({
  name: "session", value: "opaque-cookie", domain: "github.com", path: "/",
  expires: Math.floor(T.now / 1_000), httpOnly: true, secure: true, sameSite: "Lax", ...overrides,
});
const bundle = (cookies) => ({ siteSelections, cookies, origins: [] });
const eraseAcknowledgement = {
  meta: deviceMeta(), erasureId, deviceId: otherComputer, eraseEpoch: 3, acknowledgedAt: T.now,
  erasedScopes: ["mac_scratch"], valuesRecorded: false,
};
const knownAnswerBundle = bundle([cookie({ domain: ".github.com" })]);
const knownAnswerEncryptedSites = { sites: ["github.com", "google.com"] };
const knownAnswerAadBytes = Buffer.from(canonicalJson(envelope.authenticatedData), "utf8");
const knownAnswerSignatureBytes = Buffer.concat([
  Buffer.from(`${HPKE_INFO}\0`, "utf8"), knownAnswerAadBytes, Buffer.from([0]),
  Buffer.from(envelope.admissionDigest, "hex"), Buffer.from(envelope.ciphertextDigest, "hex"),
]);
const knownAnswer = {
  inputs: {
    authenticatedData: envelope.authenticatedData, admission, siteSelections, hpkePublicKey,
    ciphertextDigest: envelope.ciphertextDigest, bundle: knownAnswerBundle, encryptedSites: knownAnswerEncryptedSites,
  },
  outputs: {
    aadJcsUtf8Base64url: knownAnswerAadBytes.toString("base64url"),
    signatureInputBase64url: knownAnswerSignatureBytes.toString("base64url"),
    admissionDigest: envelope.admissionDigest, sitesDigest, hpkeKeyId,
    bundleJcsUtf8Base64url: Buffer.from(canonicalJson(knownAnswerBundle), "utf8").toString("base64url"),
    encryptedSitesJcsUtf8Base64url: Buffer.from(canonicalJson(knownAnswerEncryptedSites), "utf8").toString("base64url"),
  },
};

function addedFixtures() {
  return {
    "fixtures/browser.import.bundle.json": fixture("browser.import.bundle", bundle([
      cookie({ domain: ".github.com" }), cookie({ domain: ".google.com", expires: -1 }),
      cookie({ name: "host-session", domain: "github.com" }),
      cookie({ name: "__Host-session", domain: "github.com", path: "/", secure: true }),
    ])),
    "fixtures/browser.import.bundle-leading-dot-github.json": fixture("browser.import.bundle", bundle([cookie({ domain: ".github.com" })])),
    "fixtures/browser.import.bundle-leading-dot-google.json": fixture("browser.import.bundle", bundle([cookie({ domain: ".google.com" })])),
    "fixtures/browser.import.bundle-host-only.json": fixture("browser.import.bundle", bundle([cookie({ domain: "github.com" })])),
    "fixtures/browser.import.bundle-host-prefix.json": fixture("browser.import.bundle", bundle([cookie({ name: "__Host-session", domain: "github.com", path: "/", secure: true })])),
    "fixtures/reject-browser.import.bundle-bank-declared-included.json": fixture("browser.import.bundle", {
      siteSelections: [{ domain: "bank.com", category: "banking", disposition: "included", ownerOverride: false }],
      cookies: [], origins: [],
    }, "reject", "variant"),
    "fixtures/reject-browser.import.bundle-password.json": fixture("browser.import.bundle", { ...bundle([]), password: "never" }, "reject", "forbidden_field"),
    "fixtures/reject-browser.import.bundle-history.json": fixture("browser.import.bundle", { ...bundle([]), history: [] }, "reject", "unknown_field"),
    "fixtures/reject-browser.import.bundle-localhost.json": fixture("browser.import.bundle", bundle([cookie({ domain: "localhost" })]), "reject", "pattern"),
    "fixtures/reject-browser.import.bundle-ip.json": fixture("browser.import.bundle", bundle([cookie({ domain: "127.0.0.1" })]), "reject", "pattern"),
    "fixtures/reject-browser.import.bundle-origins.json": fixture("browser.import.bundle", { ...bundle([]), origins: [{ origin: "https://github.com", localStorage: [] }] }, "reject", "bound"),
    "fixtures/reject-browser.import.bundle-cookie-value-too-large.json": fixture("browser.import.bundle", bundle([cookie({ value: "x".repeat(MAX_COOKIE_VALUE_BYTES + 1) })]), "reject", "bound"),
    "fixtures/browser.import.envelope.json": fixture("browser.import.envelope", envelope),
    "fixtures/reject-browser.import.envelope-plaintext.json": fixture("browser.import.envelope", { ...envelope, bundle: bundle([]) }, "reject", "unknown_field"),
    "fixtures/reject-browser.import.envelope-zero-window.json": fixture("browser.import.envelope", { ...envelope, authenticatedData: { ...envelope.authenticatedData, expiresAt: T.now } }, "reject", "invariant"),
    "fixtures/reject-browser.import.envelope-long-window.json": fixture("browser.import.envelope", { ...envelope, authenticatedData: { ...envelope.authenticatedData, expiresAt: T.now + IMPORT_TTL_MS + 1 } }, "reject", "invariant"),
    "fixtures/reject-browser.import.envelope-wrong-recipient.json": fixture("browser.import.envelope", { ...envelope, recipient: { ...envelope.recipient, computerId: otherComputer } }, "reject", "invariant"),
    "fixtures/reject-browser.import.envelope-wrong-recipient-epoch.json": fixture("browser.import.envelope", { ...envelope, recipient: { ...envelope.recipient, attachmentEpoch: 8 } }, "reject", "invariant"),
    "fixtures/browser.import.admission.json": fixture("browser.import.admission", admission),
    "fixtures/browser.import.admission-default-skip.json": fixture("browser.import.admission", admission),
    "fixtures/browser.import.admission-owner-override.json": fixture("browser.import.admission", { ...admission, skippedSiteCount: 0 }),
    "fixtures/reject-browser.import.admission-non-owner.json": fixture("browser.import.admission", { ...admission, approvedBy: "@other:atum.example" }, "reject", "invariant"),
    "fixtures/reject-browser.import.admission-expired-consent.json": fixture("browser.import.admission", { ...admission, expiresAt: admission.approvedAt }, "reject", "invariant"),
    "fixtures/browser.import.load-receipt.json": fixture("browser.import.load-receipt", { importId, binding, attachmentEpoch: 7, outcome: "loaded", counts, loadedAt: T.now, valuesRecorded: false }),
    "fixtures/reject-browser.import.load-receipt-values.json": fixture("browser.import.load-receipt", { importId, binding, attachmentEpoch: 7, outcome: "loaded", counts, loadedAt: T.now, valuesRecorded: false, cookieValues: ["opaque-cookie"] }, "reject", "forbidden_field"),
    "fixtures/browser.import.audit.json": fixture("browser.import.audit", { auditId: T.jobId, importId, ownerUserId: owner, event: "loaded", source, sitesDigest, siteCount: 4, skippedSiteCount: 1, selectedAgents, recipientBasis: "primary_default", computerId: computer, attachmentEpoch: 7, counts, decision: "accepted", recordedAt: T.now, valuesRecorded: false }),
    "fixtures/reject-browser.import.audit-value.json": fixture("browser.import.audit", { auditId: T.jobId, importId, ownerUserId: owner, event: "loaded", source, sitesDigest, siteCount: 4, skippedSiteCount: 1, selectedAgents, recipientBasis: "primary_default", computerId: computer, attachmentEpoch: 7, counts, decision: "accepted", recordedAt: T.now, valuesRecorded: false, value: "opaque-cookie" }, "reject", "forbidden_field"),
    "fixtures/reject-browser.import.audit-domains.json": fixture("browser.import.audit", { auditId: T.jobId, importId, ownerUserId: owner, event: "loaded", source, sitesDigest, siteCount: 4, skippedSiteCount: 1, skippedDomains: ["bank.example"], selectedAgents, recipientBasis: "primary_default", computerId: computer, attachmentEpoch: 7, counts, decision: "accepted", recordedAt: T.now, valuesRecorded: false }, "reject", "forbidden_field"),
    "fixtures/reject-browser.import.audit-decision.json": fixture("browser.import.audit", { auditId: T.jobId, importId, ownerUserId: owner, event: "loaded", source, sitesDigest, siteCount: 4, skippedSiteCount: 1, selectedAgents, recipientBasis: "primary_default", computerId: computer, attachmentEpoch: 7, counts, decision: "free-form", recordedAt: T.now, valuesRecorded: false }, "reject", "enum"),
    "fixtures/reject-browser.import.audit-skip-count.json": fixture("browser.import.audit", { auditId: T.jobId, importId, ownerUserId: owner, event: "loaded", source, sitesDigest, siteCount: 4, skippedSiteCount: 5, selectedAgents, recipientBasis: "primary_default", computerId: computer, attachmentEpoch: 7, counts, decision: "accepted", recordedAt: T.now, valuesRecorded: false }, "reject", "invariant"),
    "fixtures/reject-browser.import.audit-profile-name.json": fixture("browser.import.audit", { auditId: T.jobId, importId, ownerUserId: owner, event: "loaded", source: { ...source, profileName: "Default" }, sitesDigest, siteCount: 4, skippedSiteCount: 1, selectedAgents, recipientBasis: "primary_default", computerId: computer, attachmentEpoch: 7, counts, decision: "accepted", recordedAt: T.now, valuesRecorded: false }, "reject", "unknown_field"),
    "fixtures/browser.import.recipient-key.json": fixture("browser.import.recipient-key", recipientKeyRecord),
    "fixtures/browser.import.recipient-key.read.json": fixture("browser.import.recipient-key.read", recipientKeyRead),
    "fixtures/browser.restore.record-restored.json": fixture("browser.restore.record", restored),
    "fixtures/browser.restore.record-expired.json": fixture("browser.restore.record", { binding, sourceSnapshotId: T.sessionId, restoredGeneration: 12, browserSessionsOnRestore: "login_required", freshBrowserSignInRequired: true, reason: "idle_expired", retainedSessionLastUsedAt: T.now - RETAINED_IDLE_MS, idleClockReset: false }),
    "fixtures/browser.restore.record-revoked.json": fixture("browser.restore.record", { binding, sourceSnapshotId: T.sessionId, restoredGeneration: 12, browserSessionsOnRestore: "login_required", freshBrowserSignInRequired: true, reason: "server_revoked", retainedSessionLastUsedAt: T.now - 1_000, idleClockReset: false }),
    "fixtures/reject-browser.restore.record-reset-clock.json": fixture("browser.restore.record", { ...restored, retainedSession: { ...restored.retainedSession, idleClockReset: true } }, "reject", "variant"),
    "fixtures/reject-browser.restore.record-expired-as-restored.json": fixture("browser.restore.record", { ...restored, retainedSession: { ...restored.retainedSession, lastUsedAt: T.now - RETAINED_IDLE_MS, idleExpiresAt: T.now, idleClockLastUsedAt: T.now - RETAINED_IDLE_MS } }, "reject", "invariant"),
    "fixtures/reject-browser.restore.record-idle-clock-changed.json": fixture("browser.restore.record", { ...restored, retainedSession: { ...restored.retainedSession, idleClockLastUsedAt: T.now } }, "reject", "invariant"),
    "fixtures/reject-browser.restore.record-before-last-use.json": fixture("browser.restore.record", { ...restored, retainedSession: { ...restored.retainedSession, restoredAt: T.now - 2_000 } }, "reject", "invariant"),
    "fixtures/reject-browser.restore.record-revoked-as-restored.json": fixture("browser.restore.record", { ...restored, retainedSession: { ...restored.retainedSession, revocationState: "server_revoked" } }, "reject", "variant"),
    "fixtures/browser.session.removal.request-sites.json": fixture("browser.session.removal.request", { meta: meta(), removalId, ownerUserId: owner, selectedAgents: [agent], expectedAttachmentEpoch: 7, scope: { kind: "sites", sitesDigest, siteCount: 1, encryptedSites: { hpkeKeyId, plaintextEncoding: "RFC8785_JCS_UTF8", ciphertext, ciphertextDigest } } }),
    "fixtures/browser.session.removal.request-all.json": fixture("browser.session.removal.request", { meta: meta(), removalId, ownerUserId: owner, selectedAgents: [agent], expectedAttachmentEpoch: 7, scope: { kind: "all" } }),
    "fixtures/reject-browser.session.removal.request-empty-sites.json": fixture("browser.session.removal.request", { meta: meta(), removalId, ownerUserId: owner, selectedAgents: [agent], expectedAttachmentEpoch: 7, scope: { kind: "sites", sitesDigest, siteCount: 0, encryptedSites: { hpkeKeyId, plaintextEncoding: "RFC8785_JCS_UTF8", ciphertext, ciphertextDigest } } }, "reject", "variant"),
    "fixtures/browser.session.removal.receipt.json": fixture("browser.session.removal.receipt", { removalId, ownerUserId: owner, outcome: "removed", counts, removedAt: T.now, pendingAcknowledgements: [], removalTombstoneCommitted: true, valuesRecorded: false }),
    "fixtures/browser.session.removal.receipt-pending.json": fixture("browser.session.removal.receipt", { removalId, ownerUserId: owner, outcome: "pending_offline", counts, removedAt: T.now, pendingAcknowledgements: [otherComputer], removalTombstoneCommitted: true, valuesRecorded: false }),
    "fixtures/reject-browser.session.removal.receipt-values.json": fixture("browser.session.removal.receipt", { removalId, ownerUserId: owner, outcome: "removed", counts, removedAt: T.now, pendingAcknowledgements: [], removalTombstoneCommitted: true, valuesRecorded: false, values: ["opaque-cookie"] }, "reject", "forbidden_field"),
    "fixtures/browser.session.removal.acknowledgement.json": fixture("browser.session.removal.acknowledgement", { meta: deviceMeta(), removalId, deviceId: otherComputer, acknowledgedAt: T.now, scope: { kind: "all" }, valuesRecorded: false }),
    "fixtures/reject-browser.session.removal.acknowledgement-wrong-signer.json": fixture("browser.session.removal.acknowledgement", { meta: deviceMeta(computer), removalId, deviceId: otherComputer, acknowledgedAt: T.now, scope: { kind: "all" }, valuesRecorded: false }, "reject", "invariant"),
    "fixtures/browser.erase.request.json": fixture("browser.erase.request", { meta: meta(), erasureId, storageEraseRequestId: T.requestId, ownerUserId: owner, eraseEpoch: 3, scope: "agent_deletion", selectedAgents: [agent] }),
    "fixtures/browser.erase.receipt-complete.json": fixture("browser.erase.receipt", browserEraseComplete),
    "fixtures/browser.erase.receipt-pending-offline.json": fixture("browser.erase.receipt", { ...browserEraseComplete, outcome: "pending_offline", steps: [...steps().slice(0, 5), { scope: "mac_scratch", outcome: "pending_offline", completedAt: null }], pendingAcknowledgements: [otherComputer] }),
    "fixtures/reject-browser.erase.receipt-pending-without-ack.json": fixture("browser.erase.receipt", { ...browserEraseComplete, outcome: "pending_offline", steps: steps("pending_offline"), pendingAcknowledgements: [] }, "reject", "variant"),
    "fixtures/reject-browser.erase.receipt-pending-without-work.json": fixture("browser.erase.receipt", { ...browserEraseComplete, outcome: "pending_offline", steps: steps(), pendingAcknowledgements: [otherComputer] }, "reject", "variant"),
    "fixtures/browser.erase.tombstone.json": fixture("browser.erase.tombstone", { erasureId, ownerUserId: owner, eraseEpoch: 3, selectedAgents: [agent], committedAt: T.now, state: "authoritative", resurrection: "forbidden" }),
    "fixtures/reject-browser.erase.tombstone-nonauthoritative.json": fixture("browser.erase.tombstone", { erasureId, ownerUserId: owner, eraseEpoch: 3, selectedAgents: [agent], committedAt: T.now, state: "advisory", resurrection: "forbidden" }, "reject", "const"),
    "fixtures/browser.erase.acknowledgement.json": fixture("browser.erase.acknowledgement", eraseAcknowledgement),
    "fixtures/reject-browser.erase.acknowledgement-values.json": fixture("browser.erase.acknowledgement", { ...eraseAcknowledgement, values: ["opaque-cookie"] }, "reject", "forbidden_field"),
    "fixtures/reject-browser.erase.acknowledgement-wrong-signer.json": fixture("browser.erase.acknowledgement", { ...eraseAcknowledgement, meta: deviceMeta(computer) }, "reject", "invariant"),
    "fixtures/storage.erase.completion.json": fixture("storage.erase.completion", { storageReceipt, browserEraseReceipt: browserEraseComplete }),
    "fixtures/reject-storage.erase.completion-missing-browser.json": fixture("storage.erase.completion", { storageReceipt }, "reject", "missing"),
    "fixtures/reject-storage.erase.completion-wrong-request.json": fixture("storage.erase.completion", { storageReceipt, browserEraseReceipt: { ...browserEraseComplete, storageEraseRequestId: otherComputer } }, "reject", "invariant"),
    "fixtures/reject-storage.erase.completion-wrong-owner.json": fixture("storage.erase.completion", { storageReceipt, browserEraseReceipt: { ...browserEraseComplete, ownerUserId: "@other:atum.example" } }, "reject", "invariant"),
    "fixtures/reject-storage.erase.completion-wrong-scope.json": fixture("storage.erase.completion", { storageReceipt, browserEraseReceipt: { ...browserEraseComplete, scope: "account_deletion" } }, "reject", "invariant"),
    "fixtures/browser.import-admission.accepted.json": fixture("case.browser_import_admission", { ...importCase(), expect: { outcome: "accepted", reason: "current_recipient" } }),
    "fixtures/browser.import-admission.replay-refused.json": fixture("case.browser_import_admission", { ...importCase({ importIdSeen: true }), expect: { outcome: "refused", reason: "replayed_import_id" } }),
    "fixtures/browser.import-admission.wrong-owner-refused.json": fixture("case.browser_import_admission", { ...importCase({ ownerUserId: "@other:atum.example" }), expect: { outcome: "refused", reason: "wrong_owner" } }),
    "fixtures/browser.import-admission.wrong-agent-refused.json": fixture("case.browser_import_admission", { ...importCase({ allowedAgents: [otherComputer], primaryAgentPrincipal: otherComputer }), expect: { outcome: "refused", reason: "wrong_agent" } }),
    "fixtures/browser.import-admission.wrong-recipient-epoch-refused.json": fixture("case.browser_import_admission", { ...importCase({ authenticatedAttachmentEpoch: 8 }), expect: { outcome: "refused", reason: "wrong_recipient_epoch" } }),
    "fixtures/browser.import-admission.stale-attachment-epoch-refused.json": fixture("case.browser_import_admission", { ...importCase({ currentAttachmentEpoch: 8 }), expect: { outcome: "refused", reason: "stale_attachment_epoch" } }),
    "fixtures/browser.import-admission.wrong-recipient-refused.json": fixture("case.browser_import_admission", { ...importCase({ computerId: otherComputer }), expect: { outcome: "refused", reason: "wrong_recipient" } }),
    "fixtures/browser.import-admission.expired-refused.json": fixture("case.browser_import_admission", { ...importCase({ now: T.now + IMPORT_TTL_MS }), expect: { outcome: "refused", reason: "expired" } }),
    "fixtures/browser.import-admission.tombstoned-refused.json": fixture("case.browser_import_admission", { ...importCase({ eraseState: "complete", importIdSeen: true }), expect: { outcome: "refused", reason: "tombstoned" } }),
    "fixtures/browser.import-admission.pending-offline-refused.json": fixture("case.browser_import_admission", { ...importCase({ eraseState: "pending_offline" }), expect: { outcome: "refused", reason: "erase_pending_offline" } }),
    "fixtures/browser.import-admission.forged-sender-refused.json": fixture("case.browser_import_admission", { ...importCase({ verifiedSignature: { ...verifiedSignature, valid: false } }), expect: { outcome: "refused", reason: "forged_sender" } }),
    "fixtures/browser.import-admission.foreign-owner-signer-refused.json": fixture("case.browser_import_admission", { ...importCase({ verifiedSignature: { ...verifiedSignature, ownerUserId: "@other:atum.example" } }), expect: { outcome: "refused", reason: "forged_sender" } }),
    "fixtures/browser.import-admission.admission-mismatch-refused.json": fixture("case.browser_import_admission", { ...importCase({}, { ...admission, siteCount: 3 }), expect: { outcome: "refused", reason: "admission_mismatch" } }),
    "fixtures/browser.import-admission.revoked-signer-refused.json": fixture("case.browser_import_admission", { ...importCase({ verifiedSignature: { ...verifiedSignature, signerState: "revoked" } }), expect: { outcome: "refused", reason: "revoked_signer" } }),
    "fixtures/browser.import-admission.unknown-signer-refused.json": fixture("case.browser_import_admission", { ...importCase({ verifiedSignature: { ...verifiedSignature, signerState: "unknown" } }), expect: { outcome: "refused", reason: "unknown_signer" } }),
    "fixtures/browser.import-admission.consent-revoked-refused.json": fixture("case.browser_import_admission", { ...importCase({ consentRevoked: true }), expect: { outcome: "refused", reason: "consent_revoked" } }),
    "fixtures/browser.import-admission.removed-after-seal-refused.json": fixture("case.browser_import_admission", { ...importCase({ removedAfter: T.now + 1 }), expect: { outcome: "refused", reason: "removed_after_seal" } }),
    "fixtures/browser.import-admission.mac-clock-fast-refused.json": (() => {
      const fastEnvelope = makeEnvelope(admission, { createdAt: T.now + 25_000 });
      return fixture("case.browser_import_admission", {
        ...importCase({ removedAfter: T.now + 1 }, admission, fastEnvelope),
        expect: { outcome: "refused", reason: "removed_after_seal" },
      });
    })(),
    "fixtures/browser.import-admission.fresh-consent-after-removal.json": fixture("case.browser_import_admission", {
      ...importCase({ removedAfter: T.now - 1 }), expect: { outcome: "accepted", reason: "current_recipient" },
    }),
    "fixtures/browser.import-admission.created-in-future-refused.json": (() => {
      const futureCreatedAt = T.now + FUTURE_SKEW_MS + 1;
      const futureAdmission = { ...admission, expiresAt: futureCreatedAt + IMPORT_TTL_MS };
      const futureEnvelope = makeEnvelope(futureAdmission, { createdAt: futureCreatedAt });
      return fixture("case.browser_import_admission", { ...importCase({}, futureAdmission, futureEnvelope), expect: { outcome: "refused", reason: "created_in_future" } });
    })(),
    "fixtures/browser.import-sites.verified.json": fixture("case.browser_import_sites", {
      bundle: bundle([cookie({ domain: ".github.com" })]), envelope, admission,
      expect: { outcome: "accepted", reason: "sites_digest_verified", verifiedSites },
    }),
    "fixtures/browser.import-sites.digest-mismatch.json": fixture("case.browser_import_sites", {
      bundle: {
        siteSelections: [{ ...standard, domain: "example.com" }, google, skippedBank, overrideWallet],
        cookies: [cookie({ domain: ".example.com" })], origins: [],
      },
      envelope, admission, expect: { outcome: "refused", reason: "sites_digest_mismatch" },
    }),
    "fixtures/browser.import-sites.site-count-mismatch.json": fixture("case.browser_import_sites", {
      bundle: bundle([]), envelope: makeEnvelope(admission, { siteCount: 3 }), admission,
      expect: { outcome: "refused", reason: "sites_digest_mismatch" },
    }),
    "fixtures/browser.import-sites.skipped-count-mismatch.json": fixture("case.browser_import_sites", {
      bundle: bundle([]), envelope, admission: { ...admission, skippedSiteCount: 0 },
      expect: { outcome: "refused", reason: "sites_digest_mismatch" },
    }),
    "fixtures/browser.import-site.co-uk-refused.json": fixture("case.browser_site_validation", { site: "co.uk", valid: false }),
    "fixtures/browser.import-site.google-valid.json": fixture("case.browser_site_validation", { site: "google.com", valid: true }),
    "fixtures/browser.import-cookie-load.current.json": fixture("case.browser_cookie_load", {
      bundle: bundle([cookie({ domain: ".github.com" }), cookie({ domain: ".bank.example" })]), verifiedSites,
      currentRemovedSites: [], admittedAt: T.now,
      expect: { outcome: "loaded", reason: "verified_current_sites", cookies: [cookie({ domain: ".github.com" })] },
    }),
    "fixtures/browser.import-cookie-load.removal-during-loading.json": fixture("case.browser_cookie_load", {
      bundle: bundle([cookie({ domain: ".github.com" })]), verifiedSites,
      currentRemovedSites: [{ site: "github.com", removedAt: T.now + 1 }], admittedAt: T.now,
      expect: { outcome: "revoked", reason: "site_removed_during_load", removedSites: ["github.com"] },
    }),
    "fixtures/browser.import-cookie-load.fresh-reimport.json": fixture("case.browser_cookie_load", {
      bundle: bundle([cookie({ domain: ".github.com" })]), verifiedSites,
      currentRemovedSites: [{ site: "github.com", removedAt: T.now - 1 }], admittedAt: T.now,
      expect: { outcome: "loaded", reason: "verified_current_sites", cookies: [cookie({ domain: ".github.com" })] },
    }),
    "fixtures/browser.import-recipient-key.accepted.json": fixture("case.browser_recipient_key", {
      request: recipientKeyRead, record: recipientKeyRecord,
      trusted: { authenticatedOwnerUserId: owner, ownerUserId: owner, computerId: computer, attachmentEpoch: 7, pinnedControllerKeyIds: [T.keyId], verifiedSignature: { valid: true, signerKeyId: T.keyId } },
      expect: { outcome: "accepted", reason: "owner_authenticated_controller_key", hpkeKeyId, hpkePublicKey },
    }),
    "fixtures/browser.import-recipient-key.unpinned-refused.json": fixture("case.browser_recipient_key", {
      request: recipientKeyRead, record: recipientKeyRecord,
      trusted: { authenticatedOwnerUserId: owner, ownerUserId: owner, computerId: computer, attachmentEpoch: 7, pinnedControllerKeyIds: [hpkeKeyId], verifiedSignature: { valid: true, signerKeyId: T.keyId } },
      expect: { outcome: "refused", reason: "unpinned_controller_key" },
    }),
    "fixtures/browser.import.known-answer.json": fixture("browser.import.known-answer", knownAnswer),
    "fixtures/browser.restore-admission.restored.json": fixture("case.browser_restore_admission", restoreCase({}, { outcome: "restored", reason: "retained_session_current", idleClockLastUsedAt: T.now - 1_000, idleClockReset: false, restoredSites: ["github.com", "google.com"] })),
    "fixtures/browser.restore-admission.server-revoked.json": fixture("case.browser_restore_admission", restoreCase({ serverRevoked: true }, { outcome: "login_required", reason: "server_revoked" })),
    "fixtures/browser.restore-admission.revoked-within-window.json": fixture("case.browser_restore_admission", restoreCase({ serverRevoked: true, lastUsedAt: T.now - 1 }, { outcome: "login_required", reason: "server_revoked" })),
    "fixtures/browser.restore-admission.idle-expired.json": fixture("case.browser_restore_admission", restoreCase({ lastUsedAt: T.now - RETAINED_IDLE_MS }, { outcome: "login_required", reason: "idle_expired" })),
    "fixtures/browser.restore-admission.unavailable.json": fixture("case.browser_restore_admission", restoreCase({ recoveryAvailable: false }, { outcome: "login_required", reason: "retained_store_unavailable" })),
    "fixtures/browser.restore-admission.after-tombstone-refused.json": fixture("case.browser_restore_admission", restoreCase({ eraseState: "complete", serverRevoked: true, lastUsedAt: T.now - RETAINED_IDLE_MS }, { outcome: "refused", reason: "tombstoned" })),
    "fixtures/browser.restore-admission.pending-offline-refused.json": fixture("case.browser_restore_admission", restoreCase({ eraseState: "pending_offline" }, { outcome: "refused", reason: "erase_pending_offline" })),
    "fixtures/browser.restore-admission.removed-site-filtered.json": fixture("case.browser_restore_admission", restoreCase({ removedSites: ["github.com"] }, { outcome: "restored", reason: "retained_session_current", idleClockLastUsedAt: T.now - 1_000, idleClockReset: false, restoredSites: ["google.com"] })),
    "fixtures/browser.cookie-site-filter.google.json": fixture("case.browser_cookie_site_filter", { cookieDomain: ".google.com", verifiedSites, allowed: true }),
    "fixtures/browser.cookie-site-filter.google-subdomain.json": fixture("case.browser_cookie_site_filter", { cookieDomain: ".mail.google.com", verifiedSites, allowed: true }),
    "fixtures/browser.cookie-site-filter.unselected.json": fixture("case.browser_cookie_site_filter", { cookieDomain: ".example.com", verifiedSites, allowed: false }),
    "fixtures/browser.cookie-site-filter.skipped.json": fixture("case.browser_cookie_site_filter", { cookieDomain: ".bank.example", verifiedSites, allowed: false }),
    "fixtures/browser.erase-acknowledgement.partial.json": fixture("case.browser_erase_acknowledgement", {
      acknowledgement: eraseAcknowledgement,
      trusted: { erasureId, eraseEpoch: 3, pendingAcknowledgements: [otherComputer], pendingScopes: ["mac_scratch", "pending_transfers"], ackSequenceFloors: [{ deviceId: otherComputer, sequence: 4 }], verifiedSignature: verifiedDeviceSignature },
      expect: { outcome: "accepted", remainingScopes: ["pending_transfers"], deviceStillPending: true, nextAckSequenceFloor: 5 },
    }),
    "fixtures/browser.erase-acknowledgement.device-not-pending.json": fixture("case.browser_erase_acknowledgement", {
      acknowledgement: eraseAcknowledgement,
      trusted: { erasureId, eraseEpoch: 3, pendingAcknowledgements: [computer], pendingScopes: ["mac_scratch"], ackSequenceFloors: [{ deviceId: computer, sequence: 1 }], verifiedSignature: verifiedDeviceSignature },
      expect: { outcome: "refused", reason: "device_not_pending" },
    }),
    "fixtures/browser.erase-acknowledgement.old-sequence-refused.json": fixture("case.browser_erase_acknowledgement", {
      acknowledgement: { ...eraseAcknowledgement, meta: { ...eraseAcknowledgement.meta, sequence: 3 } },
      trusted: { erasureId, eraseEpoch: 3, pendingAcknowledgements: [otherComputer], pendingScopes: ["mac_scratch"], ackSequenceFloors: [{ deviceId: otherComputer, sequence: 4 }], verifiedSignature: verifiedDeviceSignature },
      expect: { outcome: "refused", reason: "ack_sequence_replay" },
    }),
    "fixtures/browser.erase-acknowledgement.cross-erasure-replay-refused.json": fixture("case.browser_erase_acknowledgement", {
      acknowledgement: { ...eraseAcknowledgement, erasureId: T.migrationId },
      trusted: { erasureId, eraseEpoch: 3, pendingAcknowledgements: [otherComputer], pendingScopes: ["mac_scratch"], ackSequenceFloors: [{ deviceId: otherComputer, sequence: 4 }], verifiedSignature: verifiedDeviceSignature },
      expect: { outcome: "refused", reason: "wrong_erasure" },
    }),
    "fixtures/browser.removal-acknowledgement.complete.json": fixture("case.browser_removal_acknowledgement", {
      acknowledgement: { meta: deviceMeta(), removalId, deviceId: otherComputer, acknowledgedAt: T.now, scope: { kind: "sites", sitesDigest, siteCount: 1 }, valuesRecorded: false },
      trusted: { removalId, scope: { kind: "sites", sitesDigest, siteCount: 1 }, pendingAcknowledgements: [otherComputer], ackSequenceFloors: [{ deviceId: otherComputer, sequence: 4 }], verifiedSignature: verifiedDeviceSignature },
      expect: { outcome: "accepted", state: "complete", remainingAcknowledgements: [], nextAckSequenceFloor: 5 },
    }),
    "fixtures/browser.removal-acknowledgement.partial.json": fixture("case.browser_removal_acknowledgement", {
      acknowledgement: { meta: deviceMeta(), removalId, deviceId: otherComputer, acknowledgedAt: T.now, scope: { kind: "sites", sitesDigest, siteCount: 1 }, valuesRecorded: false },
      trusted: { removalId, scope: { kind: "sites", sitesDigest, siteCount: 1 }, pendingAcknowledgements: [otherComputer, T.diskId], ackSequenceFloors: [{ deviceId: otherComputer, sequence: 4 }, { deviceId: T.diskId, sequence: 2 }], verifiedSignature: verifiedDeviceSignature },
      expect: { outcome: "accepted", state: "pending_offline", remainingAcknowledgements: [T.diskId], nextAckSequenceFloor: 5 },
    }),
    "fixtures/browser.removal-acknowledgement.cross-removal-replay-refused.json": fixture("case.browser_removal_acknowledgement", {
      acknowledgement: { meta: deviceMeta(), removalId: T.migrationId, deviceId: otherComputer, acknowledgedAt: T.now, scope: { kind: "sites", sitesDigest, siteCount: 1 }, valuesRecorded: false },
      trusted: { removalId, scope: { kind: "sites", sitesDigest, siteCount: 1 }, pendingAcknowledgements: [otherComputer], ackSequenceFloors: [{ deviceId: otherComputer, sequence: 4 }], verifiedSignature: verifiedDeviceSignature },
      expect: { outcome: "refused", reason: "wrong_removal" },
    }),
    "fixtures/browser.removal-acknowledgement.wrong-sites-refused.json": fixture("case.browser_removal_acknowledgement", {
      acknowledgement: { meta: deviceMeta(), removalId, deviceId: otherComputer, acknowledgedAt: T.now, scope: { kind: "sites", sitesDigest: hpkeKeyId, siteCount: 1 }, valuesRecorded: false },
      trusted: { removalId, scope: { kind: "sites", sitesDigest, siteCount: 1 }, pendingAcknowledgements: [otherComputer], ackSequenceFloors: [{ deviceId: otherComputer, sequence: 4 }], verifiedSignature: verifiedDeviceSignature },
      expect: { outcome: "refused", reason: "scope_mismatch" },
    }),
    "fixtures/browser.import-transfer.sequence.json": machineFixture("browser_import_transfer", { steps: [{ from: "consented", to: "sealed", event: "hpke_sealed" }, { from: "sealed", to: "delivered", event: "recipient_authenticated" }, { from: "delivered", to: "loading", event: "current_epoch_admitted" }, { from: "loading", to: "loaded", event: "counts_receipted" }] }),
    "fixtures/browser.import-transfer.sealed-revoked.sequence.json": machineFixture("browser_import_transfer", { steps: [{ from: "consented", to: "sealed", event: "hpke_sealed" }, { from: "sealed", to: "revoked", event: "consent_or_removal_revoked" }] }),
    "fixtures/browser.import-transfer.delivered-revoked.sequence.json": machineFixture("browser_import_transfer", { steps: [{ from: "consented", to: "sealed", event: "hpke_sealed" }, { from: "sealed", to: "delivered", event: "recipient_authenticated" }, { from: "delivered", to: "revoked", event: "consent_or_removal_revoked" }] }),
    "fixtures/browser.import-transfer.loading-revoked.sequence.json": machineFixture("browser_import_transfer", { steps: [{ from: "consented", to: "sealed", event: "hpke_sealed" }, { from: "sealed", to: "delivered", event: "recipient_authenticated" }, { from: "delivered", to: "loading", event: "current_epoch_admitted" }, { from: "loading", to: "revoked", event: "site_removed_during_load" }] }),
    "fixtures/reject-browser.import-transfer-replay.sequence.json": machineFixture("browser_import_transfer", { steps: [{ from: "consented", to: "sealed", event: "hpke_sealed" }, { from: "sealed", to: "delivered", event: "recipient_authenticated" }, { from: "delivered", to: "loading", event: "current_epoch_admitted" }, { from: "loading", to: "loaded", event: "counts_receipted" }, { from: "loaded", to: "loading", event: "current_epoch_admitted" }] }, "reject", "transition"),
    "fixtures/browser.restore.sequence.json": machineFixture("browser_restore", { steps: [{ from: "retained", to: "assessing", event: "restore_requested" }, { from: "assessing", to: "restored", event: "current_and_recoverable" }] }),
    "fixtures/reject-browser.restore-tombstone.sequence.json": machineFixture("browser_restore", { steps: [{ from: "erased", to: "assessing", event: "restore_requested" }] }, "reject", "transition"),
    "fixtures/browser.session-removal.sequence.json": machineFixture("browser_session_removal", { steps: [{ from: "requested", to: "removing", event: "removal_tombstone_committed" }, { from: "removing", to: "pending_offline", event: "offline_device" }, { from: "pending_offline", to: "complete", event: "offline_acknowledged" }] }),
    "fixtures/reject-browser.session-removal-skip.sequence.json": machineFixture("browser_session_removal", { steps: [{ from: "requested", to: "complete", event: "all_targets_removed" }] }, "reject", "transition"),
    "fixtures/browser.erase.sequence.json": machineFixture("browser_erase", { steps: [{ from: "requested", to: "sweeping", event: "tombstone_committed" }, { from: "sweeping", to: "pending_offline", event: "offline_device" }, { from: "pending_offline", to: "complete", event: "remaining_acknowledged" }] }),
    "fixtures/reject-browser.erase-without-tombstone.sequence.json": machineFixture("browser_erase", { steps: [{ from: "requested", to: "sweeping", event: "admitted" }, { from: "sweeping", to: "complete", event: "all_copies_erased" }] }, "reject", "transition"),
    "fixtures/reject-browser.erase-resurrection.sequence.json": machineFixture("browser_erase", { steps: [{ from: "requested", to: "sweeping", event: "tombstone_committed" }, { from: "sweeping", to: "complete", event: "all_copies_erased" }, { from: "complete", to: "requested", event: "restore" }] }, "reject", "transition"),
  };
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

export function buildCloudExecution21({ base }) {
  const previous = base(BASE);
  const previousContract = previous.contract ?? JSON.parse(previous.files.get("contract.json").toString("utf8"));
  const { pack_files: _files, fixtures: _fixtures, version: _version, ...baseContract } = previousContract;
  const forbiddenSecrets = ["password", "passwords", "*password*", "passkey", "passkeys", "*passkey*", "otpSeed", "otpSeeds", "*otp*seed*", "recoveryCode", "recoveryCodes", "privateKey"];
  const forbiddenAudit = [...forbiddenSecrets, "value", "values", "cookieValue", "cookieValues", "localStorageValue", "localStorageValues", "ciphertext", "encapsulatedKey", "cookies", "localStorage", "sites", "siteSelections", "skippedDomains", "profileName", "profileIdSha256"];
  const contract = {
    ...baseContract,
    version: "2.1",
    base: {
      contract: "atum.cloud-execution/2", path: BASE, kind: "pack", sha256: previous.digest,
      rule: "additive browser-import, retained-session restore and erasure minor; every v2 fixture remains byte-identical",
    },
    row: "Encrypted owner-consented browser import, retained-session restore, per-site removal and tombstoned erase",
    architecture: {
      ...baseContract.architecture,
      deletion: "the 2.1 browser.erase step is mandatory before storage.erase.completion for agent/account deletion; its authoritative tombstone is committed before sweeping profiles, retained bundles, snapshots, backups, pending transfers and Mac scratch, and offline devices remain pending acknowledgement",
      restore: "the inherited v2 restore.record fixture is compatibility-only and retired for 2.1 producers; restore.record carries no 2.1 browser-session state, and browser.restore.record is the sole browser-session restore message",
    },
    browserImport: {
      payload: "HPKE base-mode encrypted Playwright storageState-shaped cookies-only bundle; origins is always empty; cookie values are opaque bytes and passwords, passkeys and OTP seeds are forbidden",
      limits: { cookies: MAX_COOKIES, cookieValueUtf8Bytes: MAX_COOKIE_VALUE_BYTES, ciphertextBytes: MAX_CIPHERTEXT_BYTES },
      authenticatedData: ["owner", "selected agents", "recipientBasis", "computer id", "attachment epoch", "sitesDigest", "siteCount", "import id", "expiry", "createdAt", "hpkeKeyId", "contentType", "plaintextEncoding"],
      aad: "UTF-8 of RFC 8785 JCS canonical JSON of authenticatedData, with no Unicode normalization",
      hpke: { mode: "base", infoUtf8: HPKE_INFO, purpose: "confidentiality; sender authentication is the separate approval-key signature" },
      ownerSignature: "device-service/3 P-256 Secure Enclave approval key with owner presence, ECDSA-SHA256 IEEE-P1363 over utf8('atum.browser-import/v1\\0') || aad || 0x00 || raw32(admissionDigest) || raw32(ciphertextDigest)",
      admissionDigest: "lowercase hex SHA-256 of UTF-8 RFC 8785 JCS canonical JSON of the complete browser.import.admission record",
      sitesDigest: "base64url SHA-256 of UTF-8 RFC 8785 JCS canonical JSON for [{site,decision}] sorted by site; after decryption the cloud recomputes it and refuses digest, siteCount or skippedSiteCount mismatch before filtering",
      ciphertextDigest: "lowercase hex SHA-256 of the decoded HPKE ciphertext bytes",
      relay: "ciphertext only applies to relays and the database; the trusted controller necessarily handles plaintext because it runs the computer",
      trustModel: "the controller is trusted and runs the computer; relays and the database are ciphertext-only",
      replay: "an importId is single-use",
      recipient: "the owner's Mac reads browser.import.recipient-key through an owner_client-authenticated request; the record is signed by an existing controller_keys key, checked against device-service enrollment pinned_controller_keys, pinned to exact computerId and attachmentEpoch, and hpkeKeyId is base64url(SHA-256(raw X25519 public key))",
      recipientBasis: "the no-choice default is primary_default and addresses exactly the primary agent; owner_shared is explicit owner sharing",
      consent: "explicit owner approval records browser kind, opaque profile ordinal, digest/count-only site selection and agents",
      privacy: "the platform sees sitesDigest, siteCount and skippedSiteCount only; the full registrable-domain selections are inside ciphertext",
      domains: "sites are Public Suffix List registrable domains (eTLD+1), enforced with pinned tldts 7.4.19 (MIT); public suffixes such as co.uk reject; the importer lowercases Chrome domains, skips localhost and IP literals, preserves a leading dot for domain cookies and uses no dot for host-only cookies",
      plaintextEncoding: "both the browser import bundle and selected-site encryptedSites plaintext are RFC 8785 JCS JSON encoded as UTF-8",
      postDecryptFilter: "the cookie loader derives included and skipped sites only from the digest/count-verified plaintext selection set; it drops every unselected or skipped cookie and rechecks the current {site,removedAt} set at load",
      defaultSkipCategories: ["banking", "wallet", "password_manager"],
      override: "explicit per-site owner override",
      revocation: "consent revocation or removal changes sealed, delivered or loading envelopes to revoked and refuses even an unseen importId; removal ordering uses server admission time, never sender createdAt",
      clock: "createdAt may be no more than 30 seconds in the future",
      receipt: "counts only", audit: "browser kind, opaque profile ordinal, site/skipped counts, sitesDigest, recipients, enum decisions and erase receipts; never site names or values",
    },
    retainedSessionRestore: {
      outcome: "restored only when current, not revoked, within 90 idle days and recoverable",
      message: "browser.restore.record only; restore.record is retired for 2.1 browser state",
      precedence: ["authoritative tombstone or pending-offline erase", "server revocation", "90-day idle expiry", "recovery availability", "removed-site filter", "restore"],
      idleClock: "restore preserves lastUsedAt, requires restoredAt >= lastUsedAt and never resets the 90-day idle clock",
      removal: "restore and snapshot recovery subtract the durable {site,removedAt} set before loading so a removed site cannot resurrect; a fresh signed consent admitted by the server after removedAt re-allows the site",
      login: "expired, server-revoked, missing or unavailable retained sessions require login; restore is not an unconditional fresh sign-in",
    },
    removalAndErase: {
      ownerRemoval: "selected-site removal uses digest/count plus a recipient-encrypted site list and a durable per-site tombstone, so the platform sees no domains; remove-all also revokes every pending sealed or delivered import envelope",
      eraseCopies: ["browser profiles", "retained bundles", "snapshots", "backups", "pending transfers", "Mac scratch"],
      tombstone: "authoritative against import or restore resurrection and committed on requested -> sweeping before any deletion work",
      offline: "pending_offline refuses import and restore; acknowledgements bind erasure/removal id, erase epoch or sitesDigest, verified device/key signer identity and a per-device sequence floor; removal completes only after every pending device acknowledges",
      storageErase: "storage.erase.completion requires a bound complete browser.erase receipt for agent_deletion and account_deletion",
    },
    compatibility: {
      retiredProducerFixtures: ["fixtures/restore.record.json"],
      restoreRecordRule: "the byte-carried v2 fixture remains an input-compatibility vector only; a 2.1 producer emits browser session state exclusively as browser.restore.record",
    },
    directions: {
      ...baseContract.directions,
      browser_import_plaintext: { forbidden_fields: forbiddenSecrets },
      browser_import_transfer: { forbidden_fields: forbiddenSecrets },
      browser_import_audit: { forbidden_fields: forbiddenAudit },
      browser_import_receipt: { forbidden_fields: forbiddenAudit },
    },
    signing: {
      ...baseContract.signing,
      signers: {
        ...baseContract.signing.signers,
        "browser.import.envelope": ["owner_device_approval_key"],
        "browser.import.recipient-key": ["platform_controller"],
        "browser.import.recipient-key.read": ["owner_client"],
        "browser.session.removal.request": ["platform_controller"],
        "browser.session.removal.acknowledgement": ["device_identity"],
        "browser.erase.request": ["platform_controller"],
        "browser.erase.acknowledgement": ["device_identity"],
      },
    },
    types: { ...baseContract.types, ...TYPES },
    messages: { ...baseContract.messages, ...MESSAGES },
    invariants: [...baseContract.invariants, ...INVARIANTS],
    state_machines: { ...baseContract.state_machines, ...MACHINES },
  };
  const body = [
    "This additive minor admits one explicit owner-approved browser import path, defaulting without a chooser to the primary agent. The desktop produces a cookies-only Playwright storageState-shaped bundle in memory. It lowercases Chrome domains, accepts a leading dot for domain cookies, keeps host-only domains dotless, and skips localhost and IP literals. Cookie values are opaque. Origins/localStorage are deferred and origins must be empty. The full Public Suffix List registrable-domain (eTLD+1) selection stays inside ciphertext; the platform sees only sitesDigest, siteCount and skippedSiteCount.",
    "",
    "HPKE remains base mode for confidentiality with UTF-8 info atum.browser-import/v1. Its AAD is UTF-8 RFC 8785 JCS canonical JSON of authenticatedData, including createdAt, hpkeKeyId, contentType and plaintextEncoding. The owner's device-service/3 Secure Enclave P-256 approval key presence-signs the domain-separated AAD plus raw SHA-256 admissionDigest and ciphertextDigest. The owner's Mac obtains the recipient key through an owner-authenticated read, verifies its existing-controller signature against enrollment-pinned controller keys, recomputes hpkeKeyId as base64url SHA-256 of the raw key, and binds it to the attachment epoch.",
    "",
    "The bundle and encryptedSites plaintext are RFC 8785 JCS JSON in UTF-8. sitesDigest is base64url SHA-256 over sorted {site,decision} rows. After decryption the controller recomputes digest and counts before deriving the only accepted include/skip set. Pinned tldts 7.4.19 (MIT) rejects public suffixes. The load gate rechecks current removedAt entries; a removal at or after server admission revokes loading, while fresh signed consent admitted after removedAt re-allows that site. Sender createdAt never orders removal.",
    "",
    "Browser sessions on account restore are emitted only as browser.restore.record. The inherited v2 restore.record fixture remains byte-identical for input compatibility but is retired for 2.1 producers and carries no operative 2.1 browser state. Restore requires restoredAt >= lastUsedAt, never resets the 90-day idle clock, and subtracts per-site removal tombstones from retained and snapshot data. Pending-offline or complete erase refuses import and restore before all other checks.",
    "",
    "The controller is trusted because it runs the computer; ciphertext-only applies to relays and the database. Erase acknowledgements bind erasureId, eraseEpoch, verified device/key identity and per-device sequence floors. Removal acknowledgements bind removalId and sitesDigest, and pending_offline completes only after every pending device acknowledges. For agent/account deletion browser.erase remains a required storage.erase step. Every v2 fixture remains byte-identical.",
  ].join("\n");
  return {
    dir: DIR, carriesBase: BASE, contract,
    fixtures: { ...carriedFixtures(previous, previousContract), ...addedFixtures() },
    readme: readme("atum.cloud-execution", "2.1", body),
  };
}
