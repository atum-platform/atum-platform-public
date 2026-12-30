import { createHash, createPublicKey, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";
import {
  COMPANY_WORK_CONTRACT,
  COMPANY_WORK_DOOR_REFUSAL_CODES,
  COMPANY_WORK_DOOR_REFUSAL_STATUS,
  COMPANY_WORK_G_ACP_DECISION,
  COMPANY_WORK_MOBILE_NATIVE_API_CONTRACT,
  COMPANY_WORK_REFUSAL_CODES,
  COMPANY_WORK_REFUSAL_STATUS,
  COMPANY_WORK_ROLLOUT_EXEMPT_OPS,
  COMPANY_WORK_WORK_ROUTE_CONTRACT,
  CompanyWorkActionsListResponseSchema,
  CompanyWorkCapabilitiesResponseSchema,
  CompanyWorkCleanupClaimRequestSchema,
  CompanyWorkCleanupClaimResponseSchema,
  CompanyWorkCleanupReceiptRequestSchema,
  CompanyWorkCleanupReceiptResponseSchema,
  CompanyWorkCleanupStatusRequestSchema,
  CompanyWorkCleanupStatusResponseSchema,
  CompanyWorkCursorPayloadSchema,
  CompanyWorkDiffResponseSchema,
  CompanyWorkDoorDenyRequestSchema,
  CompanyWorkDoorDenyResponseSchema,
  CompanyWorkDoorErrorResponseSchema,
  CompanyWorkDoorReplyRequestSchema,
  CompanyWorkDoorReplyResponseSchema,
  CompanyWorkDoorStopRequestSchema,
  CompanyWorkDoorStopResponseSchema,
  CompanyWorkFloorReadRequestSchema,
  CompanyWorkFloorReadResponseSchema,
  CompanyWorkHostAbandonRequestSchema,
  CompanyWorkHostAbandonResponseSchema,
  CompanyWorkHostAuthorityRequestSchema,
  CompanyWorkHostAuthorityResponseSchema,
  CompanyWorkHostDesignateRequestSchema,
  CompanyWorkHostDesignateResponseSchema,
  CompanyWorkHostEraseRequestSchema,
  CompanyWorkHostEraseResponseSchema,
  CompanyWorkHostReleaseResponseSchema,
  CompanyWorkHostStatementSchema,
  CompanyWorkHostStatementSetRequestSchema,
  CompanyWorkHostStatementSetResponseSchema,
  CompanyWorkHostSyncRequestSchema,
  CompanyWorkHostSyncResponseSchema,
  CompanyWorkJwksResponseSchema,
  CompanyWorkJwtHeaderSchema,
  CompanyWorkMintRequestSchema,
  CompanyWorkMintResponseSchema,
  CompanyWorkPersonalFloorRefusalResponseSchema,
  CompanyWorkPlatformErrorResponseSchema,
  CompanyWorkRd7BoundaryRefusalSchema,
  CompanyWorkReadAssertionClaimsSchema,
  CompanyWorkRunCloseRequestSchema,
  CompanyWorkRunCloseResponseSchema,
  CompanyWorkRunOpenRequestSchema,
  CompanyWorkRunOpenResponseSchema,
  CompanyWorkSettingsRequestSchema,
  CompanyWorkSettingsResponseSchema,
  CompanyWorkStatusResponseSchema,
  CompanyWorkSummaryResponseSchema,
  CompanyWorkThreadDetailResponseSchema,
  CompanyWorkThreadsFirstPageResponseSchema,
  CompanyWorkThreadsListQuerySchema,
  CompanyWorkThreadsNextPageResponseSchema,
  CompanyWorkTicketClaimsSchema,
  CompanyWorkTicketIssueRequestSchema,
  CompanyWorkTicketIssueResponseSchema,
  CompanyWorkTicketRedeemRequestSchema,
  CompanyWorkTicketRedeemResponseSchema,
  CompanyWorkTicketSettleRequestSchema,
  CompanyWorkTicketSettleResponseSchema,
  checkCompanyWorkReadAssertionConformance,
  companyWorkActionBytes,
  companyWorkCanonicalJson,
  COMPANY_WORK_MATRIX_ACTIONS,
  companyWorkDecodeBase64Url,
  companyWorkHomeDirSlug,
  companyWorkHostProofBytes,
  companyWorkKeyId,
  companyWorkSha256Hex,
  companyWorkSignedBytes,
  evaluateCompanyCapabilitiesProfile,
  evaluateCompanyWorkMatrixAction,
  evaluateCompanyWorkSchemaInvariants,
  type CompanyWorkActionKind,
  type CompanyWorkCallerProfile,
  type CompanyWorkMatrixAction,
  type CompanyWorkReadAssertionContext,
  type CompanyWorkSignedDomain,
} from "../src/company-work.js";
import * as protocol from "../src/company-work.js";
import { WorkPhoneAssertionHeaderSchema, WorkPhoneAssertionClaimsSchema } from "../src/work-phone.js";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const companyWorkRoot = path.join(repoRoot, "spec/company-work/v1");
const workRoute18Root = path.join(repoRoot, "spec/work-route/v1.8");
const mobileApi17Root = path.join(repoRoot, "spec/mobile-native-api/v1.7");

const loadJson = (root: string, rel: string) =>
  JSON.parse(readFileSync(path.join(root, rel), "utf8"));

function recomputePackPin(packDir: string): string {
  const contract = loadJson(packDir, "contract.json") as { pack_files: string[] };
  const digest = createHash("sha256");
  for (const name of contract.pack_files) {
    const pathBytes = Buffer.from(name, "utf8");
    const body = readFileSync(path.join(packDir, name));
    const pathLen = Buffer.alloc(4);
    const bodyLen = Buffer.alloc(8);
    pathLen.writeUInt32BE(pathBytes.length, 0);
    bodyLen.writeBigUInt64BE(BigInt(body.length), 0);
    digest.update(pathLen).update(pathBytes).update(bodyLen).update(body);
  }
  return digest.digest("hex");
}

function publishedValidators(root: string) {
  const schemas = loadJson(root, "schemas.json");
  const Ajv = createRequire(path.join(repoRoot, "package.json"))("ajv/dist/2020");
  const ajv = new Ajv({ strict: true, allErrors: true });
  ajv.addKeyword({ keyword: "x-atum-invariants", validate: evaluateCompanyWorkSchemaInvariants });
  return (name: string, body: unknown): boolean => ajv.compile(schemas[name])(body);
}

type PackFixture = {
  file: string;
  message?: string;
  machine?: string;
  expect: "accept" | "reject";
  violation?: string;
};

describe("atum.company-work/1 frozen contract pack mirror & PINNED-SHA256", () => {
  const contract = loadJson(companyWorkRoot, "contract.json") as {
    contract_id: string;
    version: number;
    fixtures: PackFixture[];
  };

  const schemas = {
    "platform.capabilities.response": CompanyWorkCapabilitiesResponseSchema,
    "platform.work_summary.response": CompanyWorkSummaryResponseSchema,
    "platform.settings.request": CompanyWorkSettingsRequestSchema,
    "platform.settings.response": CompanyWorkSettingsResponseSchema,
    "platform.host_authority.request": CompanyWorkHostAuthorityRequestSchema,
    "platform.host_authority.response": CompanyWorkHostAuthorityResponseSchema,
    "platform.host_release.response": CompanyWorkHostReleaseResponseSchema,
    "platform.host_abandon.request": CompanyWorkHostAbandonRequestSchema,
    "platform.host_abandon.response": CompanyWorkHostAbandonResponseSchema,
    "platform.host_erase.request": CompanyWorkHostEraseRequestSchema,
    "platform.host_erase.response": CompanyWorkHostEraseResponseSchema,
    "platform.assertion.request": CompanyWorkMintRequestSchema,
    "platform.assertion.response": CompanyWorkMintResponseSchema,
    "platform.ticket.request": CompanyWorkTicketIssueRequestSchema,
    "platform.ticket.response": CompanyWorkTicketIssueResponseSchema,
    "platform.actions.response": CompanyWorkActionsListResponseSchema,
    "platform.jwks.response": CompanyWorkJwksResponseSchema,
    "platform.error.response": CompanyWorkPlatformErrorResponseSchema,
    "assertion.header": CompanyWorkJwtHeaderSchema,
    "assertion.read_claims": CompanyWorkReadAssertionClaimsSchema,
    "assertion.ticket_claims": CompanyWorkTicketClaimsSchema,
    "device.floor_read.request": CompanyWorkFloorReadRequestSchema,
    "device.floor_read.response": CompanyWorkFloorReadResponseSchema,
    "device.host_designate.request": CompanyWorkHostDesignateRequestSchema,
    "device.host_designate.response": CompanyWorkHostDesignateResponseSchema,
    "device.host_statement_set.request": CompanyWorkHostStatementSetRequestSchema,
    "device.host_statement_set.response": CompanyWorkHostStatementSetResponseSchema,
    "device.host_sync.request": CompanyWorkHostSyncRequestSchema,
    "device.host_sync.response": CompanyWorkHostSyncResponseSchema,
    "device.ticket_redeem.request": CompanyWorkTicketRedeemRequestSchema,
    "device.ticket_redeem.response": CompanyWorkTicketRedeemResponseSchema,
    "device.ticket_settle.request": CompanyWorkTicketSettleRequestSchema,
    "device.ticket_settle.response": CompanyWorkTicketSettleResponseSchema,
    "device.run_open.request": CompanyWorkRunOpenRequestSchema,
    "device.run_open.response": CompanyWorkRunOpenResponseSchema,
    "device.run_close.request": CompanyWorkRunCloseRequestSchema,
    "device.run_close.response": CompanyWorkRunCloseResponseSchema,
    "device.cleanup_claim.request": CompanyWorkCleanupClaimRequestSchema,
    "device.cleanup_claim.response": CompanyWorkCleanupClaimResponseSchema,
    "device.cleanup_receipt.request": CompanyWorkCleanupReceiptRequestSchema,
    "device.cleanup_receipt.response": CompanyWorkCleanupReceiptResponseSchema,
    "device.cleanup_status.request": CompanyWorkCleanupStatusRequestSchema,
    "device.cleanup_status.response": CompanyWorkCleanupStatusResponseSchema,
    "door.status.response": CompanyWorkStatusResponseSchema,
    "door.threads.query": CompanyWorkThreadsListQuerySchema,
    "door.threads.first_page.response": CompanyWorkThreadsFirstPageResponseSchema,
    "door.threads.next_page.response": CompanyWorkThreadsNextPageResponseSchema,
    "door.thread_detail.response": CompanyWorkThreadDetailResponseSchema,
    "door.diff.response": CompanyWorkDiffResponseSchema,
    "door.cursor.payload": CompanyWorkCursorPayloadSchema,
    "door.reply.request": CompanyWorkDoorReplyRequestSchema,
    "door.reply.response": CompanyWorkDoorReplyResponseSchema,
    "door.deny.request": CompanyWorkDoorDenyRequestSchema,
    "door.deny.response": CompanyWorkDoorDenyResponseSchema,
    "door.stop.request": CompanyWorkDoorStopRequestSchema,
    "door.stop.response": CompanyWorkDoorStopResponseSchema,
    "door.error.response": CompanyWorkDoorErrorResponseSchema,
    "boundary.rd7_refusal": CompanyWorkRd7BoundaryRefusalSchema,
  } as const;

  const validate = publishedValidators(companyWorkRoot);
  it("matches PINNED-SHA256 for all 3 frozen Phase 2 packs", () => {
    for (const dir of [companyWorkRoot, workRoute18Root, mobileApi17Root]) {
      const pinned = readFileSync(path.join(dir, "PINNED-SHA256"), "utf8").trim();
      expect(recomputePackPin(dir), dir).toBe(pinned);
    }
  });

  it("matches pack identity and agrees on EVERY wire & boundary fixture in spec/company-work/v1", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(COMPANY_WORK_CONTRACT);
    expect(contract.fixtures.length).toBe(168);

    let checked = 0;
    for (const fixture of contract.fixtures) {
      if (!fixture.message || fixture.message.startsWith("vector.")) continue;
      const schema = schemas[fixture.message as keyof typeof schemas];
      expect(schema, `missing Zod mirror for ${fixture.message}`).toBeDefined();
      const body = loadJson(companyWorkRoot, fixture.file);
      const name = Object.entries(protocol).find(([, value]) => value === schema)![0];
      expect(validate(name, body), `Ajv ${fixture.file}`).toBe(fixture.expect === "accept");
      const parsed = schema.safeParse(body);
      expect(parsed.success, `${fixture.file} (${fixture.message})`).toBe(fixture.expect === "accept");
      checked += 1;
    }
    expect(checked).toBe(153);

    // Every single one of the 28 §10.2 refusal codes has a committed fixture
    const platformErrorCodes = new Set(
      contract.fixtures
        .filter((f) => f.message === "platform.error.response" && f.expect === "accept")
        .map((f) => (loadJson(companyWorkRoot, f.file) as { error: string }).error),
    );
    expect([...platformErrorCodes].sort()).toEqual([...COMPANY_WORK_REFUSAL_CODES].sort());
    expect(Object.keys(COMPANY_WORK_REFUSAL_STATUS).length).toBe(28);

    // Every single one of the 15 Door refusal codes has a committed fixture
    const doorErrorCodes = new Set(
      contract.fixtures
        .filter((f) => f.message === "door.error.response" && f.expect === "accept")
        .map((f) => (loadJson(companyWorkRoot, f.file) as { error: string }).error),
    );
    expect([...doorErrorCodes].sort()).toEqual([...COMPANY_WORK_DOOR_REFUSAL_CODES].sort());
    expect(Object.keys(COMPANY_WORK_DOOR_REFUSAL_STATUS).length).toBe(15);
    const codes = loadJson(companyWorkRoot, "fixtures/vectors/refusal-codes.vectors.json");
    for (const [entries, statuses] of [[codes.platformAndGateway, COMPANY_WORK_REFUSAL_STATUS], [codes.door, COMPANY_WORK_DOOR_REFUSAL_STATUS]]) {
      expect(Object.fromEntries(entries.map((r: { code: string; status: number }) => [r.code, r.status]))).toEqual(statuses);
    }
  });

  it("rejects inconsistent signed bodies, authority, attribution and custody in both mirrors", () => {
    function reject(name: keyof typeof protocol, data: unknown) {
      const schema = protocol[name] as { safeParse(value: unknown): { success: boolean } };
      expect(schema.safeParse(data).success, "Zod " + name).toBe(false);
      expect(validate(name, data), "Ajv " + name).toBe(false);
    }
    const fixture = (file: string) => loadJson(companyWorkRoot, "fixtures/" + file + ".accept.json");
    const summary = fixture("platform/work-summary-owner.response");
    reject("CompanyWorkSummaryResponseSchema", { ...summary, callerRole: "member", callerAuthority: "reply" });
    reject("CompanyWorkSummaryResponseSchema", { ...summary, projectAccess: "none_for_you", callerAuthority: null });
    const sync = fixture("device/host-sync.request");
    reject("CompanyWorkHostSyncRequestSchema", { ...sync, lastAppliedSeq: Number.MAX_SAFE_INTEGER + 1 });
    reject("CompanyWorkHostSyncRequestSchema", { ...sync, lastAppliedSeq: sync.lastAppliedSeq + 1 });
    const statement = fixture("device/host-statement-set.request");
    statement.hostProof.proof.deviceServiceId = summary.companyId;
    reject("CompanyWorkHostStatementSetRequestSchema", statement);
    const ledger = fixture("platform/actions.response");
    ledger.actions[1].actorRef = ledger.actions[0].actorRef;
    reject("CompanyWorkActionsListResponseSchema", ledger);
    const reply = fixture("door/reply.request");
    reject("CompanyWorkDoorReplyRequestSchema", { ...reply, text: reply.text + "!" });
    reject("CompanyWorkDoorReplyRequestSchema", { ...reply, ticket: fixture("door/deny.request").ticket });
    reject("CompanyWorkDoorReplyRequestSchema", { ...reply, ticket: fixture("platform/assertion.response").assertion });
    const claims = fixture("assertion/ticket-reply-claims");
    claims.cnf.jwk.x = claims.cnf.jwk.y;
    reject("CompanyWorkTicketClaimsSchema", claims);
    const diff = fixture("door/diff.response");
    reject("CompanyWorkDiffResponseSchema", { ...diff, diffText: "é".repeat(diff.byteLength) });
    const floor = fixture("device/floor-read.response");
    reject("CompanyWorkFloorReadResponseSchema", { ...floor, acceptance: "current" });
    reject("CompanyWorkFloorReadResponseSchema", { ...floor, routeEpoch: 8, companyHost: true, acceptance: "current" });
    const erase = fixture("device/cleanup-receipt-erase.response");
    for (const dischargedTransitions of [[2], [3, 3], [3, 4]]) {
      reject("CompanyWorkCleanupReceiptResponseSchema", { ...erase, dischargedTransitions });
    }
    reject("CompanyWorkCleanupReceiptResponseSchema", { ...erase, confirmedAt: "2026-02-30T00:00:00Z" });
    expect(() => companyWorkCanonicalJson({ missing: undefined })).toThrow();
    expect(() => companyWorkCanonicalJson("\ud800")).toThrow();
  });

  it("verifies all canonical action byte vectors (§6.2), P-256 signatures, tampered cases, and G-ACP HOLD", () => {
    const vector = loadJson(companyWorkRoot, "fixtures/vectors/canonical-actions.vectors.json") as {
      gAcpDecision: typeof COMPANY_WORK_G_ACP_DECISION;
      publicKeys: Record<string, { spkiB64u: string; kid: string }>;
      cases: Array<{
        id: string;
        kind: CompanyWorkActionKind;
        enabled: boolean;
        refusalCode: string | null;
        refusalStatus: number | null;
        keyPurpose: "identity" | "approval";
        keyName: string;
        payload: Record<string, unknown>;
        canonicalBytesUtf8: string;
        canonicalBytesSha256: string;
        sig: string;
        tamperedSig: string;
        tamperedPayload: Record<string, unknown>;
      }>;
    };

    expect(vector.gAcpDecision).toEqual(COMPANY_WORK_G_ACP_DECISION);
    expect(vector.gAcpDecision.allowOnce).toBe(false);
    expect(vector.gAcpDecision.refusalCode).toBe("kind_not_enabled");
    expect(vector.gAcpDecision.refusalStatus).toBe(403);

    for (const [name, key] of Object.entries(vector.publicKeys)) {
      const spki = companyWorkDecodeBase64Url(key.spkiB64u);
      expect(spki, `spki decode ${name}`).not.toBeNull();
      expect(companyWorkKeyId(spki!)).toBe(key.kid);
    }

    for (const c of vector.cases) {
      const built = companyWorkActionBytes(c.kind, c.payload as never);
      expect(built.utf8, c.id).toBe(c.canonicalBytesUtf8);
      expect(built.sha256, c.id).toBe(c.canonicalBytesSha256);
      expect(built.enabled, c.id).toBe(c.enabled);
      expect((c.payload.client as { jkt: string }).jkt).toBe(vector.publicKeys[c.keyName]!.kid);

      const spkiBytes = companyWorkDecodeBase64Url(vector.publicKeys[c.keyName]!.spkiB64u)!;
      const pub = createPublicKey({ key: Buffer.from(spkiBytes), format: "der", type: "spki" });

      expect(
        verify("sha256", Buffer.from(built.bytes), { key: pub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.sig, "base64url")),
        `valid sig ${c.id}`,
      ).toBe(true);
      expect(
        verify("sha256", Buffer.from(built.bytes), { key: pub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.tamperedSig, "base64url")),
        `tampered sig ${c.id}`,
      ).toBe(false);

      const tamperedBuilt = companyWorkActionBytes(c.kind, c.tamperedPayload as never);
      expect(tamperedBuilt.sha256, `tampered payload digest ${c.id}`).not.toBe(c.canonicalBytesSha256);
      expect(
        verify("sha256", Buffer.from(tamperedBuilt.bytes), { key: pub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.sig, "base64url")),
        `sig fails on tampered payload ${c.id}`,
      ).toBe(false);
    }

    // Wrong keyPurpose (e.g. identity on AllowOnce, approval on Reply) must throw in serializer
    const allowCase = vector.cases.find((c) => c.kind === "AllowOnce")!;
    expect(() =>
      companyWorkActionBytes("AllowOnce", {
        ...allowCase.payload,
        client: { ...(allowCase.payload.client as Record<string, unknown>), keyPurpose: "identity" },
      } as never),
    ).toThrow();
    const replyCase = vector.cases.find((c) => c.kind === "Reply")!;
    expect(() =>
      companyWorkActionBytes("Reply", {
        ...replyCase.payload,
        client: { ...(replyCase.payload.client as Record<string, unknown>), keyPurpose: "approval" },
      } as never),
    ).toThrow();
  });

  it("verifies all 6 HostOp proof vectors (§6.4), wrong-Mac refusal, and 8 auxiliary signed domains", () => {
    const vector = loadJson(companyWorkRoot, "fixtures/vectors/host-proof.vectors.json") as {
      publicKeys: Record<string, { spkiB64u: string; kid: string; pem?: string }>;
      hostOpCases: Array<{
        id: string;
        op: string;
        keyName: string;
        wrongDeviceKeyName: string;
        payload: Record<string, unknown>;
        canonicalBytesUtf8: string;
        canonicalBytesSha256: string;
        sig: string;
        tamperedSig: string;
        wrongDeviceSig: string;
        tamperedPayload: Record<string, unknown>;
      }>;
      auxiliarySignedDomains: Array<{
        id: string;
        domain: CompanyWorkSignedDomain;
        keyName: string;
        environmentKeyName?: string;
        payload: Record<string, unknown>;
        canonicalBytesUtf8: string;
        canonicalBytesSha256: string;
        sig: string;
        tamperedSig: string;
        environmentSig?: string;
        tamperedEnvironmentSig?: string;
      }>;
    };

    expect(vector.hostOpCases.length).toBe(6);
    for (const c of vector.hostOpCases) {
      const built = companyWorkHostProofBytes(c.payload as never);
      expect(built.utf8, c.id).toBe(c.canonicalBytesUtf8);
      expect(built.sha256, c.id).toBe(c.canonicalBytesSha256);

      const hostPub = createPublicKey({
        key: Buffer.from(companyWorkDecodeBase64Url(vector.publicKeys[c.keyName]!.spkiB64u)!),
        format: "der",
        type: "spki",
      });
      const otherMacPub = createPublicKey({
        key: Buffer.from(companyWorkDecodeBase64Url(vector.publicKeys[c.wrongDeviceKeyName]!.spkiB64u)!),
        format: "der",
        type: "spki",
      });

      expect(verify("sha256", Buffer.from(built.bytes), { key: hostPub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.sig, "base64url")), c.id).toBe(true);
      expect(verify("sha256", Buffer.from(built.bytes), { key: hostPub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.tamperedSig, "base64url")), c.id).toBe(false);
      // Two Macs under one custodian: second Mac's signature is valid under its own key, NEVER under designated host key!
      expect(verify("sha256", Buffer.from(built.bytes), { key: hostPub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.wrongDeviceSig, "base64url")), `wrongMac rejected ${c.id}`).toBe(false);
      expect(verify("sha256", Buffer.from(built.bytes), { key: otherMacPub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.wrongDeviceSig, "base64url")), `wrongMac own key ${c.id}`).toBe(true);

      const tampered = companyWorkHostProofBytes(c.tamperedPayload as never);
      expect(verify("sha256", Buffer.from(tampered.bytes), { key: hostPub, dsaEncoding: "ieee-p1363" }, Buffer.from(c.sig, "base64url")), `tampered payload ${c.id}`).toBe(false);
    }

    for (const aux of vector.auxiliarySignedDomains) {
      const bytes = companyWorkSignedBytes(aux.domain, aux.payload);
      expect(Buffer.from(bytes).toString("utf8"), aux.id).toBe(aux.canonicalBytesUtf8);
      expect(companyWorkSha256Hex(bytes), aux.id).toBe(aux.canonicalBytesSha256);

      const pub = createPublicKey({
        key: Buffer.from(companyWorkDecodeBase64Url(vector.publicKeys[aux.keyName]!.spkiB64u)!),
        format: "der",
        type: "spki",
      });
      expect(verify("sha256", Buffer.from(bytes), { key: pub, dsaEncoding: "ieee-p1363" }, Buffer.from(aux.sig, "base64url")), aux.id).toBe(true);
      expect(verify("sha256", Buffer.from(bytes), { key: pub, dsaEncoding: "ieee-p1363" }, Buffer.from(aux.tamperedSig, "base64url")), aux.id).toBe(false);

      if (aux.environmentSig && aux.environmentKeyName) {
        const envPub = createPublicKey(vector.publicKeys[aux.environmentKeyName]!.pem!);
        const digest = createHash("sha256").update(Buffer.from(bytes)).digest();
        expect(verify(null, digest, envPub, Buffer.from(aux.environmentSig, "base64url")), `envSig ${aux.id}`).toBe(true);
        expect(verify(null, digest, envPub, Buffer.from(aux.tamperedEnvironmentSig!, "base64url")), `tampered envSig ${aux.id}`).toBe(false);
      }
    }

    expect(companyWorkHomeDirSlug("c4444444-4444-4444-8444-444444444444")).toMatch(/^[0-9a-f]{12}$/);
  });

  it("verifies Ed25519 read assertions & tickets, strict zero-skew-past-exp (§6.1), and B6 cross-surface isolation", () => {
    const vector = loadJson(companyWorkRoot, "fixtures/vectors/assertion-ticket-conformance.vectors.json") as {
      jwks: { keys: Array<{ kty: string; crv: string; x: string; kid: string; alg: string; use: string }> };
      signedValidJwts: Array<{ id: string; purpose: string; jwt: string; expected: Record<string, unknown> }>;
      readConformanceMatrix: Array<{
        id: string;
        expect: "accept" | "reject";
        expectedReason: string | null;
        platformNowSeconds: number;
        lastSyncAgeSeconds: number | null;
        header: unknown;
        claims: unknown;
      }>;
    };

    expect(CompanyWorkJwksResponseSchema.safeParse(vector.jwks).success).toBe(true);
    const jwk = vector.jwks.keys[0]!;
    const pub = createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x: jwk.x }, format: "jwk" });

    for (const entry of vector.signedValidJwts) {
      const [hB64, pB64, sB64] = entry.jwt.split(".") as [string, string, string];
      expect(verify(null, Buffer.from(`${hB64}.${pB64}`), pub, Buffer.from(sB64, "base64url")), entry.id).toBe(true);
      const header = JSON.parse(Buffer.from(hB64, "base64url").toString("utf8"));
      const claims = JSON.parse(Buffer.from(pB64, "base64url").toString("utf8"));
      expect(claims).toEqual(entry.expected);
      expect(header.kid).toBe(jwk.kid);
      expect(WorkPhoneAssertionHeaderSchema.safeParse(header).success).toBe(false);
      expect(WorkPhoneAssertionClaimsSchema.safeParse(claims).success).toBe(false);
      expect(CompanyWorkJwtHeaderSchema.safeParse(header).success).toBe(true);
      if (entry.purpose === "read") {
        expect(CompanyWorkReadAssertionClaimsSchema.safeParse(claims).success).toBe(true);
      } else {
        expect(CompanyWorkTicketClaimsSchema.safeParse(claims).success).toBe(true);
        const request = loadJson(companyWorkRoot, "fixtures/door/" + entry.purpose.toLowerCase() + ".request.accept.json");
        expect(request.ticket).toBe(entry.jwt);
        const action = companyWorkActionBytes(claims.purpose, request.action);
        expect(action.sha256).toBe(claims.act.digest);
        const key = createPublicKey({ key: claims.cnf.jwk, format: "jwk" });
        expect(companyWorkKeyId(key.export({ type: "spki", format: "der" }))).toBe(claims.cnf.jkt);
        expect(verify("sha256", action.bytes, { key, dsaEncoding: "ieee-p1363" }, Buffer.from(request.sig, "base64url"))).toBe(true);
      }
    }

    const phone = path.join(repoRoot, "spec/work-phone/v1/fixtures/assertion");
    expect(CompanyWorkJwtHeaderSchema.safeParse(loadJson(phone, "header.accept.json")).success).toBe(false);
    expect(CompanyWorkReadAssertionClaimsSchema.safeParse(loadJson(phone, "claims-read.accept.json")).success).toBe(false);
    const baseCtx: Omit<CompanyWorkReadAssertionContext, "platformNowSeconds" | "lastSyncAgeSeconds"> = {
      expectedIssuer: "https://api.atum.test",
      expectedCompany: "c1111111-1111-4111-8111-111111111111",
      expectedHostId: "c5555555-5555-4555-8555-555555555551",
      expectedHostEpoch: 3,
      expectedHostLink: 12,
      expectedEnv: "c7777777-7777-4777-8777-777777777777",
      syncedDesignationId: "c3333333-3333-4333-8333-333333333333",
      syncedDesignationEpoch: 2,
      syncedAgen: 5,
    };

    const first = vector.readConformanceMatrix[0]!;
    for (const clock of [{ lastSyncAgeSeconds: NaN }, { platformNowSeconds: NaN }, { syncedAgen: NaN }]) {
      expect(checkCompanyWorkReadAssertionConformance(first.header, first.claims, {
        ...baseCtx, platformNowSeconds: first.platformNowSeconds, lastSyncAgeSeconds: 0, ...clock,
      }).ok).toBe(false);
    }
    for (const row of vector.readConformanceMatrix) {
      const result = checkCompanyWorkReadAssertionConformance(row.header, row.claims, {
        ...baseCtx,
        platformNowSeconds: row.platformNowSeconds,
        lastSyncAgeSeconds: row.lastSyncAgeSeconds,
      });
      if (row.expect === "accept") {
        expect(result.ok, row.id).toBe(true);
      } else {
        expect(result.ok, row.id).toBe(false);
        if (!result.ok) {
          expect(result.reason, row.id).toBe(row.expectedReason);
        }
      }
    }
  });

  it("verifies full §5.3 role & permission matrix (approve inert = reply in v1) and B4 boundary fixtures", () => {
    const matrix = loadJson(companyWorkRoot, "fixtures/vectors/role-permission-matrix.vectors.json") as {
      approveInertInV1: boolean;
      gAcpAllowOnceEnabled: boolean;
      cases: Array<{
        callerId: string;
        caller: CompanyWorkCallerProfile;
        action: CompanyWorkMatrixAction;
        allowed: boolean;
        reason?: string;
        effectiveAuthority?: string | null;
      }>;
    };

    expect(matrix.approveInertInV1).toBe(true);
    expect(matrix.gAcpAllowOnceEnabled).toBe(false);
    expect(matrix.cases.length).toBe(11 * 15);

    expect(new Set(matrix.cases.map((row) => row.callerId)).size).toBe(11);
    expect(new Set(matrix.cases.map((row) => row.action))).toEqual(new Set(COMPANY_WORK_MATRIX_ACTIONS));
    expect(new Set(matrix.cases.map((row) => row.callerId + ":" + row.action)).size).toBe(165);
    for (const row of matrix.cases) {
      const verdict = evaluateCompanyWorkMatrixAction(row.caller, row.action);
      expect(verdict.allowed, `${row.callerId} x ${row.action}`).toBe(row.allowed);
      if (!verdict.allowed) {
        expect(verdict.reason, `${row.callerId} x ${row.action}`).toBe(row.reason);
      } else {
        expect(verdict.effectiveAuthority, `${row.callerId} x ${row.action}`).toBe(row.effectiveAuthority);
      }
    }

    // Verify B4 RD-7 refusal fixtures + R4-2 rollout exemptions
    const b4Host = loadJson(companyWorkRoot, "fixtures/boundary/b4-rd7-refuses-company-host.accept.json");
    const b4Proj = loadJson(companyWorkRoot, "fixtures/boundary/b4-rd7-refuses-claimed-project.accept.json");
    expect(CompanyWorkRd7BoundaryRefusalSchema.safeParse(b4Host).success).toBe(true);
    expect(CompanyWorkRd7BoundaryRefusalSchema.safeParse(b4Proj).success).toBe(true);
    expect(COMPANY_WORK_ROLLOUT_EXEMPT_OPS).toContain("work_floor_read");
    expect(COMPANY_WORK_ROLLOUT_EXEMPT_OPS).toContain("company_work_cleanup_claim");
    expect(COMPANY_WORK_ROLLOUT_EXEMPT_OPS).toContain("company_work_cleanup_receipt");
    expect(COMPANY_WORK_ROLLOUT_EXEMPT_OPS).toContain("company_work_cleanup_status");
  });
});

