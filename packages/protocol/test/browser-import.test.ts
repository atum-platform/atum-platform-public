import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

import {
  AGENT_HOME_PLACEMENT_V22_PROFILE,
  AgentHomeBrowserSessionBoundarySchema,
  BROWSER_ERASE_SCOPES,
  BROWSER_IMPORT_DEFAULT_SKIP_CATEGORIES,
  BROWSER_IMPORT_HPKE_INFO,
  BROWSER_IMPORT_MAX_CIPHERTEXT_BYTES,
  BROWSER_IMPORT_MAX_COOKIES,
  BROWSER_IMPORT_MAX_COOKIE_VALUE_BYTES,
  BROWSER_IMPORT_MAX_FUTURE_SKEW_MS,
  BROWSER_IMPORT_MAX_TTL_MS,
  BrowserEraseAcknowledgementSchema,
  BrowserEraseReceiptSchema,
  BrowserEraseRequestSchema,
  BrowserEraseTombstoneSchema,
  BrowserImportAdmissionSchema,
  BrowserImportAuditSchema,
  BrowserImportEnvelopeSchema,
  BrowserImportLoadReceiptSchema,
  BrowserImportRecipientKeyRecordSchema,
  BrowserImportRecipientKeyReadRequestSchema,
  BrowserImportSiteSelectionSchema,
  BrowserRestoreRecord21Schema,
  BrowserSessionRemovalAcknowledgementSchema,
  BrowserSessionRemovalReceiptSchema,
  BrowserSessionRemovalRequestSchema,
  BrowserStorageEraseCompletionSchema,
  BrowserStorageStateBundleSchema,
  CLOUD_EXECUTION_V21_PROFILE,
  RETAINED_BROWSER_SESSION_IDLE_MS,
  browserImportAadBytes,
  browserImportAdmissionDigest,
  browserImportBundleBytes,
  browserImportEncryptedSitesBytes,
  browserImportHpkeKeyId,
  browserImportSignatureBytes,
  browserImportSitesDigest,
  decideBrowserImportCookieLoad,
  decideBrowserEraseAcknowledgement,
  decideBrowserImportAdmission,
  decideBrowserImportRecipientKey,
  decideBrowserImportSites,
  decideBrowserSessionRestore,
  decideBrowserSessionRemovalAcknowledgement,
  isBrowserCookieDomainAllowed,
} from "../src/browser-import.js";

const executionRoot = new URL("../../../spec/cloud-execution/v2.1/", import.meta.url);
const executionBaseRoot = new URL("../../../spec/cloud-execution/v2/", import.meta.url);
const homeRoot = new URL("../../../spec/agent-home/v2.2/", import.meta.url);
const homeBaseRoot = new URL("../../../spec/agent-home/v2.1/", import.meta.url);
const load = (root: URL, file: string) => JSON.parse(readFileSync(new URL(file, root), "utf8")) as any;
const pin = (root: URL) => readFileSync(new URL("PINNED-SHA256", root), "utf8").trim();

function machineAccepts(contract: any, machineName: string, value: any): boolean {
  const machine = contract.state_machines[machineName] as {
    initial: string[];
    transitions: [string, string, string][];
  };
  if (!machine || !Array.isArray(value?.steps) || value.steps.length === 0) return false;
  const transitions = new Set(machine.transitions.map((edge) => JSON.stringify(edge)));
  let previous: string | undefined;
  return value.steps.every((step: { from: string; to: string; event: string }, index: number) => {
    const valid = (index > 0 || machine.initial.includes(step.from))
      && (previous === undefined || previous === step.from)
      && transitions.has(JSON.stringify([step.from, step.to, step.event]));
    previous = step.to;
    return valid;
  });
}

