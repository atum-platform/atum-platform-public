import assert from "node:assert/strict";
import { createHash, generateKeyPairSync, sign } from "node:crypto";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { test } from "vitest";

import {
  BrowserImportAdmissionSchema,
  BrowserImportEnvelopeSchema,
  BrowserImportRecipientKeyReadRequestSchema,
  BrowserImportRecipientKeyRecordSchema,
  BrowserSessionRemovalAcknowledgementSchema,
  BrowserEraseAcknowledgementSchema,
  browserImportSignatureBytes,
} from "@atum/protocol/browser-import";
import {
  browserImportApprovalSignedBytes,
  browserImportDeviceSignedBytes,
  controllerBrowserImport,
  fakeBrowserImportCommandQueue,
  matrixBrowserImport,
} from "../browser-import-authority.ts";
import { cloudBody } from "../matrix-cloud-domain.ts";

const owner = { issuer: "https://issuer.test", subject: "owner", principal: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" };
const agent = "11111111-1111-4111-8111-111111111111";
const computer = "22222222-2222-4222-8222-222222222222";
const controller = "33333333-3333-4333-8333-333333333333";
const ownerUserId = "@owner:atum.example";
const now = 1_800_000_000_000;

function fixture(name: string): unknown {
  return JSON.parse(readFileSync(resolve(process.cwd(), "../../spec/cloud-execution/v2.1/fixtures", name), "utf8"));
}

function post(path: string, body: unknown): Request {
  return new Request(`https://api.test${path}`, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
  });
}

function signedTransfer() {
  const admission = BrowserImportAdmissionSchema.parse(fixture("browser.import.admission.json"));
  const envelope = BrowserImportEnvelopeSchema.parse(fixture("browser.import.envelope.json"));
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" });
  envelope.signer.approvalKeyId = createHash("sha256").update(publicDer).digest("base64url");
  envelope.signature = sign("sha256", browserImportSignatureBytes(envelope), {
    key: privateKey, dsaEncoding: "ieee-p1363",
  }).toString("base64url");
  return { admission, envelope, publicKey: publicDer.toString("base64url") };
}

function transferContext(transfer: ReturnType<typeof signedTransfer>, signerState: "active" | "revoked" | "unknown" = "active") {
  return {
    ownerUserId, allowedAgents: [agent], primaryAgentPrincipal: agent, computerId: computer,
    authenticatedAttachmentEpoch: 7, currentAttachmentEpoch: 7, now, admittedAt: now,
    importIdSeen: false, eraseState: "none", removedAfter: null, consentRevoked: false,
    verifiedSignature: {
      valid: false, signerState, ownerUserId,
      deviceServiceId: transfer.envelope.signer.deviceServiceId,
      approvalKeyId: transfer.envelope.signer.approvalKeyId,
    },
    approvalPublicKey: transfer.publicKey, signerOwnerPrincipal: owner.principal,
    registeredApprovalKeyId: transfer.envelope.signer.approvalKeyId,
  };
}

test("owner transfer verifies the enrolled approval key and queues only after the contract decider accepts", async () => {
  const transfer = signedTransfer();
  BrowserImportEnvelopeSchema.parse(JSON.parse(JSON.stringify(transfer.envelope)));
  BrowserImportAdmissionSchema.parse(JSON.parse(JSON.stringify(transfer.admission)));
  const calls: string[] = [];
  const handle = matrixBrowserImport(async (name) => {
    calls.push(name);
    if (name === "browser_import_transfer_context") return transferContext(transfer);
    if (name === "browser_import_transfer_admit") return {
      outcome: "accepted", reason: "current_recipient", importId: transfer.envelope.authenticatedData.importId,
    };
    throw new Error(`unexpected ${name}`);
  });
  const request = post(`/agents/${agent}/browser-import/transfers`, { admission: transfer.admission, envelope: transfer.envelope });
  const decoded = await cloudBody(request.clone(), 179_000_000);
  assert.equal(Object.keys(decoded).sort().join(","), "admission,envelope");
  BrowserImportEnvelopeSchema.parse(decoded.envelope);
  BrowserImportAdmissionSchema.parse(decoded.admission);
  const response = await handle(owner, request, {
    kind: "agent", id: agent, action: "browser-import-transfers",
  });
  assert.equal(response.status, 202, `${await response.clone().text()} calls=${calls.join(",")}`);
  assert.deepEqual(await response.json(), { importId: transfer.envelope.authenticatedData.importId });
  assert.deepEqual(calls, ["browser_import_transfer_context", "browser_import_transfer_admit"]);
});