describe("atum.mobile-native-api/1.7 frozen pack & F-1..F-4 freeze comparison vectors", () => {
  const contract = loadJson(mobileApi17Root, "contract.json") as {
    contract_id: string;
    version: string;
    fixtures: PackFixture[];
  };

  it("matches pack identity, validates fixtures, and verifies F-1..F-4 capability precedence & byte-identity", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(COMPANY_WORK_MOBILE_NATIVE_API_CONTRACT);
    expect(contract.fixtures.length).toBe(9);

    for (const fixture of contract.fixtures) {
      if (fixture.message === "company_capabilities.work.response") {
        const body = loadJson(mobileApi17Root, fixture.file);
        expect(CompanyWorkCapabilitiesResponseSchema.safeParse(body).success, fixture.file).toBe(
          fixture.expect === "accept",
        );
      }
    }

    const vector = loadJson(mobileApi17Root, "fixtures/vectors/company-capabilities-f1-f4.vectors.json") as {
      cases: Array<{
        id: string;
        companyWorkHeader: string | null;
        companyInvitesHeader: string | null;
        wireHeader: string | null;
        flagEnabled: boolean;
        memberships: Record<string, { entitled: boolean; enabled: boolean; lookupFailed?: boolean }>;
        outcome: "legacy_unchanged" | "company_work" | "conflict_400";
        status: number;
        body: Record<string, unknown> | null;
        compactJsonSha256: string | null;
        byteIdenticalTo: string | null;
      }>;
    };

    const digests = new Map<string, string>();
    for (const c of vector.cases) {
      const evaluated = evaluateCompanyCapabilitiesProfile({
        companyWorkHeader: c.companyWorkHeader,
        companyInvitesHeader: c.companyInvitesHeader,
        wireHeader: c.wireHeader,
        flagEnabled: c.flagEnabled,
        memberships: c.memberships,
      });
      expect(evaluated.kind, c.id).toBe(c.outcome);
      if (evaluated.kind === "legacy_unchanged") {
        expect(c.body).not.toBeNull();
        const digest = companyWorkSha256Hex(JSON.stringify(c.body));
        expect(digest).toBe(c.compactJsonSha256);
        digests.set(c.id, digest);
      } else if (evaluated.kind === "company_work") {
        expect(evaluated.body, c.id).toEqual(c.body);
        const d = companyWorkSha256Hex(JSON.stringify(evaluated.body));
        expect(d, c.id).toBe(c.compactJsonSha256);
        digests.set(c.id, d);
      } else if (evaluated.kind === "conflict_400") {
        expect(evaluated.status, c.id).toBe(400);
        const body = { error: evaluated.error };
        expect(body, c.id).toEqual(c.body);
        const d = companyWorkSha256Hex(JSON.stringify(body));
        expect(d, c.id).toBe(c.compactJsonSha256);
        digests.set(c.id, d);
      }
    }

    for (const c of vector.cases) {
      if (c.byteIdenticalTo) {
        expect(digests.get(c.id), `${c.id} === ${c.byteIdenticalTo}`).toBe(digests.get(c.byteIdenticalTo));
      }
    }
  });
});

