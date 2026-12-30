// @vitest-environment node
import { createHash, createPublicKey, generateKeyPairSync, randomBytes, sign, verify } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  COMPANY_WORK_CAPABILITY_HEADER,
  COMPANY_WORK_CONTRACT,
  COMPANY_WORK_CONTRACT_HEADER,
  COMPANY_WORK_FLOOR_HEADER,
  COMPANY_WORK_REFUSAL_STATUS,
  CompanyWorkCapabilitiesResponseSchema,
  CompanyWorkJwksResponseSchema,
  CompanyWorkReadAssertionClaimsSchema,
  CompanyWorkTicketClaimsSchema,
  checkCompanyWorkReadAssertionConformance,
  companyWorkActionBytes,
  companyWorkCanonicalJson,
  companyWorkHostProofBytes,
  companyWorkKeyId,
  companyWorkSha256Hex,
  companyWorkSignedBytes,
  type CompanyWorkRefusalCode,
} from "@atum/protocol";
import { companyWorkAssertionSigner } from "../atum-company-work-assertion.ts";
import {
  companyWorkErrorResponse,
  matrixCompanyWork,
  verifyCompanyWorkEnvironmentSignature,
  verifyCompanyWorkHostProofSignature,
  verifyCompanyWorkP256RawBytes,
  verifyCompanyWorkP256Signature,
} from "../company-work.ts";
import { matrixDeviceServices } from "../device-services.ts";
import { domainRpcError } from "../domain-rpc-error.ts";
import { matrixCompanyWorkspace } from "../matrix-company-workspace.ts";
import type { DomainIdentity, Rpc } from "../matrix-authority.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../../../..");

function loadJson(relPath: string): any {
  return JSON.parse(readFileSync(path.join(REPO_ROOT, relPath), "utf8"));
}

function makeEd25519Env() {
  const kp = generateKeyPairSync("ed25519");
  const pkcs8Der = kp.privateKey.export({ format: "der", type: "pkcs8" });
  const rawSeed = pkcs8Der.subarray(pkcs8Der.length - 32);
  const spkiDer = kp.publicKey.export({ format: "der", type: "spki" });
  const kid = createHash("sha256").update(spkiDer).digest("base64url");
  return {
    env: {
      ATUM_COMPANY_WORK_ASSERTION_PRIVATE_KEY: rawSeed.toString("base64url"),
      ATUM_COMPANY_WORK_ASSERTION_KEY_ID: kid,
      ATUM_COMPANY_WORK_ASSERTION_ISSUER: "https://api.atum.test",
    },
    publicKey: kp.publicKey,
    kid,
  };
}

function makeP256KeyPair() {
  const kp = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const spkiDer = kp.publicKey.export({ format: "der", type: "spki" });
  return {
    privateKey: kp.privateKey,
    publicKey: kp.publicKey,
    spkiB64u: spkiDer.toString("base64url"),
    keyId: companyWorkKeyId(new Uint8Array(spkiDer)),
    signBytes(bytes: Uint8Array): string {
      return sign("sha256", Buffer.from(bytes), {
        key: kp.privateKey,
        dsaEncoding: "ieee-p1363",
      }).toString("base64url");
    },
  };
}

function makeEnvEd25519KeyPair() {
  const kp = generateKeyPairSync("ed25519");
  const pem = (kp.publicKey.export({ format: "pem", type: "spki" }) as string).trim();
  const sha256 = companyWorkSha256Hex(pem);
  return {
    privateKey: kp.privateKey,
    publicKey: kp.publicKey,
    pem,
    sha256,
    signStatement(statement: unknown): string {
      const digest = createHash("sha256")
        .update(companyWorkSignedBytes("HostStatement", statement))
        .digest();
      return sign(null, digest, kp.privateKey).toString("base64url");
    },
  };
}

function verifyEd25519Jwt(jwt: string, publicKey: ReturnType<typeof createPublicKey>) {
  const parts = jwt.split(".");
  expect(parts).toHaveLength(3);
  const [headerB64, claimsB64, sigB64] = parts as [string, string, string];
  const ok = verify(
    null,
    Buffer.from(`${headerB64}.${claimsB64}`, "utf8"),
    publicKey,
    Buffer.from(sigB64, "base64url"),
  );
  expect(ok).toBe(true);
  return {
    header: JSON.parse(Buffer.from(headerB64, "base64url").toString("utf8")),
    claims: JSON.parse(Buffer.from(claimsB64, "base64url").toString("utf8")),
  };
}

const COMPANY_ID = "c1111111-1111-4111-8111-111111111111";
const COMPANY_ID_2 = "c1111111-1111-4111-8111-111111111112";
const PROJECT_ID = "c2222222-2222-4222-8222-222222222222";
const DESIGNATION_ID = "c3333333-3333-4333-8333-333333333333";
const HOME_ID = "c4444444-4444-4444-8444-444444444444";
const HOST_DEVICE_ID = "c5555555-5555-4555-8555-555555555551";
const CLIENT_DEVICE_ID = "c6666666-6666-4666-8666-666666666661";
const PHONE_ID = "c6666666-6666-4666-8666-666666666662";
const ENV_ID = "c7777777-7777-4777-8777-777777777777";
const OWNER_PRINCIPAL = "15100000-0000-4000-8000-000000000001";
const MEMBER_REF = "mref_alice_company_work_test_00000000000001";
const TICKET_ID = "cb111111-1111-4111-8111-111111111111";
const ACTION_ID = "ca111111-1111-4111-8111-111111111111";
const MESSAGE_ID = "cc111111-1111-4111-8111-111111111111";
const RESERVATION_ID = "cf111111-1111-4111-8111-111111111111";
const CLAIM_ID = "cf222222-2222-4222-8222-222222222222";
const REQUEST_ID = "ce111111-1111-4111-8111-111111111111";
const NOW_SEC = 1797200000;
const NOW_MS = NOW_SEC * 1000;

afterEach(() => {
  vi.unstubAllEnvs();
});

describe("Company Work Ed25519 signer & public JWKS (B6 isolation)", () => {
  it("exposes valid Ed25519 JWKS, mints 60s read assertions (0s skew past exp) & 120s action tickets, and fails closed when misconfigured", () => {
    const { env, publicKey, kid } = makeEd25519Env();
    const signer = companyWorkAssertionSigner(env);
    expect(signer.kid).toBe(kid);
    expect(CompanyWorkJwksResponseSchema.parse(signer.jwks).keys).toHaveLength(1);

    // Fail closed when env missing or kid mismatched
    expect(() => companyWorkAssertionSigner({})).toThrow("company_work_signer_unavailable");
    expect(() =>
      companyWorkAssertionSigner({ ...env, ATUM_COMPANY_WORK_ASSERTION_KEY_ID: "wrong" }),
    ).toThrow("company_work_signer_unavailable");
    expect(() =>
      companyWorkAssertionSigner({ ...env, ATUM_COMPANY_WORK_ASSERTION_ISSUER: "http://insecure.test" }),
    ).toThrow("company_work_policy_unavailable");

    const clientKey = makeP256KeyPair();
    const minted = signer.mintReadAssertion(
      {
        memberRef: MEMBER_REF,
        company: COMPANY_ID,
        cgen: 41,
        inc: 3,
        host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
        designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
        env: ENV_ID,
        authority: "reply",
        client: { kind: "desktop", id: CLIENT_DEVICE_ID, epoch: 4, jkt: clientKey.keyId },
      },
      NOW_SEC,
    );
    expect(minted.expiresAt).toBe(NOW_SEC + 60);
    const decoded = verifyEd25519Jwt(minted.assertion, publicKey);
    expect(decoded.header).toEqual({ alg: "EdDSA", typ: "atum-company-work+jwt", kid });
    const parsedClaims = CompanyWorkReadAssertionClaimsSchema.parse(decoded.claims);
    expect(parsedClaims.space).toBe("company");
    expect(parsedClaims.sub).toBe(MEMBER_REF);
    expect(JSON.stringify(decoded.claims)).not.toContain(OWNER_PRINCIPAL);

    const baseCtx = {
      expectedIssuer: "https://api.atum.test",
      expectedCompany: COMPANY_ID,
      expectedHostId: HOST_DEVICE_ID,
      expectedHostEpoch: 3,
      expectedHostLink: 12,
      expectedEnv: ENV_ID,
      syncedDesignationId: DESIGNATION_ID,
      syncedDesignationEpoch: 2,
      syncedAgen: 5,
      lastSyncAgeSeconds: 10,
    };
    expect(
      checkCompanyWorkReadAssertionConformance(decoded.header, decoded.claims, {
        ...baseCtx,
        platformNowSeconds: NOW_SEC + 59,
      }),
    ).toMatchObject({ ok: true });
    // Zero clock skew past exp: exact exp is rejected as expired
    expect(
      checkCompanyWorkReadAssertionConformance(decoded.header, decoded.claims, {
        ...baseCtx,
        platformNowSeconds: NOW_SEC + 60,
      }),
    ).toEqual({ ok: false, reason: "expired" });
  });
});