test("forged and revoked approval signers are refused before an admission row or command is written", async () => {
  for (const state of ["forged", "revoked"] as const) {
    const transfer = signedTransfer();
    if (state === "forged") transfer.envelope.signature = "B".repeat(86);
    const calls: string[] = [];
    const handle = matrixBrowserImport(async (name) => {
      calls.push(name);
      if (name === "browser_import_transfer_context") return transferContext(transfer, state === "revoked" ? "revoked" : "active");
      throw new Error("write must not run");
    });
    const response = await handle(owner, post(`/agents/${agent}/browser-import/transfers`, {
      admission: transfer.admission, envelope: transfer.envelope,
    }), {
      kind: "agent", id: agent, action: "browser-import-transfers",
    });
    assert.equal(response.status, 403, `${await response.clone().text()} calls=${calls.join(",")}`);
    assert.equal((await response.json()).details.reason, state === "revoked" ? "revoked_signer" : "forged_sender");
    assert.deepEqual(calls, ["browser_import_transfer_context"]);
  }
});

test("replay is a 409 and never reaches the admission commit", async () => {
  const transfer = signedTransfer();
  const calls: string[] = [];
  const handle = matrixBrowserImport(async (name) => {
    calls.push(name);
    if (name === "browser_import_transfer_context") return { ...transferContext(transfer), importIdSeen: true };
    throw new Error("write must not run");
  });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/transfers`, {
    admission: transfer.admission, envelope: transfer.envelope,
  }), {
    kind: "agent", id: agent, action: "browser-import-transfers",
  });
  assert.equal(response.status, 409, `${await response.clone().text()} calls=${calls.join(",")}`);
  assert.equal((await response.json()).details.reason, "replayed_import_id");
  assert.deepEqual(calls, ["browser_import_transfer_context"]);
});

test("a removal committed after signed creation refuses the upload before admission commit", async () => {
  const transfer = signedTransfer();
  const calls: string[] = [];
  const handle = matrixBrowserImport(async (name) => {
    calls.push(name);
    if (name === "browser_import_transfer_context") return {
      ...transferContext(transfer),
      admittedAt: transfer.envelope.authenticatedData.createdAt + 10_000,
      removedAfter: transfer.envelope.authenticatedData.createdAt,
    };
    throw new Error("write must not run");
  });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/transfers`, {
    admission: transfer.admission, envelope: transfer.envelope,
  }), { kind: "agent", id: agent, action: "browser-import-transfers" });
  assert.equal(response.status, 403);
  assert.equal((await response.json()).details.reason, "removed_after_seal");
  assert.deepEqual(calls, ["browser_import_transfer_context"]);
});

test("controller publication verifies the active controller signing key before storage", async () => {
  const record = BrowserImportRecipientKeyRecordSchema.parse(fixture("browser.import.recipient-key.json"));
  const { publicKey, privateKey } = generateKeyPairSync("ed25519");
  const publicDer = publicKey.export({ format: "der", type: "spki" });
  const kid = createHash("sha256").update(publicDer).digest("base64url");
  record.meta.signerKeyId = kid;
  record.meta.signature = sign(null, browserImportDeviceSignedBytes("browser.import.recipient-key", record), privateKey).toString("base64url");
  const calls: string[] = [];
  const response = await controllerBrowserImport({
    controller, digest: "d".repeat(64), executor: computer,
    request: post(`/cloud/controller/executors/${computer}/browser-import/recipient-key`, record),
    action: "recipient-key",
    rpc: async (name, args) => {
      calls.push(name);
      if (name === "browser_import_recipient_publish_context") return {
        ownerUserId, agentPrincipal: agent, computerId: computer,
        controllerKeyId: kid, controllerPublicKey: publicDer.toString("base64url"),
      };
      assert.equal(args.p_signature_valid, true);
      return record;
    },
  });
  assert.equal(response.status, 201);
  assert.deepEqual(calls, ["browser_import_recipient_publish_context", "browser_import_recipient_publish"]);
});