describe("atum.work-route/1.8 frozen pack mirror (11 operations + Atum-Work-Floor: 1 refusal)", () => {
  const contract = loadJson(workRoute18Root, "contract.json") as {
    contract_id: string;
    version: string;
    fixtures: PackFixture[];
  };

  it("keeps the 384 inherited fixtures byte-identical and validates R4-1 / R4-2 with their context", () => {
    const base = path.join(repoRoot, "spec/work-route/v1.7");
    const inherited = loadJson(base, "contract.json").fixtures as PackFixture[];
    expect(inherited).toHaveLength(384);
    for (const { file } of inherited) {
      expect(readFileSync(path.join(workRoute18Root, file)).equals(readFileSync(path.join(base, file))), file).toBe(true);
    }
    const validate = publishedValidators(workRoute18Root);
    const cases = loadJson(workRoute18Root, "amendment-cases.json");
    expect(cases).toHaveLength(6);
    for (const { id, schema, data, valid } of cases) expect(validate(schema, data), id).toBe(valid);
  });

  it("matches pack identity and agrees on EVERY added 1.8 fixture in Zod AND published Ajv 2020 schemas.json", () => {
    expect(`${contract.contract_id}/${contract.version}`).toBe(COMPANY_WORK_WORK_ROUTE_CONTRACT);
    const added = contract.fixtures.filter((f) => f.file.startsWith("fixtures/1.8/"));
    expect(added.length).toBe(39);

    const schemas = {
      "work.1.8.floor_read.request": CompanyWorkFloorReadRequestSchema,
      "work.1.8.floor_read.response": CompanyWorkFloorReadResponseSchema,
      "work.1.8.personal_floor_refusal.response": CompanyWorkPersonalFloorRefusalResponseSchema,
      "work.1.8.company_host_designate.request": CompanyWorkHostDesignateRequestSchema,
      "work.1.8.company_host_designate.response": CompanyWorkHostDesignateResponseSchema,
      "work.1.8.company_host_statement_set.request": CompanyWorkHostStatementSetRequestSchema,
      "work.1.8.company_host_statement_set.response": CompanyWorkHostStatementSetResponseSchema,
      "work.1.8.company_host_sync.request": CompanyWorkHostSyncRequestSchema,
      "work.1.8.company_host_sync.response": CompanyWorkHostSyncResponseSchema,
      "work.1.8.company_ticket_redeem.request": CompanyWorkTicketRedeemRequestSchema,
      "work.1.8.company_ticket_redeem.response": CompanyWorkTicketRedeemResponseSchema,
      "work.1.8.company_ticket_settle.request": CompanyWorkTicketSettleRequestSchema,
      "work.1.8.company_ticket_settle.response": CompanyWorkTicketSettleResponseSchema,
      "work.1.8.company_run_open.request": CompanyWorkRunOpenRequestSchema,
      "work.1.8.company_run_open.response": CompanyWorkRunOpenResponseSchema,
      "work.1.8.company_run_close.request": CompanyWorkRunCloseRequestSchema,
      "work.1.8.company_run_close.response": CompanyWorkRunCloseResponseSchema,
      "work.1.8.company_cleanup_claim.request": CompanyWorkCleanupClaimRequestSchema,
      "work.1.8.company_cleanup_claim.response": CompanyWorkCleanupClaimResponseSchema,
      "work.1.8.company_cleanup_receipt.request": CompanyWorkCleanupReceiptRequestSchema,
      "work.1.8.company_cleanup_receipt.response": CompanyWorkCleanupReceiptResponseSchema,
      "work.1.8.company_cleanup_status.request": CompanyWorkCleanupStatusRequestSchema,
      "work.1.8.company_cleanup_status.response": CompanyWorkCleanupStatusResponseSchema,
    } as const;

    const jsonSchemas = loadJson(workRoute18Root, "schemas.json") as Record<string, Record<string, unknown>>;
    const rootRequire = createRequire(path.join(repoRoot, "package.json"));
    const Ajv2020 = rootRequire("ajv/dist/2020") as new (opts: Record<string, unknown>) => {
      addKeyword: (def: Record<string, unknown>) => unknown;
      compile: (schema: Record<string, unknown>) => (data: unknown) => boolean;
    };
    const ajv = new Ajv2020({ strict: true, allErrors: true });
    ajv.addKeyword({ keyword: "x-atum-invariants", validate: evaluateCompanyWorkSchemaInvariants });
    const msgToSchemaName: Record<keyof typeof schemas, string> = {
      "work.1.8.floor_read.request": "CompanyWorkFloorReadRequestSchema",
      "work.1.8.floor_read.response": "CompanyWorkFloorReadResponseSchema",
      "work.1.8.personal_floor_refusal.response": "CompanyWorkPersonalFloorRefusalResponseSchema",
      "work.1.8.company_host_designate.request": "CompanyWorkHostDesignateRequestSchema",
      "work.1.8.company_host_designate.response": "CompanyWorkHostDesignateResponseSchema",
      "work.1.8.company_host_statement_set.request": "CompanyWorkHostStatementSetRequestSchema",
      "work.1.8.company_host_statement_set.response": "CompanyWorkHostStatementSetResponseSchema",
      "work.1.8.company_host_sync.request": "CompanyWorkHostSyncRequestSchema",
      "work.1.8.company_host_sync.response": "CompanyWorkHostSyncResponseSchema",
      "work.1.8.company_ticket_redeem.request": "CompanyWorkTicketRedeemRequestSchema",
      "work.1.8.company_ticket_redeem.response": "CompanyWorkTicketRedeemResponseSchema",
      "work.1.8.company_ticket_settle.request": "CompanyWorkTicketSettleRequestSchema",
      "work.1.8.company_ticket_settle.response": "CompanyWorkTicketSettleResponseSchema",
      "work.1.8.company_run_open.request": "CompanyWorkRunOpenRequestSchema",
      "work.1.8.company_run_open.response": "CompanyWorkRunOpenResponseSchema",
      "work.1.8.company_run_close.request": "CompanyWorkRunCloseRequestSchema",
      "work.1.8.company_run_close.response": "CompanyWorkRunCloseResponseSchema",
      "work.1.8.company_cleanup_claim.request": "CompanyWorkCleanupClaimRequestSchema",
      "work.1.8.company_cleanup_claim.response": "CompanyWorkCleanupClaimResponseSchema",
      "work.1.8.company_cleanup_receipt.request": "CompanyWorkCleanupReceiptRequestSchema",
      "work.1.8.company_cleanup_receipt.response": "CompanyWorkCleanupReceiptResponseSchema",
      "work.1.8.company_cleanup_status.request": "CompanyWorkCleanupStatusRequestSchema",
      "work.1.8.company_cleanup_status.response": "CompanyWorkCleanupStatusResponseSchema",
    };

    for (const fixture of added) {
      const msg = fixture.message as keyof typeof schemas;
      const schema = schemas[msg];
      expect(schema, `missing Zod mirror for ${fixture.message}`).toBeDefined();
      const body = loadJson(workRoute18Root, fixture.file);
      expect(schema.safeParse(body).success, `Zod ${fixture.file}`).toBe(fixture.expect === "accept");

      const jsonSchema = jsonSchemas[msgToSchemaName[msg]];
      expect(jsonSchema, `missing schemas.json entry for ${msg}`).toBeDefined();
      const validateAjv = ajv.compile(jsonSchema!);
      expect(Boolean(validateAjv(body)), `Ajv 2020 ${fixture.file}`).toBe(fixture.expect === "accept");
    }

    // Explicitly verify standalone CompanyWorkHostStatementSchema lifetime bounds in Zod + Ajv 2020
    const stmtSetAccept = loadJson(workRoute18Root, "fixtures/1.8/company-host-statement-set.request.accept.json") as {
      statement: { issuedAt: number; expiresAt: number };
    };
    const validateStmtAjv = ajv.compile(jsonSchemas.CompanyWorkHostStatementSchema!);
    for (const [delta, shouldAccept] of [
      [1, true],
      [900_000, true],
      [0, false],
      [-1, false],
      [900_001, false],
    ] as const) {
      const stmt = { ...stmtSetAccept.statement, expiresAt: stmtSetAccept.statement.issuedAt + delta };
      expect(CompanyWorkHostStatementSchema.safeParse(stmt).success, `Zod stmt delta=${delta}`).toBe(shouldAccept);
      expect(Boolean(validateStmtAjv(stmt)), `Ajv stmt delta=${delta}`).toBe(shouldAccept);
    }

    // Explicitly verify wrong hostProof.proof.op is rejected in BOTH Zod and Ajv 2020 across all 6 host-proof ops
    const hostProofChecks: Array<[keyof typeof schemas, string, string]> = [
      ["work.1.8.company_host_statement_set.request", "fixtures/1.8/company-host-statement-set.request.accept.json", "company_work_host_sync"],
      ["work.1.8.company_host_sync.request", "fixtures/1.8/company-host-sync.request.accept.json", "company_work_run_open"],
      ["work.1.8.company_ticket_redeem.request", "fixtures/1.8/company-ticket-redeem.request.accept.json", "company_work_ticket_settle"],
      ["work.1.8.company_ticket_settle.request", "fixtures/1.8/company-ticket-settle.request.accept.json", "company_work_ticket_redeem"],
      ["work.1.8.company_run_open.request", "fixtures/1.8/company-run-open.request.accept.json", "company_work_run_close"],
      ["work.1.8.company_run_close.request", "fixtures/1.8/company-run-close.request.accept.json", "company_work_run_open"],
    ];
    for (const [msg, file, wrongOp] of hostProofChecks) {
      const body = loadJson(workRoute18Root, file) as { hostProof: { proof: Record<string, unknown>; signature: string } };
      const mutated = { ...body, hostProof: { ...body.hostProof, proof: { ...body.hostProof.proof, op: wrongOp } } };
      expect(schemas[msg].safeParse(mutated).success, `Zod wrong op ${msg}`).toBe(false);
      const validateAjv = ajv.compile(jsonSchemas[msgToSchemaName[msg]]!);
      expect(Boolean(validateAjv(mutated)), `Ajv wrong op ${msg}`).toBe(false);
      const altered = { ...body, hostProof: { ...body.hostProof, proof: { ...body.hostProof.proof, bodySha256: "0".repeat(64) } } };
      expect(schemas[msg].safeParse(altered).success, msg).toBe(false);
      expect(validateAjv(altered), msg).toBe(false);
    }
  });
});