describe("Golden cross-language signed byte vectors (spec/company-work/v1)", () => {
  it("verifies every canonical action vector (Reply, Deny, Stop) and rejects tampered sigs/payloads", () => {
    const vectors = loadJson("spec/company-work/v1/fixtures/vectors/canonical-actions.vectors.json");
    for (const c of vectors.cases) {
      const spki = vectors.publicKeys[c.keyName].spkiB64u;
      const computed = companyWorkActionBytes(c.kind, c.payload);
      expect(computed.utf8, c.id).toBe(c.canonicalBytesUtf8);
      expect(computed.sha256, c.id).toBe(c.canonicalBytesSha256);
      expect(computed.enabled, c.id).toBe(c.enabled);
      expect(verifyCompanyWorkP256RawBytes(spki, computed.bytes, c.sig), `${c.id} valid`).toBe(true);
      expect(verifyCompanyWorkP256RawBytes(spki, computed.bytes, c.tamperedSig), `${c.id} tamperedSig`).toBe(false);
      const tamperedBytes = companyWorkActionBytes(c.kind, c.tamperedPayload).bytes;
      expect(verifyCompanyWorkP256RawBytes(spki, tamperedBytes, c.sig), `${c.id} tamperedPayload`).toBe(false);
    }
  });

  it("verifies every HostOp & auxiliary domain vector (MintRequest, DesignateRequest, HostStatement, CleanupClaim, CleanupReceipt)", () => {
    const vectors = loadJson("spec/company-work/v1/fixtures/vectors/host-proof.vectors.json");
    for (const c of vectors.hostOpCases) {
      const hostSpki = vectors.publicKeys[c.keyName].spkiB64u;
      const otherSpki = vectors.publicKeys[c.wrongDeviceKeyName].spkiB64u;
      const bodyDigest = companyWorkSha256Hex(companyWorkCanonicalJson(c.body));
      expect(bodyDigest, `${c.id} bodySha256`).toBe(c.payload.bodySha256);
      expect(verifyCompanyWorkHostProofSignature(hostSpki, c.payload, c.sig), `${c.id} valid`).toBe(true);
      expect(verifyCompanyWorkHostProofSignature(hostSpki, c.payload, c.tamperedSig), `${c.id} tamperedSig`).toBe(false);
      expect(verifyCompanyWorkHostProofSignature(hostSpki, c.tamperedPayload, c.sig), `${c.id} tamperedPayload`).toBe(false);
      expect(verifyCompanyWorkHostProofSignature(hostSpki, c.payload, c.wrongDeviceSig), `${c.id} wrongDeviceSig`).toBe(false);
      expect(verifyCompanyWorkHostProofSignature(otherSpki, c.payload, c.sig), `${c.id} otherKey`).toBe(false);
    }
    for (const aux of vectors.auxiliarySignedDomains) {
      const spki = vectors.publicKeys[aux.keyName].spkiB64u;
      expect(verifyCompanyWorkP256Signature(spki, aux.domain, aux.payload, aux.sig), `${aux.id} valid`).toBe(true);
      expect(verifyCompanyWorkP256Signature(spki, aux.domain, aux.payload, aux.tamperedSig), `${aux.id} tampered`).toBe(false);
      if (aux.domain === "HostStatement") {
        expect(
          verifyCompanyWorkEnvironmentSignature(aux.payload.environmentKeyPem, aux.payload, aux.environmentSig),
          "envSig valid",
        ).toBe(true);
        expect(
          verifyCompanyWorkEnvironmentSignature(aux.payload.environmentKeyPem, aux.payload, aux.tamperedEnvironmentSig),
          "envSig tampered",
        ).toBe(false);
      }
    }
  });
});

describe("All 28 §10.2 refusal codes map to exact contract HTTP statuses", () => {
  it("matches every platformAndGateway vector in refusal-codes.vectors.json", async () => {
    const vectors = loadJson("spec/company-work/v1/fixtures/vectors/refusal-codes.vectors.json");
    expect(vectors.platformAndGateway).toHaveLength(28);
    for (const entry of vectors.platformAndGateway as Array<{ code: CompanyWorkRefusalCode; status: number }>) {
      expect(COMPANY_WORK_REFUSAL_STATUS[entry.code], entry.code).toBe(entry.status);
      const res = companyWorkErrorResponse(
        entry.code,
        entry.code === "fresh_acceptance_required" ? { minimumAcceptanceEpoch: 8 } : undefined,
      );
      expect(res.status, entry.code).toBe(entry.status);
      expect(res.headers.get("cache-control")).toBe("no-store");
      const json = await res.json();
      if (entry.code === "fresh_acceptance_required") {
        expect(json).toEqual({
          error: "fresh_acceptance_required",
          details: { reason: "fresh_acceptance_required", minimumAcceptanceEpoch: 8 },
        });
      } else {
        expect(json).toEqual({ error: entry.code });
      }
    }
  });
});