test("recipient-key read verifies the owner Mac identity signature before returning the controller record", async () => {
  const requestBody = BrowserImportRecipientKeyReadRequestSchema.parse(fixture("browser.import.recipient-key.read.json"));
  const record = BrowserImportRecipientKeyRecordSchema.parse(fixture("browser.import.recipient-key.json"));
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" });
  const kid = createHash("sha256").update(publicDer).digest("base64url");
  requestBody.meta.signerKeyId = kid;
  requestBody.meta.signature = sign("sha256",
    browserImportDeviceSignedBytes("browser.import.recipient-key.read", requestBody),
    { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  const calls: string[] = [];
  const handle = matrixBrowserImport(async (name, args) => {
    calls.push(name);
    if (name === "browser_import_recipient_read_context") return {
      ownerUserId, computerId: computer, attachmentEpoch: 7,
      deviceServiceId: "15151515-1515-4515-8515-151515151515",
      signerKeyId: kid, signerPublicKey: publicDer.toString("base64url"), record,
    };
    assert.equal(args.p_signature_valid, true);
    return record;
  });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/recipient-key`, requestBody), {
    kind: "agent", id: agent, action: "browser-import-recipient-key",
  });
  assert.equal(response.status, 200);
  assert.equal((await response.json()).hpkeKeyId, record.hpkeKeyId);
  assert.deepEqual(calls, ["browser_import_recipient_read_context", "browser_import_recipient_read"]);
});

test("erase requires an owner approval-key signature; a bare bearer request is invalid", async () => {
  const calls: string[] = [];
  const handle = matrixBrowserImport(async (name) => {
    calls.push(name);
    throw new Error("bare erase must not reach an RPC");
  });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/erases`, {
    erasureId: "14141414-1414-4414-8414-141414141414",
    storageEraseRequestId: "44444444-4444-4444-8444-444444444444",
    expectedAttachmentEpoch: 7, eraseEpoch: 3, scope: "agent_deletion",
  }), { kind: "agent", id: agent, action: "browser-import-erases" });
  assert.equal(response.status, 400);
  assert.deepEqual(calls, []);
});

test("erase verifies the enrolled owner approval key before committing the tombstone", async () => {
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" });
  const kid = createHash("sha256").update(publicDer).digest("base64url");
  const erase = {
    erasureId: "14141414-1414-4414-8414-141414141414",
    storageEraseRequestId: "44444444-4444-4444-8444-444444444444",
    expectedAttachmentEpoch: 7, eraseEpoch: 3, scope: "agent_deletion" as const,
    signer: { deviceServiceId: "15151515-1515-4515-8515-151515151515", approvalKeyId: kid },
    signatureAlgorithm: "ECDSA_P256_SHA256_P1363" as const,
    signature: "B".repeat(86),
  };
  erase.signature = sign("sha256", browserImportApprovalSignedBytes("browser.erase.request", erase), {
    key: privateKey, dsaEncoding: "ieee-p1363",
  }).toString("base64url");
  const calls: string[] = [];
  const handle = matrixBrowserImport(async (name, args) => {
    calls.push(name);
    if (name === "browser_import_erase_context") return {
      ownerUserId, computerId: computer, attachmentEpoch: 7,
      deviceServiceId: erase.signer.deviceServiceId, signerState: "active", approvalKeyId: kid,
      approvalPublicKey: publicDer.toString("base64url"), signerOwnerPrincipal: owner.principal,
      signerOwnerUserId: ownerUserId,
    };
    assert.equal(args.p_signature_valid, true);
    return { erasureId: erase.erasureId, outcome: "pending_offline" };
  });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/erases`, erase), {
    kind: "agent", id: agent, action: "browser-import-erases",
  });
  assert.equal(response.status, 202, await response.clone().text());
  assert.deepEqual(calls, ["browser_import_erase_context", "browser_erase_request"]);
});

test("selected-site removal ciphertext is capped near one MiB with a displayable refusal", async () => {
  const handle = matrixBrowserImport(async () => { throw new Error("oversized removal must not reach an RPC"); });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/removals`, {
    removalId: "13131313-1313-4313-8313-131313131313", expectedAttachmentEpoch: 7,
    scope: { kind: "sites", sitesDigest: "S".repeat(43), siteCount: 1, encryptedSites: {
      hpkeKeyId: "H".repeat(43), plaintextEncoding: "RFC8785_JCS_UTF8",
      ciphertext: "A".repeat(1_398_103), ciphertextDigest: "1".repeat(64),
    } },
  }), { kind: "agent", id: agent, action: "browser-import-removals" });
  assert.equal(response.status, 400);
  assert.equal((await response.json()).details.reason, "payload_too_large");
});