describe("browser import and retained-session restore contracts", () => {
  it("pins both successor packs and preserves exact frozen lineage", () => {
    const execution = load(executionRoot, "contract.json");
    const home = load(homeRoot, "contract.json");
    expect(execution.contract_id + "/" + execution.version).toBe(CLOUD_EXECUTION_V21_PROFILE);
    expect(execution.base).toEqual(expect.objectContaining({
      contract: "atum.cloud-execution/2",
      sha256: pin(executionBaseRoot),
    }));
    expect(home.contract_id + "/" + home.version).toBe(AGENT_HOME_PLACEMENT_V22_PROFILE);
    expect(home.base).toEqual(expect.objectContaining({
      contract: "atum.agent-home/2.1",
      sha256: pin(homeBaseRoot),
    }));
    expect(home.dependencies).toContainEqual(expect.objectContaining({
      contract: CLOUD_EXECUTION_V21_PROFILE,
      sha256: pin(executionRoot),
    }));
  });

  it("carries every frozen-base fixture byte for byte", () => {
    for (const [root, baseRoot] of [
      [executionRoot, executionBaseRoot],
      [homeRoot, homeBaseRoot],
    ] as const) {
      const base = load(baseRoot, "contract.json") as { fixtures: { file: string }[] };
      for (const { file } of base.fixtures) {
        expect(readFileSync(new URL(file, root)), file).toEqual(readFileSync(new URL(file, baseRoot)));
      }
    }
  });

  it("accepts real Chrome cookie domains and enforces cookies-only ceilings", () => {
    for (const file of [
      "browser.import.bundle.json",
      "browser.import.bundle-leading-dot-github.json",
      "browser.import.bundle-leading-dot-google.json",
      "browser.import.bundle-host-only.json",
      "browser.import.bundle-host-prefix.json",
    ]) expect(BrowserStorageStateBundleSchema.safeParse(load(executionRoot, `fixtures/${file}`)).success, file).toBe(true);
    for (const file of [
      "reject-browser.import.bundle-password.json",
      "reject-browser.import.bundle-history.json",
      "reject-browser.import.bundle-localhost.json",
      "reject-browser.import.bundle-ip.json",
      "reject-browser.import.bundle-origins.json",
      "reject-browser.import.bundle-cookie-value-too-large.json",
      "reject-browser.import.bundle-bank-declared-included.json",
    ]) expect(BrowserStorageStateBundleSchema.safeParse(load(executionRoot, `fixtures/${file}`)).success, file).toBe(false);
    expect(BrowserImportSiteSelectionSchema.safeParse({ domain: "co.uk", category: "standard", disposition: "included", ownerOverride: false }).success).toBe(false);
    const bundle = BrowserStorageStateBundleSchema.parse(load(executionRoot, "fixtures/browser.import.bundle.json"));
    expect(bundle.cookies.map(({ expires }) => expires)).toContain(-1);
    expect(bundle.origins).toHaveLength(0);
    expect(BROWSER_IMPORT_DEFAULT_SKIP_CATEGORIES).toEqual(["banking", "wallet", "password_manager"]);
    expect(BROWSER_IMPORT_MAX_COOKIES).toBe(20_000);
    expect(BROWSER_IMPORT_MAX_COOKIE_VALUE_BYTES).toBe(4_096);
    expect(BROWSER_IMPORT_MAX_CIPHERTEXT_BYTES).toBe(128 * 1024 * 1024);
  });

  it("binds JCS AAD, admission, ciphertext, recipient epoch and approval signer", () => {
    const envelope = BrowserImportEnvelopeSchema.parse(load(executionRoot, "fixtures/browser.import.envelope.json"));
    const admission = BrowserImportAdmissionSchema.parse(load(executionRoot, "fixtures/browser.import.admission.json"));
    expect(envelope.authenticatedData.computerId).toBe(envelope.recipient.computerId);
    expect(envelope.authenticatedData.attachmentEpoch).toBe(envelope.recipient.attachmentEpoch);
    expect(envelope.authenticatedData.expiresAt - envelope.authenticatedData.createdAt).toBe(BROWSER_IMPORT_MAX_TTL_MS);
    expect(envelope.admissionDigest).toBe(browserImportAdmissionDigest(admission));
    expect(new TextDecoder().decode(browserImportAadBytes(envelope.authenticatedData))).toContain('"contentType":"playwright_storage_state_cookies_only"');
    expect(browserImportSignatureBytes(envelope).byteLength).toBeGreaterThan(browserImportAadBytes(envelope.authenticatedData).byteLength + 64);
    expect(envelope.hpke).toEqual(expect.objectContaining({ mode: "base", info: BROWSER_IMPORT_HPKE_INFO, aadEncoding: "RFC8785_JCS_UTF8" }));
    expect(BROWSER_IMPORT_MAX_FUTURE_SKEW_MS).toBe(30_000);
    for (const file of [
      "reject-browser.import.envelope-plaintext.json",
      "reject-browser.import.envelope-zero-window.json",
      "reject-browser.import.envelope-long-window.json",
      "reject-browser.import.envelope-wrong-recipient.json",
      "reject-browser.import.envelope-wrong-recipient-epoch.json",
    ]) expect(BrowserImportEnvelopeSchema.safeParse(load(executionRoot, `fixtures/${file}`)).success, file).toBe(false);
  });

  it("matches exact browser-import known-answer bytes and digests", () => {
    const vector = load(executionRoot, "fixtures/browser.import.known-answer.json");
    const envelope = BrowserImportEnvelopeSchema.parse({
      authenticatedData: vector.inputs.authenticatedData,
      admissionDigest: vector.outputs.admissionDigest,
      ciphertextDigest: vector.inputs.ciphertextDigest,
      recipient: {
        computerId: vector.inputs.authenticatedData.computerId,
        attachmentEpoch: vector.inputs.authenticatedData.attachmentEpoch,
      },
      signer: {
        deviceServiceId: "15151515-1515-4515-8515-151515151515",
        approvalKeyId: "A".repeat(43),
      },
      signatureAlgorithm: "ECDSA_P256_SHA256_P1363",
      signature: "B".repeat(86),
      hpke: {
        mode: "base",
        info: BROWSER_IMPORT_HPKE_INFO,
        aadEncoding: "RFC8785_JCS_UTF8",
        kem: "DHKEM_X25519_HKDF_SHA256",
        kdf: "HKDF_SHA256",
        aead: "AES_256_GCM",
        encapsulatedKey: "A".repeat(43),
        ciphertext: "B".repeat(86),
      },
      relayAccess: "ciphertext_only",
    });
    expect(Buffer.from(browserImportAadBytes(vector.inputs.authenticatedData)).toString("base64url")).toBe(vector.outputs.aadJcsUtf8Base64url);
    expect(Buffer.from(browserImportSignatureBytes(envelope)).toString("base64url")).toBe(vector.outputs.signatureInputBase64url);
    expect(browserImportAdmissionDigest(vector.inputs.admission)).toBe(vector.outputs.admissionDigest);
    expect(browserImportSitesDigest(vector.inputs.siteSelections)).toBe(vector.outputs.sitesDigest);
    expect(browserImportHpkeKeyId(vector.inputs.hpkePublicKey)).toBe(vector.outputs.hpkeKeyId);
    expect(Buffer.from(browserImportBundleBytes(vector.inputs.bundle)).toString("base64url")).toBe(vector.outputs.bundleJcsUtf8Base64url);
    expect(Buffer.from(browserImportEncryptedSitesBytes(vector.inputs.encryptedSites)).toString("base64url")).toBe(vector.outputs.encryptedSitesJcsUtf8Base64url);
  });

  it("refuses forged, mismatched, revoked, removed, stale and wrongly bound imports", () => {
    const contract = load(executionRoot, "contract.json") as { fixtures: { file: string; message?: string }[] };
    const cases = contract.fixtures.filter(({ message }) => message === "case.browser_import_admission");
    expect(cases.length).toBe(20);
    for (const { file } of cases) {
      const testCase = load(executionRoot, file);
      const envelope = BrowserImportEnvelopeSchema.parse(testCase.envelope);
      const admission = BrowserImportAdmissionSchema.parse(testCase.admission);
      expect(decideBrowserImportAdmission(envelope, admission, testCase.trusted), file).toEqual(testCase.expect);
    }
  });

  it("verifies decrypted sites before filtering and rechecks removals at load", () => {
    const verifiedCase = load(executionRoot, "fixtures/browser.import-sites.verified.json");
    const decision = decideBrowserImportSites(verifiedCase.bundle, verifiedCase.envelope, verifiedCase.admission);
    expect(decision).toEqual(verifiedCase.expect);
    if (decision.outcome !== "accepted") throw new Error("expected verified sites");
    expect(isBrowserCookieDomainAllowed(".google.com", decision.verifiedSites)).toBe(true);
    expect(isBrowserCookieDomainAllowed(".mail.google.com", decision.verifiedSites)).toBe(true);
    expect(isBrowserCookieDomainAllowed(".evilgoogle.com", decision.verifiedSites)).toBe(false);
    expect(isBrowserCookieDomainAllowed(".bank.example", decision.verifiedSites)).toBe(false);
    for (const file of [
      "browser.import-sites.digest-mismatch.json",
      "browser.import-sites.site-count-mismatch.json",
      "browser.import-sites.skipped-count-mismatch.json",
    ]) {
      const testCase = load(executionRoot, `fixtures/${file}`);
      expect(decideBrowserImportSites(testCase.bundle, testCase.envelope, testCase.admission), file).toEqual(testCase.expect);
    }
    for (const file of [
      "browser.import-cookie-load.current.json",
      "browser.import-cookie-load.removal-during-loading.json",
      "browser.import-cookie-load.fresh-reimport.json",
    ]) {
      const testCase = load(executionRoot, `fixtures/${file}`);
      expect(decideBrowserImportCookieLoad(testCase.bundle, testCase.verifiedSites, testCase.currentRemovedSites, testCase.admittedAt), file).toEqual(testCase.expect);
    }
  });

  it("restores only current sites and never resets or reverses the idle clock", () => {
    const record = BrowserRestoreRecord21Schema.parse(load(executionRoot, "fixtures/browser.restore.record-restored.json"));
    expect(record.browserSessionsOnRestore).toBe("restored");
    if (record.browserSessionsOnRestore !== "restored") throw new Error("expected restored fixture");
    expect(record.retainedSession.restoredAt).toBeGreaterThanOrEqual(record.retainedSession.lastUsedAt);
    expect(record.retainedSession.idleClockReset).toBe(false);
    expect(record.retainedSession.idleExpiresAt - record.retainedSession.lastUsedAt).toBe(RETAINED_BROWSER_SESSION_IDLE_MS);
    for (const file of [
      "reject-browser.restore.record-reset-clock.json",
      "reject-browser.restore.record-expired-as-restored.json",
      "reject-browser.restore.record-idle-clock-changed.json",
      "reject-browser.restore.record-before-last-use.json",
      "reject-browser.restore.record-revoked-as-restored.json",
    ]) expect(BrowserRestoreRecord21Schema.safeParse(load(executionRoot, `fixtures/${file}`)).success, file).toBe(false);

    const contract = load(executionRoot, "contract.json") as { fixtures: { file: string; message?: string }[] };
    const cases = contract.fixtures.filter(({ message }) => message === "case.browser_restore_admission");
    expect(cases.length).toBe(8);
    for (const { file } of cases) {
      const testCase = load(executionRoot, file);
      expect(decideBrowserSessionRestore(testCase.input), file).toEqual(testCase.expect);
    }
  });

  it("makes tombstones first, acknowledges only pending devices and gates storage erase completion", () => {
    expect(BrowserSessionRemovalReceiptSchema.safeParse(load(executionRoot, "fixtures/browser.session.removal.receipt-pending.json")).success).toBe(true);
    expect(BrowserSessionRemovalAcknowledgementSchema.safeParse(load(executionRoot, "fixtures/browser.session.removal.acknowledgement.json")).success).toBe(true);
    expect(BrowserEraseReceiptSchema.safeParse(load(executionRoot, "fixtures/browser.erase.receipt-complete.json")).success).toBe(true);
    expect(BrowserEraseReceiptSchema.safeParse(load(executionRoot, "fixtures/browser.erase.receipt-pending-offline.json")).success).toBe(true);
    expect(BrowserStorageEraseCompletionSchema.safeParse(load(executionRoot, "fixtures/storage.erase.completion.json")).success).toBe(true);
    expect(BrowserStorageEraseCompletionSchema.safeParse(load(executionRoot, "fixtures/reject-storage.erase.completion-missing-browser.json")).success).toBe(false);
    const partial = load(executionRoot, "fixtures/browser.erase-acknowledgement.partial.json");
    expect(decideBrowserEraseAcknowledgement(BrowserEraseAcknowledgementSchema.parse(partial.acknowledgement), partial.trusted)).toEqual(partial.expect);
    const wrongDevice = load(executionRoot, "fixtures/browser.erase-acknowledgement.device-not-pending.json");
    expect(decideBrowserEraseAcknowledgement(BrowserEraseAcknowledgementSchema.parse(wrongDevice.acknowledgement), wrongDevice.trusted)).toEqual(wrongDevice.expect);
    for (const file of [
      "browser.erase-acknowledgement.old-sequence-refused.json",
      "browser.erase-acknowledgement.cross-erasure-replay-refused.json",
    ]) {
      const testCase = load(executionRoot, `fixtures/${file}`);
      expect(decideBrowserEraseAcknowledgement(BrowserEraseAcknowledgementSchema.parse(testCase.acknowledgement), testCase.trusted), file).toEqual(testCase.expect);
    }
    for (const file of [
      "browser.removal-acknowledgement.complete.json",
      "browser.removal-acknowledgement.partial.json",
      "browser.removal-acknowledgement.cross-removal-replay-refused.json",
      "browser.removal-acknowledgement.wrong-sites-refused.json",
    ]) {
      const testCase = load(executionRoot, `fixtures/${file}`);
      expect(decideBrowserSessionRemovalAcknowledgement(
        BrowserSessionRemovalAcknowledgementSchema.parse(testCase.acknowledgement),
        testCase.trusted,
      ), file).toEqual(testCase.expect);
    }
    expect(BROWSER_ERASE_SCOPES).toHaveLength(6);
  });

  it("delivers recipient keys only through owner auth and pinned controller trust", () => {
    expect(BrowserImportRecipientKeyReadRequestSchema.safeParse(load(executionRoot, "fixtures/browser.import.recipient-key.read.json")).success).toBe(true);
    for (const file of [
      "browser.import-recipient-key.accepted.json",
      "browser.import-recipient-key.unpinned-refused.json",
    ]) {
      const testCase = load(executionRoot, `fixtures/${file}`);
      expect(decideBrowserImportRecipientKey(testCase.request, testCase.record, testCase.trusted), file).toEqual(testCase.expect);
    }
  });

  it("keeps platform-visible records count-only with enum decisions", () => {
    expect(BrowserImportLoadReceiptSchema.safeParse(load(executionRoot, "fixtures/browser.import.load-receipt.json")).success).toBe(true);
    expect(BrowserImportAuditSchema.safeParse(load(executionRoot, "fixtures/browser.import.audit.json")).success).toBe(true);
    expect(BrowserImportRecipientKeyRecordSchema.safeParse(load(executionRoot, "fixtures/browser.import.recipient-key.json")).success).toBe(true);
    for (const file of [
      "reject-browser.import.load-receipt-values.json",
      "reject-browser.import.audit-value.json",
      "reject-browser.import.audit-domains.json",
      "reject-browser.import.audit-decision.json",
      "reject-browser.import.audit-profile-name.json",
    ]) {
      const value = load(executionRoot, `fixtures/${file}`);
      const schema = file.includes("load-receipt") ? BrowserImportLoadReceiptSchema : BrowserImportAuditSchema;
      expect(schema.safeParse(value).success, file).toBe(false);
    }
  });

  it("keeps browser state out of portable homes and the legacy restore message", () => {
    const boundary = AgentHomeBrowserSessionBoundarySchema.parse(load(homeRoot, "fixtures/home.browser-session-boundary.json"));
    expect(boundary.browserProfilesInPortableCheckpoints).toBe(false);
    expect(boundary.retainedSessionRestoreContract).toBe(CLOUD_EXECUTION_V21_PROFILE);
    expect(boundary.accountRestoreBrowserMessage).toBe("browser.restore.record");
    expect(boundary.cloudRestoreRecordBrowserState).toBe("forbidden");
    const contract = load(executionRoot, "contract.json");
    expect(contract.compatibility.retiredProducerFixtures).toContain("fixtures/restore.record.json");
  });

  it("mirrors every new fixture and every new machine transition", () => {
    const schemas: Record<string, { safeParse(value: unknown): { success: boolean } }> = {
      "browser.import.bundle": BrowserStorageStateBundleSchema,
      "browser.import.envelope": BrowserImportEnvelopeSchema,
      "browser.import.admission": BrowserImportAdmissionSchema,
      "browser.import.load-receipt": BrowserImportLoadReceiptSchema,
      "browser.import.audit": BrowserImportAuditSchema,
      "browser.import.recipient-key": BrowserImportRecipientKeyRecordSchema,
      "browser.import.recipient-key.read": BrowserImportRecipientKeyReadRequestSchema,
      "browser.restore.record": BrowserRestoreRecord21Schema,
      "browser.session.removal.request": BrowserSessionRemovalRequestSchema,
      "browser.session.removal.receipt": BrowserSessionRemovalReceiptSchema,
      "browser.session.removal.acknowledgement": BrowserSessionRemovalAcknowledgementSchema,
      "browser.erase.request": BrowserEraseRequestSchema,
      "browser.erase.receipt": BrowserEraseReceiptSchema,
      "browser.erase.tombstone": BrowserEraseTombstoneSchema,
      "browser.erase.acknowledgement": BrowserEraseAcknowledgementSchema,
      "storage.erase.completion": BrowserStorageEraseCompletionSchema,
      "home.browser-session-boundary": AgentHomeBrowserSessionBoundarySchema,
    };
    let count = 0;
    for (const [root, baseRoot] of [
      [executionRoot, executionBaseRoot],
      [homeRoot, homeBaseRoot],
    ] as const) {
      const contract = load(root, "contract.json");
      const baseFiles = new Set((load(baseRoot, "contract.json") as { fixtures: { file: string }[] }).fixtures.map(({ file }) => file));
      for (const entry of contract.fixtures as { file: string; message?: string; machine?: string; expect: "accept" | "reject" }[]) {
        if (baseFiles.has(entry.file)) continue;
        const value = load(root, entry.file);
        let accepted: boolean;
        if (entry.machine) {
          accepted = machineAccepts(contract, entry.machine, value);
        } else if (entry.message === "case.browser_import_admission") {
          const parsedEnvelope = BrowserImportEnvelopeSchema.safeParse(value.envelope);
          const parsedAdmission = BrowserImportAdmissionSchema.safeParse(value.admission);
          accepted = parsedEnvelope.success && parsedAdmission.success
            && JSON.stringify(decideBrowserImportAdmission(parsedEnvelope.data, parsedAdmission.data, value.trusted)) === JSON.stringify(value.expect);
        } else if (entry.message === "case.browser_restore_admission") {
          accepted = JSON.stringify(decideBrowserSessionRestore(value.input)) === JSON.stringify(value.expect);
        } else if (entry.message === "case.browser_cookie_site_filter") {
          accepted = isBrowserCookieDomainAllowed(value.cookieDomain, value.verifiedSites) === value.allowed;
        } else if (entry.message === "case.browser_site_validation") {
          accepted = BrowserImportSiteSelectionSchema.safeParse({
            domain: value.site, category: "standard", disposition: "included", ownerOverride: false,
          }).success === value.valid;
        } else if (entry.message === "case.browser_import_sites") {
          accepted = JSON.stringify(decideBrowserImportSites(value.bundle, value.envelope, value.admission)) === JSON.stringify(value.expect);
        } else if (entry.message === "case.browser_cookie_load") {
          accepted = JSON.stringify(decideBrowserImportCookieLoad(value.bundle, value.verifiedSites, value.currentRemovedSites, value.admittedAt)) === JSON.stringify(value.expect);
        } else if (entry.message === "case.browser_recipient_key") {
          accepted = JSON.stringify(decideBrowserImportRecipientKey(value.request, value.record, value.trusted)) === JSON.stringify(value.expect);
        } else if (entry.message === "case.browser_erase_acknowledgement") {
          const parsed = BrowserEraseAcknowledgementSchema.safeParse(value.acknowledgement);
          accepted = parsed.success && JSON.stringify(decideBrowserEraseAcknowledgement(parsed.data, value.trusted)) === JSON.stringify(value.expect);
        } else if (entry.message === "case.browser_removal_acknowledgement") {
          const parsed = BrowserSessionRemovalAcknowledgementSchema.safeParse(value.acknowledgement);
          accepted = parsed.success && JSON.stringify(decideBrowserSessionRemovalAcknowledgement(parsed.data, value.trusted)) === JSON.stringify(value.expect);
        } else if (entry.message === "browser.import.known-answer") {
          accepted = browserImportSitesDigest(value.inputs.siteSelections) === value.outputs.sitesDigest
            && browserImportHpkeKeyId(value.inputs.hpkePublicKey) === value.outputs.hpkeKeyId
            && browserImportAdmissionDigest(value.inputs.admission) === value.outputs.admissionDigest
            && Buffer.from(browserImportAadBytes(value.inputs.authenticatedData)).toString("base64url") === value.outputs.aadJcsUtf8Base64url
            && Buffer.from(browserImportBundleBytes(value.inputs.bundle)).toString("base64url") === value.outputs.bundleJcsUtf8Base64url
            && Buffer.from(browserImportEncryptedSitesBytes(value.inputs.encryptedSites)).toString("base64url") === value.outputs.encryptedSitesJcsUtf8Base64url;
        } else {
          const schema = entry.message ? schemas[entry.message] : undefined;
          if (!schema) throw new Error(`missing TypeScript mirror for ${entry.message ?? entry.machine}`);
          accepted = schema.safeParse(value).success;
        }
        expect(accepted, entry.file).toBe(entry.expect === "accept");
        count += 1;
      }
    }
    expect(count).toBe(131);
  });
});