describe("Teammate routes (/api/matrix/v1/companies/{companyId}/work/**)", () => {
  const config = {
    issuer: "https://mas.example/",
    nativeClientId: "desktop-native",
    iosDomainClientId: "ios-domain",
    iosCombinedClientId: "ios-combined",
  };
  const mas = {
    introspect: async () => ({
      active: true,
      token_type: "access_token",
      scope: "openid",
      client_id: "desktop-native",
      sub: "mas-alice",
      exp: Math.floor(Date.now() / 1000) + 600,
      nbf: Math.floor(Date.now() / 1000) - 10,
      iss: config.issuer,
    }),
  };

  function makeReq(
    urlPath: string,
    method: string,
    body?: unknown,
    headers: Record<string, string> = {},
  ) {
    return new Request(`https://api.atum.test${urlPath}`, {
      method,
      headers: {
        authorization: "Bearer alice-access-token",
        [COMPANY_WORK_CONTRACT_HEADER]: "1",
        ...(body !== undefined ? { "content-type": "application/json" } : {}),
        ...headers,
      },
      ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
    });
  }

  it("handles all 9 teammate endpoints, enforces G-ACP HOLD (AllowOnce/Answer -> 403 kind_not_enabled), and verifies P-256 + Ed25519 seam", async () => {
    const { env, publicKey } = makeEd25519Env();
    const signer = companyWorkAssertionSigner(env);
    const desktopKey = makeP256KeyPair();
    const phoneKey = makeP256KeyPair();
    const rpcCalls: Array<{ name: string; args: Record<string, unknown> }> = [];

    const rpc: Rpc = async (name, args) => {
      rpcCalls.push({ name, args });
      if (name === "matrix_resolve_principal") return { principal: OWNER_PRINCIPAL };
      if (name === "roster_policy_effective") return { audience: "internal" };
      if (name === "work_phone_device_identity") {
        return args.p_device_service === CLIENT_DEVICE_ID
          ? {
              deviceServiceId: CLIENT_DEVICE_ID,
              enrollmentEpoch: 4,
              identityKey: desktopKey.spkiB64u,
              identityKeyId: desktopKey.keyId,
              state: "active",
            }
          : null;
      }
      if (name === "work_phone_registration") {
        return args.p_phone_id === PHONE_ID
          ? {
              phoneId: PHONE_ID,
              epoch: 1,
              state: "active",
              identityKey: phoneKey.spkiB64u,
              identityKeyId: phoneKey.keyId,
              approvalKey: phoneKey.spkiB64u,
              approvalKeyId: phoneKey.keyId,
            }
          : null;
      }
      if (name === "company_work_read") {
        return {
          ok: true,
          companyId: COMPANY_ID,
          contract: COMPANY_WORK_CONTRACT,
          workEnabled: true,
          allowOnce: false,
          callerRole: "owner",
          callerAuthority: "approve",
          projectAccess: "on_project",
          spend: { state: "on", fundingEnabled: true, payerStopped: false },
          host: {
            designationId: DESIGNATION_ID,
            designationEpoch: 2,
            agen: 5,
            homeId: HOME_ID,
            companyProjectId: PROJECT_ID,
            projectName: "Platform Core",
            state: "active",
            suspendReason: null,
            eraseAuthorized: false,
            memberAuthority: "reply",
            lastSyncAt: "2026-12-14T01:00:00Z",
            online: true,
            endpoint: "https://cw-host-a.work-tunnel.atum.test",
          },
        };
      }
      if (name === "company_work_configure") {
        return { ok: true, companyId: COMPANY_ID, enabled: args.p_enabled, revision: 2, setAt: "2026-12-14T01:00:00Z" };
      }
      if (name === "company_work_set_authority") {
        return {
          ok: true,
          designationId: DESIGNATION_ID,
          designationEpoch: 2,
          agen: 6,
          memberAuthority: args.p_member_authority,
          updatedAt: "2026-12-14T01:00:00Z",
        };
      }
      if (name === "company_work_host_release") {
        return {
          ok: true,
          designationId: DESIGNATION_ID,
          designationEpoch: 2,
          state: "released",
          transition: 2,
          cleanupKind: "seal",
          releasedAt: "2026-12-14T01:00:00Z",
        };
      }
      if (name === "company_work_host_abandon") {
        return {
          ok: true,
          designationId: DESIGNATION_ID,
          designationEpoch: 2,
          state: "abandoned",
          eraseAuthorized: true,
          transition: 2,
          cleanupKind: "erase",
          abandonedAt: "2026-12-14T01:00:00Z",
        };
      }
      if (name === "company_work_host_erase_request") {
        return {
          ok: true,
          designationId: DESIGNATION_ID,
          designationEpoch: 2,
          state: "released",
          eraseAuthorized: true,
          eraseAuthorizedAt: "2026-12-14T01:00:00Z",
          transition: 2,
          cleanupKind: "erase",
        };
      }
      if (name === "company_work_directory") {
        return {
          ok: true,
          companyId: COMPANY_ID,
          thread: "thr_company_01",
          actions: [
            {
              ticketId: TICKET_ID,
              actionId: ACTION_ID,
              kind: "Reply",
              actorRef: null,
              actorErased: true,
              role: "member",
              authority: "reply",
              clientKind: "desktop",
              state: "redeemed",
              issuedAt: "2026-12-14T01:00:00Z",
              redeemedAt: "2026-12-14T01:00:01Z",
              settledAt: "2026-12-14T01:00:02Z",
              hostReportedOutcome: "started",
              hostReportedAt: "2026-12-14T01:00:02Z",
            },
          ],
        };
      }
      if (name === "company_work_mint_check") {
        const isPhone = args.p_client === PHONE_ID;
        return {
          ok: true,
          sub: MEMBER_REF,
          role: "owner",
          authority: "approve",
          company: COMPANY_ID,
          cgen: 41,
          inc: 3,
          host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
          designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
          env: ENV_ID,
          client: {
            kind: isPhone ? "ios" : "desktop",
            id: args.p_client,
            epoch: args.p_client_epoch,
            jkt: args.p_verified_key_id,
          },
          endpoint: "https://cw-host-a.work-tunnel.atum.test",
          serverTime: NOW_SEC,
        };
      }
      if (name === "company_work_ticket_issue") {
        return {
          ok: true,
          ticketId: TICKET_ID,
          actionId: (args.p_action as { actionId: string }).actionId,
          kind: args.p_kind,
          digest: args.p_digest,
          issuedAt: NOW_SEC,
          expiresAt: NOW_SEC + 120,
          stampedAt: "2026-12-14T01:00:00Z",
          actor: { ref: MEMBER_REF, role: "owner", authority: "approve" },
          company: COMPANY_ID,
          cgen: 41,
          inc: 3,
          host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
          designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
          env: ENV_ID,
          client: {
            kind: "desktop",
            id: CLIENT_DEVICE_ID,
            epoch: 4,
            keyPurpose: "identity",
            jkt: desktopKey.keyId,
          },
          endpoint: "https://cw-host-a.work-tunnel.atum.test",
        };
      }
      throw new Error(`unexpected rpc ${name}`);
    };

    const handler = matrixCompanyWork(config, mas, rpc, {
      enabled: () => true,
      targetAudience: () => "internal",
      signer: () => signer,
      allowedEndpointSuffixes: () => [".atum.test"],
      nowMs: () => NOW_MS,
      checkRateLimit: async () => ({ allowed: true }),
    });

    // 1. GET /work
    const summaryRes = await handler(makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work`, "GET"), {
      kind: "summary",
      companyId: COMPANY_ID,
    });
    expect(summaryRes.status).toBe(200);
    expect((await summaryRes.json()).allowOnce).toBe(false);

    // 2. PUT /work/settings
    const settingsRes = await handler(
      makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/settings`, "PUT", { enabled: true }),
      { kind: "settings", companyId: COMPANY_ID },
    );
    expect(settingsRes.status).toBe(200);
    expect((await settingsRes.json()).enabled).toBe(true);

    // 3. PATCH /work/host (`approve` is stored and inert = `reply`)
    const authRes = await handler(
      makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/host`, "PATCH", { memberAuthority: "approve" }),
      { kind: "host-authority", companyId: COMPANY_ID },
    );
    expect(authRes.status).toBe(200);
    expect((await authRes.json()).memberAuthority).toBe("approve");

    // 4. DELETE /work/host
    const releaseRes = await handler(makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/host`, "DELETE"), {
      kind: "host-release",
      companyId: COMPANY_ID,
    });
    expect(releaseRes.status).toBe(200);
    expect((await releaseRes.json()).cleanupKind).toBe("seal");

    // 5. POST /work/host/abandon
    const abandonRes = await handler(
      makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/host/abandon`, "POST", { designationId: DESIGNATION_ID }),
      { kind: "host-abandon", companyId: COMPANY_ID },
    );
    expect(abandonRes.status).toBe(200);
    expect((await abandonRes.json()).state).toBe("abandoned");

    // 6. POST /work/host/erase
    const eraseRes = await handler(
      makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/host/erase`, "POST", { designationId: DESIGNATION_ID }),
      { kind: "host-erase", companyId: COMPANY_ID },
    );
    expect(eraseRes.status).toBe(200);
    expect((await eraseRes.json()).eraseAuthorized).toBe(true);

    // 7. POST /work/assertion (both Desktop & iOS phone work!)
    for (const [clientId, epoch, kp, expectedKind] of [
      [CLIENT_DEVICE_ID, 4, desktopKey, "desktop"],
      [PHONE_ID, 1, phoneKey, "ios"],
    ] as const) {
      const mintBody = {
        company: COMPANY_ID,
        designation: DESIGNATION_ID,
        client: { id: clientId, epoch },
        iat: NOW_SEC,
        nonce: "Y3dfbm9uY2VfbWludF8wMDAx",
      };
      const sig = kp.signBytes(companyWorkSignedBytes("MintRequest", mintBody));
      const mintRes = await handler(
        makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/assertion`, "POST", { body: mintBody, sig }),
        { kind: "assertion", companyId: COMPANY_ID },
      );
      expect(mintRes.status, expectedKind).toBe(200);
      const minted = await mintRes.json();
      const verified = verifyEd25519Jwt(minted.assertion, publicKey);
      expect(verified.claims.client.kind).toBe(expectedKind);
      expect(verified.claims.sub).toBe(MEMBER_REF);
    }

    // 8. POST /work/tickets: Reply succeeds with embedded JWK; AllowOnce & Answer refused 403 kind_not_enabled!
    const replyAction = {
      actionId: ACTION_ID,
      company: COMPANY_ID,
      designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
      host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
      env: ENV_ID,
      cgen: 41,
      inc: 3,
      client: { id: CLIENT_DEVICE_ID, epoch: 4, keyPurpose: "identity" as const, jkt: desktopKey.keyId },
      thread: "thr_company_01",
      messageId: MESSAGE_ID,
      textSha256: companyWorkSha256Hex("Run tests"),
      iat: NOW_SEC,
      exp: NOW_SEC + 120,
    };
    const replyBytes = companyWorkActionBytes("Reply", replyAction);
    const replySig = desktopKey.signBytes(replyBytes.bytes);
    const ticketRes = await handler(
      makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/tickets`, "POST", {
        kind: "Reply",
        action: replyAction,
        sig: replySig,
      }),
      { kind: "tickets", companyId: COMPANY_ID },
    );
    expect(ticketRes.status).toBe(200);
    const issued = await ticketRes.json();
    const verifiedTicket = verifyEd25519Jwt(issued.ticket, publicKey);
    const parsedTicket = CompanyWorkTicketClaimsSchema.parse(verifiedTicket.claims);
    expect(parsedTicket.purpose).toBe("Reply");
    expect(parsedTicket.act.digest).toBe(replyBytes.sha256);
    expect(parsedTicket.cnf.jkt).toBe(desktopKey.keyId);

    // G-ACP HOLD: AllowOnce & Answer -> 403 kind_not_enabled
    for (const reservedKind of ["AllowOnce", "Answer"] as const) {
      const reservedRes = await handler(
        makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/tickets`, "POST", {
          kind: reservedKind,
          action: {},
          sig: replySig,
        }),
        { kind: "tickets", companyId: COMPANY_ID },
      );
      expect(reservedRes.status, reservedKind).toBe(403);
      expect(await reservedRes.json()).toEqual({ error: "kind_not_enabled" });
    }

    // 9. GET /work/actions?thread=thr_company_01 (erased actor has null actorRef, zero principal leak)
    const actionsRes = await handler(
      makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/actions?thread=thr_company_01`, "GET"),
      { kind: "actions", companyId: COMPANY_ID },
    );
    expect(actionsRes.status).toBe(200);
    const actionsBody = await actionsRes.json();
    expect(actionsBody.actions[0].actorRef).toBeNull();
    expect(actionsBody.actions[0].actorErased).toBe(true);
    expect(JSON.stringify(actionsBody)).not.toContain(OWNER_PRINCIPAL);

    // Rate limited -> 429 rate_limited
    const limitedHandler = matrixCompanyWork(config, mas, rpc, {
      enabled: () => true,
      targetAudience: () => "internal",
      checkRateLimit: async () => ({ allowed: false, retryAfterSeconds: 42 }),
    });
    const limitedRes = await limitedHandler(makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work`, "GET"), {
      kind: "summary",
      companyId: COMPANY_ID,
    });
    expect(limitedRes.status).toBe(429);
    expect(limitedRes.headers.get("retry-after")).toBe("42");
    expect(await limitedRes.json()).toEqual({ error: "rate_limited" });
  });
});

describe("Standalone Atum-Company-Work: 1 capability profile & F-1..F-4 legacy byte parity", () => {
  const owner: DomainIdentity = {
    issuer: "https://mas.example/",
    subject: "mas-alice",
    principal: OWNER_PRINCIPAL,
  };

  it.each(["single_rpc", "42883", "PGRST202"] as const)(
    "matches every frozen F-1..F-4 comparison vector byte-for-byte with zero new lookups on legacy paths (%s)",
    async (mode) => {
    const vectors = loadJson("spec/mobile-native-api/v1.7/fixtures/vectors/company-capabilities-f1-f4.vectors.json");
    for (const c of vectors.cases) {
      vi.stubEnv("ATUM_COMPANY_WORK_ENABLED", c.flagEnabled ? "true" : "false");
      vi.stubEnv("ATUM_COMPANY_WORK_AUDIENCE", "internal");
      const rpcCalls: string[] = [];
      const rpc: Rpc = async (name, args) => {
        rpcCalls.push(name);
        if (name === "company_work_capabilities_list") {
          if (mode !== "single_rpc") {
            throw Object.assign(new Error("missing rpc"), { code: mode });
          }
          const allUnentitled = Object.values(c.memberships).every((m: any) => m === null || m.entitled === false);
          return {
            audience: allUnentitled ? "public" : "internal",
            companies: Object.entries(c.memberships).map(([id, entry]: [string, any]) =>
              !entry || entry.lookupFailed
                ? { companyId: id, lookupFailed: true }
                : { companyId: id, workEnabled: entry.enabled },
            ),
          };
        }
        if (name === "roster_policy_effective") {
          const allUnentitled = Object.values(c.memberships).every((m: any) => m === null || m.entitled === false);
          return { audience: allUnentitled ? "public" : "internal" };
        }
        if (name === "company_workspace_command" && args.p_operation === "list") {
          return {
            schemaVersion: 1,
            companies: Object.keys(c.memberships).map((id) => ({
              id,
              displayName: `Company ${id.slice(-1)}`,
              role: "admin",
              authorityGeneration: 1,
            })),
            invitations: [],
          };
        }
        if (name === "company_work_read") {
          const entry = c.memberships[args.p_company as string];
          if (!entry || entry.lookupFailed) {
            throw new Error("lookup_failed");
          }
          return { ok: true, workEnabled: entry.enabled };
        }
        throw new Error(`unexpected rpc ${name}`);
      };

      const workspace = matrixCompanyWorkspace(
        rpc,
        true,
        true,
        undefined,
        undefined,
        undefined,
        undefined,
        {
          adminEnabled: () => true,
          channelAdmissionSupported: () => true,
          companyConversationsSupported: () => true,
          channelAdmissionEnabled: () => true,
          companyConversationsEnabled: () => false,
          roomControllerReady: () => true,
          inviteLinkPepper: () => "test-pepper-at-least-32-characters-long",
          inviteLinkOrigin: () => "https://atumplatform.com",
          emailInvitations: {
            enabled: () => true,
            deliveryConfigured: () => true,
            autoClaimState: () => "verification_required",
          } as never,
        },
      );

      const headers: Record<string, string> = {};
      if (c.companyWorkHeader !== null) headers[COMPANY_WORK_CAPABILITY_HEADER] = c.companyWorkHeader;
      if (c.companyInvitesHeader !== null) headers["Atum-Company-Invites"] = c.companyInvitesHeader;
      if (c.wireHeader !== null) headers["Atum-Company-Wire"] = c.wireHeader;

      const req = new Request("https://api.atum.test/api/matrix/v1/company-capabilities", {
        method: "GET",
        headers,
      });
      const res = await workspace(owner, req, { kind: "company", action: "company-capabilities" });
      expect(res.status, `${mode}:${c.id}`).toBe(c.status);
      const rawText = await res.text();
      if (c.outcome === "legacy_unchanged") {
        expect(rpcCalls, `${mode}:${c.id} must make zero DB calls`).toEqual([]);
        expect(companyWorkSha256Hex(rawText), `${mode}:${c.id} exact legacy SHA-256`).toBe(c.compactJsonSha256);
      } else if (c.outcome === "conflict_400") {
        expect(rpcCalls, `${mode}:${c.id} conflict makes zero DB calls`).toEqual([]);
        expect(companyWorkSha256Hex(rawText), `${mode}:${c.id} exact conflict SHA-256`).toBe(c.compactJsonSha256);
      } else {
        const parsed = CompanyWorkCapabilitiesResponseSchema.parse(JSON.parse(rawText));
        if (!c.flagEnabled) {
          expect(rpcCalls, `${mode}:${c.id} flag-off makes zero DB calls`).toEqual([]);
          expect(parsed).toEqual({ schemaVersion: 1, companies: {} });
        } else {
          if (mode === "single_rpc") {
            expect(rpcCalls, `${c.id} collapses 2+N RPCs to 1`).toEqual(["company_work_capabilities_list"]);
          } else {
            expect(rpcCalls[0], `${mode}:${c.id} tries 0679 first`).toBe("company_work_capabilities_list");
            expect(rpcCalls[1], `${mode}:${c.id} falls back to roster_policy_effective`).toBe("roster_policy_effective");
          }
          if (c.id === "F-3-partial-entitlement-lookup-failure") {
            expect(parsed.companies[COMPANY_ID]).toEqual({
              contract: COMPANY_WORK_CONTRACT,
              entitled: true,
              enabled: true,
              allowOnce: false,
            });
            expect(parsed.companies[COMPANY_ID_2]).toBeUndefined();
          } else if (c.id === "F-3-missing-entitlement") {
            expect(parsed).toEqual({ schemaVersion: 1, companies: {} });
          } else {
            expect(parsed.companies[COMPANY_ID]?.allowOnce).toBe(false);
          }
        }
      }
    }
  });

  it("does not fall back to legacy RPCs on genuine non-42883/PGRST202 errors in company_work_capabilities_list", async () => {
    vi.stubEnv("ATUM_COMPANY_WORK_ENABLED", "true");
    vi.stubEnv("ATUM_COMPANY_WORK_AUDIENCE", "internal");
    const rpcCalls: string[] = [];
    const rpc: Rpc = async (name) => {
      rpcCalls.push(name);
      throw new Error("db_outage");
    };
    const workspace = matrixCompanyWorkspace(rpc, true, true);
    const req = new Request("https://api.atum.test/api/matrix/v1/company-capabilities", {
      method: "GET",
      headers: { [COMPANY_WORK_CAPABILITY_HEADER]: "1" },
    });
    const res = await workspace(owner, req, { kind: "company", action: "company-capabilities" });
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ schemaVersion: 1, companies: {} });
    expect(rpcCalls).toEqual(["company_work_capabilities_list"]);
  });
});

describe("11 Device-Services POST operations (spec/work-route/v1.8) + Atum-Work-Floor: 1 refusal mapping", () => {
  const owner: DomainIdentity = {
    issuer: "https://mas.example/",
    subject: "mas-owner",
    principal: OWNER_PRINCIPAL,
  };

  function makeSignedHostProof(
    hostKey: ReturnType<typeof makeP256KeyPair>,
    op: string,
    bodyWithoutProof: Record<string, unknown>,
    overrides: Partial<{ nonce: string; iat: number; bodySha256: string }> = {},
  ) {
    const proof = {
      op,
      deviceServiceId: HOST_DEVICE_ID,
      enrollmentEpoch: 3,
      designation: { id: DESIGNATION_ID, epoch: 2 },
      linkEpoch: 12,
      bodySha256: overrides.bodySha256 ?? companyWorkSha256Hex(companyWorkCanonicalJson(bodyWithoutProof)),
      nonce: overrides.nonce ?? "Y3dfaG9zdG9wX25vbmNlXzAw1",
      iat: overrides.iat ?? Math.floor(Date.now() / 1000),
    };
    const { bytes } = companyWorkHostProofBytes(proof as never);
    return {
      proof,
      signature: hostKey.signBytes(bytes),
    };
  }

  function postDeviceServices(
    handler: ReturnType<typeof matrixDeviceServices>,
    body: Record<string, unknown>,
    headers: Record<string, string> = {},
  ) {
    return handler(
      owner,
      new Request("https://api.atum.test/api/matrix/v1/device-services", {
        method: "POST",
        headers: { "content-type": "application/json", ...headers },
        body: JSON.stringify(body),
      }),
      "device-services",
    );
  }

  it("handles all 11 operations, enforces rollout exemptions (work_floor_read + 3 cleanup + run_close), and rejects tampered host proofs with 401 bad_host_proof", async () => {
    const hostKey = makeP256KeyPair();
    const otherMacKey = makeP256KeyPair();
    const claimantKey = makeP256KeyPair();
    const envKey = makeEnvEd25519KeyPair();
    const seenNonces = new Set<string>();

    const rpc: Rpc = async (name, args) => {
      if (name === "roster_policy_effective") return { audience: "internal" };
      if (name === "device_services_list") {
        return {
          deviceServices: [
            { deviceServiceId: HOST_DEVICE_ID, state: "active" },
            { deviceServiceId: CLIENT_DEVICE_ID, state: "active" },
          ],
        };
      }
      if (name === "work_phone_device_identity") {
        if (args.p_device_service === HOST_DEVICE_ID) {
          return {
            deviceServiceId: HOST_DEVICE_ID,
            enrollmentEpoch: 3,
            identityKey: hostKey.spkiB64u,
            identityKeyId: hostKey.keyId,
            state: "active",
          };
        }
        if (args.p_device_service === CLIENT_DEVICE_ID) {
          return {
            deviceServiceId: CLIENT_DEVICE_ID,
            enrollmentEpoch: 2,
            identityKey: claimantKey.spkiB64u,
            identityKeyId: claimantKey.keyId,
            state: "active",
          };
        }
        return null;
      }
      if (name === "work_floor_read") {
        return {
          deviceServiceId: args.p_device_service,
          routeEpoch: 7,
          minimumAcceptanceEpoch: 8,
          acceptance: "none",
          cutoffPending: false,
          companyHost: false,
        };
      }
      if (name === "company_work_host_designate") {
        return {
          ok: true,
          designation: {
            id: DESIGNATION_ID,
            epoch: 2,
            agen: 1,
            homeId: HOME_ID,
            company: COMPANY_ID,
            companyProject: PROJECT_ID,
            state: "active",
            memberAuthority: "reply",
          },
          resumed: false,
          recordedAt: "2026-12-14T01:00:00Z",
        };
      }
      if (
        [
          "company_work_statement_set",
          "company_work_host_sync",
          "company_work_ticket_redeem",
          "company_work_ticket_settle",
          "company_work_run_open",
          "company_work_run_close",
        ].includes(name)
      ) {
        const nonce = (args.p_proof as { nonce: string }).nonce;
        if (seenNonces.has(nonce)) {
          return { ok: false, error: "bad_host_proof" };
        }
        seenNonces.add(nonce);
      }
      if (name === "company_work_statement_set") {
        const st = args.p_statement as { expiresAt: number };
        return {
          ok: true,
          designationId: DESIGNATION_ID,
          designationEpoch: 2,
          deviceServiceId: HOST_DEVICE_ID,
          enrollmentEpoch: 3,
          environmentId: ENV_ID,
          expiresAt: st.expiresAt,
          recordedAt: Date.now(),
        };
      }
      if (name === "company_work_host_sync") {
        return {
          ok: true,
          designation: { id: DESIGNATION_ID, epoch: 2, state: "active", suspendReason: null },
          agen: 5,
          switchRevision: 1,
          fundingState: "available",
          changes: [],
          serverTime: Math.floor(Date.now() / 1000),
        };
      }
      if (name === "company_work_ticket_redeem") {
        return {
          ok: true,
          outcome: "redeemed",
          ticketId: TICKET_ID,
          actionId: ACTION_ID,
          kind: "Reply",
          actor: { ref: MEMBER_REF, role: "member", authority: "reply" },
          redeemedAt: "2026-12-14T01:00:01Z",
        };
      }
      if (name === "company_work_ticket_settle") {
        return {
          ok: true,
          ticketId: TICKET_ID,
          settled: true,
          settledAt: "2026-12-14T01:00:05Z",
          hostReportedOutcome: "started",
          hostReportedAt: "2026-12-14T01:00:05Z",
        };
      }
      if (name === "company_work_run_open") {
        return {
          ok: true,
          reservationId: RESERVATION_ID,
          ceilingMicroProtons: 500000,
          state: "open",
          grant: "g".repeat(43),
          grantGeneration: 1,
          expiresAt: "2026-12-15T01:00:00Z",
        };
      }
      if (name === "company_work_run_close") {
        return {
          ok: true,
          reservationId: RESERVATION_ID,
          state: "settled",
          callDeadline: "2026-12-14T01:10:00Z",
          chargedMicroProtons: 12000,
          releasedMicroProtons: 488000,
          settledAt: "2026-12-14T01:01:00Z",
        };
      }
      if (name === "company_work_cleanup_claim") {
        return {
          ok: true,
          claimId: CLAIM_ID,
          homeId: HOME_ID,
          designation: DESIGNATION_ID,
          transition: 3,
          kind: "erase",
          eraseAuthorized: true,
          state: "claimed",
          claimedAt: "2026-12-14T01:00:00Z",
        };
      }
      if (name === "company_work_cleanup_receipt") {
        expect(args.p_verified_key_id).toBe(claimantKey.keyId);
        return {
          ok: true,
          claimId: CLAIM_ID,
          homeId: HOME_ID,
          designation: DESIGNATION_ID,
          transition: 3,
          kind: "erase",
          result: "erased",
          custodyReleased: true,
          dischargedTransitions: [2, 3],
          confirmedAt: "2026-12-14T01:00:10Z",
        };
      }
      if (name === "company_work_cleanup_status") {
        return {
          ok: true,
          homeId: HOME_ID,
          status: "erase_required",
          pendingTransition: 3,
          pendingKind: "erase",
        };
      }
      throw new Error(`unexpected rpc ${name}`);
    };

    const handler = matrixDeviceServices(rpc, {
      open: () => true,
      mas: () => ({}) as never,
    });

    vi.stubEnv("ATUM_COMPANY_WORK_ENDPOINT_SUFFIXES", ".atum.test");

    // ── Rollout flag OFF: exempt operations STILL succeed, non-exempt refuse 403 capability_off! ──
    vi.stubEnv("ATUM_COMPANY_WORK_ENABLED", "false");

    // 1. work_floor_read (R4-2 exempt)
    const floorRes = await postDeviceServices(handler, {
      operation: "work_floor_read",
      deviceServiceId: HOST_DEVICE_ID,
    });
    expect(floorRes.status).toBe(200);
    expect((await floorRes.json()).minimumAcceptanceEpoch).toBe(8);

    // 9. company_work_cleanup_claim (exempt)
    const nowSec = Math.floor(Date.now() / 1000);
    const claimPayload = {
      homeId: HOME_ID,
      designation: DESIGNATION_ID,
      transition: 3,
      kind: "erase" as const,
      claimant: { deviceServiceId: CLIENT_DEVICE_ID, enrollmentEpoch: 2 },
      nonce: "Y3dfbm9uY2VfZXJhc2VfMDAx",
      iat: nowSec,
    };
    const claimRes = await postDeviceServices(handler, {
      operation: "company_work_cleanup_claim",
      claim: claimPayload,
      signature: claimantKey.signBytes(companyWorkSignedBytes("CleanupClaim", claimPayload)),
    });
    expect(claimRes.status).toBe(200);
    expect((await claimRes.json()).eraseAuthorized).toBe(true);

    // 10. company_work_cleanup_receipt (exempt)
    const receiptPayload = {
      claimId: CLAIM_ID,
      homeId: HOME_ID,
      designation: DESIGNATION_ID,
      transition: 3,
      kind: "erase" as const,
      result: "erased" as const,
      digest: companyWorkSha256Hex("erased-home"),
      iat: nowSec,
    };
    const receiptRes = await postDeviceServices(handler, {
      operation: "company_work_cleanup_receipt",
      receipt: receiptPayload,
      signature: claimantKey.signBytes(companyWorkSignedBytes("CleanupReceipt", receiptPayload)),
    });
    expect(receiptRes.status).toBe(200);
    expect((await receiptRes.json()).custodyReleased).toBe(true);

    // 11. company_work_cleanup_status (exempt)
    const statusRes = await postDeviceServices(handler, {
      operation: "company_work_cleanup_status",
      homeId: HOME_ID,
    });
    expect(statusRes.status).toBe(200);
    expect((await statusRes.json()).status).toBe("erase_required");

    // 8. company_work_run_close (exempt: settling already-open run works with flag off!)
    const closeBody = { reservationId: RESERVATION_ID, reason: "completed" as const };
    const closeRes = await postDeviceServices(handler, {
      operation: "company_work_run_close",
      ...closeBody,
      hostProof: makeSignedHostProof(hostKey, "company_work_run_close", closeBody, {
        nonce: "Y3dfaG9zdG9wX2Nsb3NlXzAw1",
      }),
    });
    expect(closeRes.status).toBe(200);
    expect((await closeRes.json()).state).toBe("settled");

    // Non-exempt op with flag OFF -> 403 capability_off
    const syncBody = { linkEpoch: 12, lastAppliedSeq: 0 };
    const offRes = await postDeviceServices(handler, {
      operation: "company_work_host_sync",
      ...syncBody,
      hostProof: makeSignedHostProof(hostKey, "company_work_host_sync", syncBody, {
        nonce: "Y3dfaG9zdG9wX29mZl8wMDAx",
      }),
    });
    expect(offRes.status).toBe(403);
    expect(await offRes.json()).toEqual({ error: "capability_off" });

    // ── Rollout flag ON: exercise remaining ops + host proof tampering/replay ──
    vi.stubEnv("ATUM_COMPANY_WORK_ENABLED", "true");

    // 2. company_work_host_designate
    const designatePayload = {
      requestId: REQUEST_ID,
      company: COMPANY_ID,
      companyProject: PROJECT_ID,
      deviceServiceId: HOST_DEVICE_ID,
      enrollmentEpoch: 3,
      environmentId: ENV_ID,
      environmentKeySha256: envKey.sha256,
      workProjectId: "proj_company_01",
      workspaceDigest: companyWorkSha256Hex("workspace"),
      rootDigest: companyWorkSha256Hex("root"),
      homeId: HOME_ID,
      resume: null,
      custodyAttestation: "dedicated_account_single_project" as const,
      nonce: "Y3dfbm9uY2VfZGVzaWdfMDAx",
      iat: nowSec,
    };
    const designateRes = await postDeviceServices(handler, {
      operation: "company_work_host_designate",
      request: designatePayload,
      signature: hostKey.signBytes(companyWorkSignedBytes("DesignateRequest", designatePayload)),
    });
    expect(designateRes.status).toBe(200);
    expect((await designateRes.json()).designation.state).toBe("active");

    // 3. company_work_host_statement_set
    const nowMs = Date.now();
    const statement = {
      deviceServiceId: HOST_DEVICE_ID,
      enrollmentEpoch: 3,
      company: COMPANY_ID,
      designation: { id: DESIGNATION_ID, epoch: 2 },
      linkEpoch: 12,
      environmentId: ENV_ID,
      environmentKeyPem: envKey.pem,
      endpoint: "https://cw-host-a.work-tunnel.atum.test",
      doorContract: COMPANY_WORK_CONTRACT,
      homeId: HOME_ID,
      rootDigest: companyWorkSha256Hex("root"),
      profileDigest: companyWorkSha256Hex("profile"),
      custodyAttestation: "dedicated_account_single_project" as const,
      issuedAt: nowMs - 1000,
      expiresAt: nowMs + 899_000,
    };
    const stmtBody = {
      statement,
      ttlMs: 900_000,
      signature: hostKey.signBytes(companyWorkSignedBytes("HostStatement", statement)),
      environmentSig: envKey.signStatement(statement),
    };
    const stmtRes = await postDeviceServices(handler, {
      operation: "company_work_host_statement_set",
      ...stmtBody,
      hostProof: makeSignedHostProof(hostKey, "company_work_host_statement_set", stmtBody, {
        nonce: "Y3dfaG9zdG9wX3N0bXRfMDAx",
      }),
    });
    expect(stmtRes.status).toBe(200);

    // 4. company_work_host_sync + replay protection + tampered body + wrong Mac
    const syncProof = makeSignedHostProof(hostKey, "company_work_host_sync", syncBody, {
      nonce: "Y3dfaG9zdG9wX3N5bmNfMDAx",
    });
    const syncRes = await postDeviceServices(handler, {
      operation: "company_work_host_sync",
      ...syncBody,
      hostProof: syncProof,
    });
    expect(syncRes.status).toBe(200);

    // Replay same nonce -> 401 bad_host_proof
    const replayRes = await postDeviceServices(handler, {
      operation: "company_work_host_sync",
      ...syncBody,
      hostProof: syncProof,
    });
    expect(replayRes.status).toBe(401);
    expect(await replayRes.json()).toEqual({ error: "bad_host_proof" });

    // Tampered body (bodySha256 mismatch) -> 401 bad_host_proof
    const tamperedBodyRes = await postDeviceServices(handler, {
      operation: "company_work_host_sync",
      linkEpoch: 12,
      lastAppliedSeq: 99,
      hostProof: makeSignedHostProof(hostKey, "company_work_host_sync", syncBody, {
        nonce: "Y3dfaG9zdG9wX3RhbXBlcl8x",
      }),
    });
    expect(tamperedBodyRes.status).toBe(401);
    expect(await tamperedBodyRes.json()).toEqual({ error: "bad_host_proof" });

    // Wrong Mac signing -> 401 bad_host_proof
    const wrongMacRes = await postDeviceServices(handler, {
      operation: "company_work_host_sync",
      ...syncBody,
      hostProof: makeSignedHostProof(otherMacKey, "company_work_host_sync", syncBody, {
        nonce: "Y3dfaG9zdG9wX3dyb25nXzAx",
      }),
    });
    expect(wrongMacRes.status).toBe(401);
    expect(await wrongMacRes.json()).toEqual({ error: "bad_host_proof" });

    // 5. company_work_ticket_redeem
    const redeemBody = {
      ticketId: TICKET_ID,
      actionDigest: companyWorkSha256Hex("action"),
      recover: false,
    };
    const redeemRes = await postDeviceServices(handler, {
      operation: "company_work_ticket_redeem",
      ...redeemBody,
      hostProof: makeSignedHostProof(hostKey, "company_work_ticket_redeem", redeemBody, {
        nonce: "Y3dfaG9zdG9wX3JlZGVlbV8x",
      }),
    });
    expect(redeemRes.status).toBe(200);
    expect((await redeemRes.json()).outcome).toBe("redeemed");

    // 6. company_work_ticket_settle
    const settleBody = {
      ticketId: TICKET_ID,
      hostReportedOutcome: "started" as const,
      hostReportedAt: "2026-12-14T01:00:05Z",
    };
    const settleRes = await postDeviceServices(handler, {
      operation: "company_work_ticket_settle",
      ...settleBody,
      hostProof: makeSignedHostProof(hostKey, "company_work_ticket_settle", settleBody, {
        nonce: "Y3dfaG9zdG9wX3NldHRsZV8x",
      }),
    });
    expect(settleRes.status).toBe(200);
    expect((await settleRes.json()).settled).toBe(true);

    // 7. company_work_run_open
    const runOpenBody = {
      thread: "thr_company_01",
      run: "run_cw_01",
      origin: { kind: "ticket" as const, ticketId: TICKET_ID },
      ceilingMicroProtons: 500000,
    };
    const runOpenRes = await postDeviceServices(handler, {
      operation: "company_work_run_open",
      ...runOpenBody,
      hostProof: makeSignedHostProof(hostKey, "company_work_run_open", runOpenBody, {
        nonce: "Y3dfaG9zdG9wX3J1bl9vcGVu",
      }),
    });
    expect(runOpenRes.status).toBe(200);
    expect((await runOpenRes.json()).state).toBe("open");
  });

  it.each([
    ["matrix_denied", 403, "authority_denied"],
    ["matrix_invalid", 400, "bad_signature"],
    ["matrix_conflict", 409, "stale_binding"],
    ["unknown", 503, "unavailable"],
  ] as const)("returns the Company Work refusal envelope for a thrown %s RPC error", async (message, status, code) => {
    const handler = matrixDeviceServices(async (name) => {
      throw domainRpcError(name, { message });
    }, { open: () => true, mas: () => ({}) as never });
    const response = await postDeviceServices(handler, { operation: "company_work_cleanup_status", homeId: HOME_ID });
    expect(response.status).toBe(status);
    expect(await response.json()).toEqual({ error: code });
  });

  it("maps 0646 floor refusal hint to 409 fresh_acceptance_required with Atum-Work-Floor: 1 and preserves exact legacy bytes without it", async () => {
    const rpc: Rpc = async (name) => {
      if (name === "device_service_work_enroll") {
        throw domainRpcError(name, {
          code: "PT409",
          message: "matrix_conflict",
          details: "stale_epoch",
          hint: "fresh_acceptance_required:8",
        });
      }
      if (name === "device_service_work_t3_mcp_set") {
        throw domainRpcError(name, {
          code: "P0001",
          message: "matrix_denied",
          details: "route_closed",
          hint: "fresh_acceptance_required:8",
        });
      }
      throw new Error(`unexpected rpc ${name}`);
    };

    const handler = matrixDeviceServices(rpc, {
      open: () => true,
      mas: () => ({}) as never,
      workCustody: () => ({ keyVersion: 1, sealingKey: randomBytes(32) }),
    });

    const enrollInput = {
      operation: "work_enroll",
      deviceServiceId: HOST_DEVICE_ID,
      socketPath: "/tmp/atum-work.sock",
      gateId: { deviceServiceId: HOST_DEVICE_ID, accountId: OWNER_PRINCIPAL, routeEpoch: 7 },
      workGrant: { routeEpoch: 7, acceptedAt: Date.now() - 10_000 },
    };

    // Without Atum-Work-Floor header: exact legacy bytes!
    const legacyEnroll = await postDeviceServices(handler, enrollInput);
    expect(legacyEnroll.status).toBe(409);
    expect(await legacyEnroll.json()).toEqual({
      error: "matrix_409",
      details: { reason: "stale_epoch" },
    });

    // With Atum-Work-Floor: 1 header: 409 fresh_acceptance_required with minimumAcceptanceEpoch!
    const versionedEnroll = await postDeviceServices(handler, enrollInput, {
      [COMPANY_WORK_FLOOR_HEADER]: "1",
    });
    expect(versionedEnroll.status).toBe(409);
    expect(await versionedEnroll.json()).toEqual({
      error: "fresh_acceptance_required",
      details: { reason: "fresh_acceptance_required", minimumAcceptanceEpoch: 8 },
    });

    const mcpInput = {
      operation: "work_t3_mcp_set",
      deviceServiceId: HOST_DEVICE_ID,
      connectUrl: "https://mac.atumplatform.com/mcp",
      credential: "t".repeat(43),
      expiresAt: Date.now() + 60_000,
    };

    // Without Atum-Work-Floor header: exact legacy 403 route_closed!
    const legacyMcp = await postDeviceServices(handler, mcpInput);
    expect(legacyMcp.status).toBe(403);
    expect(await legacyMcp.json()).toEqual({
      error: "matrix_403",
      details: { reason: "route_closed" },
    });

    // With Atum-Work-Floor: 1 header: 409 fresh_acceptance_required!
    const versionedMcp = await postDeviceServices(handler, mcpInput, {
      [COMPANY_WORK_FLOOR_HEADER]: "1",
    });
    expect(versionedMcp.status).toBe(409);
    expect(await versionedMcp.json()).toEqual({
      error: "fresh_acceptance_required",
      details: { reason: "fresh_acceptance_required", minimumAcceptanceEpoch: 8 },
    });
  });
});

describe("Batch 5C (0679) company-work single-RPC fast path & 42883/PGRST202 fallback parity", () => {
  const config = {
    issuer: "https://mas.example/",
    nativeClientId: "desktop-native",
    iosDomainClientId: "ios-domain",
    iosCombinedClientId: "ios-combined",
  };
  const mas = {
    introspect: async () => ({
      active: true,
      token_type: "access_token",
      scope: "openid",
      client_id: "desktop-native",
      sub: "mas-alice",
      exp: Math.floor(Date.now() / 1000) + 600,
      nbf: Math.floor(Date.now() / 1000) - 10,
      iss: config.issuer,
    }),
  };

  function makeReq(urlPath: string, method: string, body?: unknown) {
    return new Request(`https://api.atum.test${urlPath}`, {
      method,
      headers: {
        authorization: "Bearer alice-access-token",
        [COMPANY_WORK_CONTRACT_HEADER]: "1",
        ...(body !== undefined ? { "content-type": "application/json" } : {}),
      },
      ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
    });
  }

  it("collapses summary/settings/host/actions to 1 RPC and assertion/tickets to 2 RPCs (Desktop + iOS)", async () => {
    const { env, publicKey } = makeEd25519Env();
    const signer = companyWorkAssertionSigner(env);
    const desktopKey = makeP256KeyPair();
    const phoneKey = makeP256KeyPair();
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];

    const rpc: Rpc = async (name, args) => {
      calls.push({ name, args });
      if (name === "company_work_admitted") {
        const action = args.p_action as string;
        if (action === "summary") {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            result: {
              ok: true,
              companyId: COMPANY_ID,
              contract: COMPANY_WORK_CONTRACT,
              workEnabled: true,
              allowOnce: false,
              callerRole: "owner",
              callerAuthority: null,
              projectAccess: "none_for_you",
              spend: { state: "on", fundingEnabled: true, payerStopped: false },
              host: null,
            },
          };
        }
        if (action === "settings") {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            result: {
              ok: true,
              companyId: COMPANY_ID,
              enabled: (args.p_params as { enabled: boolean }).enabled,
              revision: 2,
              setAt: "2026-12-14T01:00:00Z",
            },
          };
        }
        if (action === "host-authority") {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            result: {
              ok: true,
              designationId: DESIGNATION_ID,
              designationEpoch: 2,
              agen: 6,
              memberAuthority: (args.p_params as { memberAuthority: string }).memberAuthority,
              updatedAt: "2026-12-14T01:00:00Z",
            },
          };
        }
        if (action === "host-release") {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            result: {
              ok: true,
              designationId: DESIGNATION_ID,
              designationEpoch: 2,
              state: "released",
              transition: 2,
              cleanupKind: "seal",
              releasedAt: "2026-12-14T01:00:00Z",
            },
          };
        }
        if (action === "host-abandon") {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            result: {
              ok: true,
              designationId: DESIGNATION_ID,
              designationEpoch: 2,
              state: "abandoned",
              eraseAuthorized: true,
              transition: 2,
              cleanupKind: "erase",
              abandonedAt: "2026-12-14T01:00:00Z",
            },
          };
        }
        if (action === "host-erase") {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            result: {
              ok: true,
              designationId: DESIGNATION_ID,
              designationEpoch: 2,
              state: "released",
              eraseAuthorized: true,
              eraseAuthorizedAt: "2026-12-14T01:00:00Z",
              transition: 2,
              cleanupKind: "erase",
            },
          };
        }
        if (action === "actions") {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            result: {
              ok: true,
              companyId: COMPANY_ID,
              thread: "thr_0679",
              actions: [],
            },
          };
        }
      }
      if (name === "company_work_client_identity_admitted") {
        if (args.p_lookup === false) {
          return { status: "admitted", actorPrincipal: OWNER_PRINCIPAL, client: null };
        }
        if (args.p_client_id === CLIENT_DEVICE_ID) {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            client: { kind: "desktop", spkiB64u: desktopKey.spkiB64u, keyId: desktopKey.keyId },
          };
        }
        if (args.p_client_id === PHONE_ID) {
          return {
            status: "ok",
            actorPrincipal: OWNER_PRINCIPAL,
            client: { kind: "ios", spkiB64u: phoneKey.spkiB64u, keyId: phoneKey.keyId },
          };
        }
        return { status: "ok", actorPrincipal: OWNER_PRINCIPAL, client: null };
      }
      if (name === "company_work_mint_check") {
        const isPhone = args.p_client === PHONE_ID;
        return {
          ok: true,
          sub: MEMBER_REF,
          role: "owner",
          authority: "approve",
          company: COMPANY_ID,
          cgen: 41,
          inc: 3,
          host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
          designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
          env: ENV_ID,
          client: {
            kind: isPhone ? "ios" : "desktop",
            id: args.p_client,
            epoch: args.p_client_epoch,
            jkt: args.p_verified_key_id,
          },
          endpoint: "https://cw-host-a.work-tunnel.atum.test",
          serverTime: NOW_SEC,
        };
      }
      if (name === "company_work_ticket_issue") {
        return {
          ok: true,
          ticketId: TICKET_ID,
          actionId: (args.p_action as { actionId: string }).actionId,
          kind: args.p_kind,
          digest: args.p_digest,
          issuedAt: NOW_SEC,
          expiresAt: NOW_SEC + 120,
          stampedAt: "2026-12-14T01:00:00Z",
          actor: { ref: MEMBER_REF, role: "owner", authority: "approve" },
          company: COMPANY_ID,
          cgen: 41,
          inc: 3,
          host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
          designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
          env: ENV_ID,
          client: {
            kind: "desktop",
            id: CLIENT_DEVICE_ID,
            epoch: 4,
            keyPurpose: "identity",
            jkt: desktopKey.keyId,
          },
          endpoint: "https://cw-host-a.work-tunnel.atum.test",
        };
      }
      throw new Error(`unexpected rpc ${name}`);
    };

    const handler = matrixCompanyWork(config, mas, rpc, {
      enabled: () => true,
      targetAudience: () => "internal",
      signer: () => signer,
      allowedEndpointSuffixes: () => [".atum.test"],
      nowMs: () => NOW_MS,
    });

    // All 7 company_work_admitted actions -> 1 RPC each
    const cases: Array<[string, string, unknown, Parameters<typeof handler>[1]]> = [
      [`/api/matrix/v1/companies/${COMPANY_ID}/work`, "GET", undefined, { kind: "summary", companyId: COMPANY_ID }],
      [`/api/matrix/v1/companies/${COMPANY_ID}/work/settings`, "PUT", { enabled: true }, { kind: "settings", companyId: COMPANY_ID }],
      [`/api/matrix/v1/companies/${COMPANY_ID}/work/host`, "PATCH", { memberAuthority: "approve" }, { kind: "host-authority", companyId: COMPANY_ID }],
      [`/api/matrix/v1/companies/${COMPANY_ID}/work/host`, "DELETE", undefined, { kind: "host-release", companyId: COMPANY_ID }],
      [`/api/matrix/v1/companies/${COMPANY_ID}/work/host/abandon`, "POST", { designationId: DESIGNATION_ID }, { kind: "host-abandon", companyId: COMPANY_ID }],
      [`/api/matrix/v1/companies/${COMPANY_ID}/work/host/erase`, "POST", { designationId: DESIGNATION_ID }, { kind: "host-erase", companyId: COMPANY_ID }],
      [`/api/matrix/v1/companies/${COMPANY_ID}/work/actions?thread=thr_0679`, "GET", undefined, { kind: "actions", companyId: COMPANY_ID }],
    ];
    for (const [urlPath, method, body, action] of cases) {
      calls.length = 0;
      const res = await handler(makeReq(urlPath, method, body), action);
      expect(res.status, action.kind).toBe(200);
      expect(calls.map((c) => c.name), action.kind).toEqual(["company_work_admitted"]);
    }

    // assertion -> 2 RPCs (Desktop + iOS)
    for (const [clientId, epoch, kp, expectedKind] of [
      [CLIENT_DEVICE_ID, 4, desktopKey, "desktop"],
      [PHONE_ID, 1, phoneKey, "ios"],
    ] as const) {
      calls.length = 0;
      const mintBody = {
        company: COMPANY_ID,
        designation: DESIGNATION_ID,
        client: { id: clientId, epoch },
        iat: NOW_SEC,
        nonce: "Y3dfbm9uY2VfbWludF8wNjc5",
      };
      const sig = kp.signBytes(companyWorkSignedBytes("MintRequest", mintBody));
      const res = await handler(
        makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/assertion`, "POST", { body: mintBody, sig }),
        { kind: "assertion", companyId: COMPANY_ID },
      );
      expect(res.status, expectedKind).toBe(200);
      expect(verifyEd25519Jwt((await res.json()).assertion, publicKey).claims.client.kind).toBe(expectedKind);
      expect(calls.map((c) => c.name), expectedKind).toEqual([
        "company_work_client_identity_admitted",
        "company_work_mint_check",
      ]);
    }

    // tickets -> 2 RPCs on Reply, 1 RPC on AllowOnce (G-ACP HOLD preserved with rate-limit commit)
    calls.length = 0;
    const replyAction = {
      actionId: ACTION_ID,
      company: COMPANY_ID,
      designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
      host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
      env: ENV_ID,
      cgen: 41,
      inc: 3,
      client: { id: CLIENT_DEVICE_ID, epoch: 4, keyPurpose: "identity" as const, jkt: desktopKey.keyId },
      thread: "thr_0679",
      messageId: MESSAGE_ID,
      textSha256: companyWorkSha256Hex("Run batch 5c"),
      iat: NOW_SEC,
      exp: NOW_SEC + 120,
    };
    const replySig = desktopKey.signBytes(companyWorkActionBytes("Reply", replyAction).bytes);
    const ticketRes = await handler(
      makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/tickets`, "POST", {
        kind: "Reply",
        action: replyAction,
        sig: replySig,
      }),
      { kind: "tickets", companyId: COMPANY_ID },
    );
    expect(ticketRes.status).toBe(200);
    expect(calls.map((c) => c.name)).toEqual([
      "company_work_client_identity_admitted",
      "company_work_ticket_issue",
    ]);

    calls.length = 0;
    const holdRes = await handler(
      makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/tickets`, "POST", {
        kind: "AllowOnce",
        action: {},
        sig: replySig,
      }),
      { kind: "tickets", companyId: COMPANY_ID },
    );
    expect(holdRes.status).toBe(403);
    expect(await holdRes.json()).toEqual({ error: "kind_not_enabled" });
    expect(calls.map((c) => c.name)).toEqual(["company_work_client_identity_admitted"]);
    expect(calls[0]!.args.p_lookup).toBe(false);
  });

  it.each([
    ["assertion", "assertion", "mint"],
    ["tickets", "ticket-reply", "ticket"],
  ] as const)("charges %s even when the wire epoch exceeds int4", async (kind, fixture, bucket) => {
    const request = loadJson(`spec/company-work/v1/fixtures/platform/${fixture}.request.accept.json`);
    const payload = request.body ?? request.action;
    payload.client.epoch = Number.MAX_SAFE_INTEGER;
    const calls: Array<[string, Record<string, unknown>]> = [];
    const handler = matrixCompanyWork(config, mas, async (name, args) => {
      calls.push([name, args]);
      if (args.p_client_epoch !== null) throw new Error("integer out of range");
      return { status: "ok", actorPrincipal: OWNER_PRINCIPAL, client: null };
    }, { enabled: () => true, nowMs: () => payload.iat * 1000 });
    const response = await handler(makeReq(`/api/matrix/v1/companies/${payload.company}/work/${kind}`, "POST", request),
      { kind, companyId: payload.company });
    expect(response.status).toBe(403);
    expect(await response.json()).toEqual({ error: "device_not_registered" });
    expect(calls).toEqual([["company_work_client_identity_admitted", expect.objectContaining({
      p_limit_kind: bucket, p_lookup: true, p_client_id: payload.client.id, p_client_epoch: null,
    })]]);
  });

  it("preserves rate-limit, entitlement, refusal, and non-fallback 503 semantics on the 0679 path", async () => {
    const rlHandler = matrixCompanyWork(
      config,
      mas,
      async () => ({ status: "rate_limited", retryAfterSeconds: 33 }),
      { enabled: () => true, targetAudience: () => "internal" },
    );
    const rlRes = await rlHandler(makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work`, "GET"), {
      kind: "summary",
      companyId: COMPANY_ID,
    });
    expect(rlRes.status).toBe(429);
    expect(rlRes.headers.get("retry-after")).toBe("33");
    expect(await rlRes.json()).toEqual({ error: "rate_limited" });

    // Genuine 503 error must NOT fall back to legacy RPCs
    const errCalls: string[] = [];
    const errHandler = matrixCompanyWork(
      config,
      mas,
      async (name) => {
        errCalls.push(name);
        throw domainRpcError(name, { message: "connection_lost" });
      },
      { enabled: () => true, targetAudience: () => "internal" },
    );
    const errRes = await errHandler(makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work`, "GET"), {
      kind: "summary",
      companyId: COMPANY_ID,
    });
    expect(errRes.status).toBe(503);
    expect(await errRes.json()).toEqual({ error: "unavailable" });
    expect(errCalls).toEqual(["company_work_admitted"]);
  });

  it.each(["42883", "PGRST202"] as const)(
    "falls back cleanly to the legacy multi-RPC sequence on %s without double-reading request bodies",
    async (missingCode) => {
      const { env } = makeEd25519Env();
      const signer = companyWorkAssertionSigner(env);
      const desktopKey = makeP256KeyPair();
      const calls: string[] = [];

      const rpc: Rpc = async (name, args) => {
        calls.push(name);
        if (name === "company_work_admitted" || name === "company_work_client_identity_admitted") {
          throw Object.assign(domainRpcError(name, { code: missingCode, message: "missing" }), { code: missingCode });
        }
        if (name === "matrix_resolve_principal") return { principal: OWNER_PRINCIPAL };
        if (name === "roster_policy_effective") return { audience: "internal" };
        if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 60 }];
        if (name === "company_work_configure") {
          return { ok: true, companyId: COMPANY_ID, enabled: args.p_enabled, revision: 3, setAt: "2026-12-14T01:00:00Z" };
        }
        if (name === "work_phone_device_identity") {
          return {
            deviceServiceId: CLIENT_DEVICE_ID,
            enrollmentEpoch: 4,
            identityKey: desktopKey.spkiB64u,
            identityKeyId: desktopKey.keyId,
            state: "active",
          };
        }
        if (name === "company_work_mint_check") {
          return {
            ok: true,
            sub: MEMBER_REF,
            role: "owner",
            authority: "approve",
            company: COMPANY_ID,
            cgen: 41,
            inc: 3,
            host: { id: HOST_DEVICE_ID, epoch: 3, link: 12 },
            designation: { id: DESIGNATION_ID, epoch: 2, agen: 5 },
            env: ENV_ID,
            client: { kind: "desktop", id: CLIENT_DEVICE_ID, epoch: 4, jkt: desktopKey.keyId },
            endpoint: "https://cw-host-a.work-tunnel.atum.test",
            serverTime: NOW_SEC,
          };
        }
        throw new Error(`unexpected rpc ${name}`);
      };

      const handler = matrixCompanyWork(config, mas, rpc, {
        enabled: () => true,
        targetAudience: () => "internal",
        signer: () => signer,
        allowedEndpointSuffixes: () => [".atum.test"],
        nowMs: () => NOW_MS,
      });

      // PUT /settings fallback (reuses parsed JSON body)
      calls.length = 0;
      const setRes = await handler(
        makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/settings`, "PUT", { enabled: false }),
        { kind: "settings", companyId: COMPANY_ID },
      );
      expect(setRes.status).toBe(200);
      expect((await setRes.json()).enabled).toBe(false);
      expect(calls).toEqual([
        "company_work_admitted",
        "matrix_resolve_principal",
        "roster_policy_effective",
        "check_rate_limit",
        "company_work_configure",
      ]);

      // POST /assertion fallback (reuses parsed JSON body)
      calls.length = 0;
      const mintBody = {
        company: COMPANY_ID,
        designation: DESIGNATION_ID,
        client: { id: CLIENT_DEVICE_ID, epoch: 4 },
        iat: NOW_SEC,
        nonce: "Y3dfZmFsbGJhY2tfbWludF8x",
      };
      const sig = desktopKey.signBytes(companyWorkSignedBytes("MintRequest", mintBody));
      const mintRes = await handler(
        makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/assertion`, "POST", { body: mintBody, sig }),
        { kind: "assertion", companyId: COMPANY_ID },
      );
      expect(mintRes.status).toBe(200);
      expect(calls).toEqual([
        "company_work_client_identity_admitted",
        "matrix_resolve_principal",
        "roster_policy_effective",
        "check_rate_limit",
        "work_phone_device_identity",
        "company_work_mint_check",
      ]);

      // POST /tickets AllowOnce fallback (reuses parsed JSON body, returns 403 kind_not_enabled)
      calls.length = 0;
      const holdRes = await handler(
        makeReq(`/api/matrix/v1/companies/${COMPANY_ID}/work/tickets`, "POST", {
          kind: "AllowOnce",
          action: {},
          sig,
        }),
        { kind: "tickets", companyId: COMPANY_ID },
      );
      expect(holdRes.status).toBe(403);
      expect(await holdRes.json()).toEqual({ error: "kind_not_enabled" });
      expect(calls).toEqual([
        "company_work_client_identity_admitted",
        "matrix_resolve_principal",
        "roster_policy_effective",
        "check_rate_limit",
      ]);
    },
  );
});