test("transfer request bodies above four MiB return payload_too_large before parsing", async () => {
  const handle = matrixBrowserImport(async () => { throw new Error("oversized transfer must not reach an RPC"); });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/transfers`, {
    padding: "A".repeat(4 * 1_024 * 1_024),
  }), { kind: "agent", id: agent, action: "browser-import-transfers" });
  assert.equal(response.status, 400);
  assert.equal((await response.json()).details.reason, "payload_too_large");
});

test("the cloud-lane fake takes commands once and retains only terminal result metadata", () => {
  const command = { commandId: "44444444-4444-4444-8444-444444444444", kind: "load" as const,
    payload: { envelope: "ciphertext-only" } };
  const fake = fakeBrowserImportCommandQueue([command]);
  assert.deepEqual(fake.take(1), [command]);
  assert.deepEqual(fake.take(), []);
  fake.complete(command.commandId, { outcome: "loaded", counts: { siteCount: 2, cookieCount: 3, originCount: 0 } });
  assert.deepEqual(fake.result(command.commandId), { outcome: "loaded", counts: { siteCount: 2, cookieCount: 3, originCount: 0 } });
});

test("controller completion requires and forwards the exact lease token", async () => {
  const commandId = "44444444-4444-4444-8444-444444444444";
  const leaseToken = "55555555-5555-4555-8555-555555555555";
  let calls = 0;
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls += 1;
    assert.equal(name, "browser_import_command_complete");
    assert.equal((args.p_input as { leaseToken: string }).leaseToken, leaseToken);
    return { commandId, state: "complete", receipt: { outcome: "loaded" } };
  };
  const missing = await controllerBrowserImport({
    controller, digest: "d".repeat(64), executor: computer, action: "commands", rpc,
    request: post(`/cloud/controller/executors/${computer}/browser-import/commands`, {
      operation: "complete", commandId, result: { outcome: "refused", reason: "busy" },
    }),
  });
  assert.equal(missing.status, 400);
  assert.equal(calls, 0);
  const valid = await controllerBrowserImport({
    controller, digest: "d".repeat(64), executor: computer, action: "commands", rpc,
    request: post(`/cloud/controller/executors/${computer}/browser-import/commands`, {
      operation: "complete", commandId, leaseToken, result: { outcome: "refused", reason: "busy" },
    }),
  });
  assert.equal(valid.status, 200);
  assert.equal(calls, 1);
});

test("removal acknowledgement uses the contract decider and the enrolled identity key", async () => {
  const acknowledgement = BrowserSessionRemovalAcknowledgementSchema.parse(
    fixture("browser.session.removal.acknowledgement.json"));
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" });
  const kid = createHash("sha256").update(publicDer).digest("base64url");
  acknowledgement.meta.signerKeyId = kid;
  acknowledgement.meta.signature = sign("sha256",
    browserImportDeviceSignedBytes("browser.session.removal.acknowledgement", acknowledgement),
    { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  const calls: string[] = [];
  const handle = matrixBrowserImport(async (name) => {
    calls.push(name);
    if (name === "browser_import_ack_context") return {
      deviceId: acknowledgement.deviceId, signerState: "active", signerKeyId: kid,
      signerPublicKey: publicDer.toString("base64url"), ownerMatches: true,
      pending: true, pendingScopes: [], nextSequenceFloor: 4, scope: { kind: "all" }, eraseEpoch: null,
    };
    return { outcome: "accepted", state: "complete", remainingAcknowledgements: [], nextAckSequenceFloor: 5 };
  });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/removal-acknowledgements`, acknowledgement), {
    kind: "agent", id: agent, action: "browser-import-removal-acknowledgements",
  });
  assert.equal(response.status, 200);
  assert.deepEqual(calls, ["browser_import_ack_context", "browser_import_ack_commit"]);
});

test("erase acknowledgement replay is refused by the exported sequence-floor decider", async () => {
  const acknowledgement = BrowserEraseAcknowledgementSchema.parse(fixture("browser.erase.acknowledgement.json"));
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const publicDer = publicKey.export({ format: "der", type: "spki" });
  const kid = createHash("sha256").update(publicDer).digest("base64url");
  acknowledgement.meta.signerKeyId = kid;
  acknowledgement.meta.signature = sign("sha256",
    browserImportDeviceSignedBytes("browser.erase.acknowledgement", acknowledgement),
    { key: privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  const calls: string[] = [];
  const handle = matrixBrowserImport(async (name) => {
    calls.push(name);
    return {
      deviceId: acknowledgement.deviceId, signerState: "active", signerKeyId: kid,
      signerPublicKey: publicDer.toString("base64url"), ownerMatches: true,
      pending: true, pendingScopes: ["mac_scratch"], nextSequenceFloor: 5,
      scope: null, eraseEpoch: acknowledgement.eraseEpoch,
    };
  });
  const response = await handle(owner, post(`/agents/${agent}/browser-import/erase-acknowledgements`, acknowledgement), {
    kind: "agent", id: agent, action: "browser-import-erase-acknowledgements",
  });
  assert.equal(response.status, 409);
  assert.equal((await response.json()).details.reason, "ack_sequence_replay");
  assert.deepEqual(calls, ["browser_import_ack_context"]);
});
