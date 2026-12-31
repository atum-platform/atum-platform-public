import { createHash, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { describe, expect, it } from "vitest";
import {
  COMPANY_BASE_MAC_CONTRACT_HEADER,
  COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE,
  companyBaseMacBodyDigest,
  companyBaseMacProofBytes,
  type CompanyBaseMacProofPayload,
} from "@atum/protocol";
import {
  matrixCompanyBaseMac,
  mintCompanyBaseMacCredential,
  mintCompanyBaseMacTurnGrant,
  openCompanyBaseMacCredential,
  redeemCompanyBaseMacTurnGrant,
  sealCompanyBaseMacCredential,
  type CompanyBaseMacCustody,
} from "@/lib/company-base-mac";
import type { Rpc } from "@/lib/matrix-authority";

const COMPANY_ID = "06760000-0000-4000-8000-00000000c001";
const ACTOR_ID = "06760000-0000-4000-8000-00000000a001";
const DEVICE_ID = "06760000-0000-4000-8000-00000000d001";
const ENV_ID = "06760000-0000-4000-8000-00000000e001";
const AGENT_ID = "06760000-0000-4000-8000-00000000b001";
const ROOM_INC = "06760000-0000-4000-8000-00000000b002";
const NOW_SEC = 1_800_000_000;
const NOW_MS = NOW_SEC * 1000;

const CONFIG = {
  issuer: "https://auth.atumplatform.com/",
  nativeClientId: "01NATIVECLIENT000000000000",
};

const CUSTODY: CompanyBaseMacCustody = {
  sealingKey: randomBytes(32),
  keyVersion: 1,
};

function makeDeviceAndEnvKeys(deviceKind: "ed25519" | "p256" = "ed25519") {
  const devicePair = deviceKind === "ed25519"
    ? generateKeyPairSync("ed25519")
    : generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const deviceSpkiDer = devicePair.publicKey.export({ format: "der", type: "spki" }) as Buffer;
  const deviceSpkiB64u = deviceSpkiDer.toString("base64url");
  const deviceKeyId = createHash("sha256").update(deviceSpkiDer).digest("base64url");

  const envPair = generateKeyPairSync("ed25519");
  const envKeyPem = (envPair.publicKey.export({ format: "pem", type: "spki" }) as string).trim();
  const envSpkiDer = envPair.publicKey.export({ format: "der", type: "spki" }) as Buffer;
  const envKeySha256 = createHash("sha256").update(envSpkiDer).digest("hex");

  return { devicePair, deviceKind, deviceSpkiB64u, deviceKeyId, envPair, envKeyPem, envKeySha256 };
}

function buildSignedSetRequest(
  keys: ReturnType<typeof makeDeviceAndEnvKeys>,
  overrides: Partial<{
    endpoint: string;
    expectedEpoch: number;
    expiresAt: number;
    nonce: string;
    proofExpiresAt: number;
  }> = {},
) {
  const body = {
    deviceServiceId: DEVICE_ID,
    enrollmentId: "enr_mac_01",
    enrollmentEpoch: 2,
    environmentId: ENV_ID,
    endpoint: overrides.endpoint ?? "https://base1.atumplatform.com",
    expectedEpoch: overrides.expectedEpoch ?? 0,
    expiresAt: overrides.expiresAt ?? NOW_SEC + 86_400,
  };
  const payload: CompanyBaseMacProofPayload = {
    operation: "company_base_mac_set",
    companyId: COMPANY_ID,
    deviceServiceId: body.deviceServiceId,
    enrollmentId: body.enrollmentId,
    enrollmentEpoch: body.enrollmentEpoch,
    environmentId: body.environmentId,
    environmentKeySha256: keys.envKeySha256,
    expectedEpoch: body.expectedEpoch,
    endpoint: body.endpoint,
    bodyDigest: companyBaseMacBodyDigest(body),
    nonce: overrides.nonce ?? "nonce_shell_test_00000001",
    expiresAt: overrides.proofExpiresAt ?? NOW_SEC + 60,
  };
  const bytes = companyBaseMacProofBytes(payload);
  const deviceSig = keys.deviceKind === "ed25519"
    ? sign(null, Buffer.from(bytes), keys.devicePair.privateKey).toString("base64url")
    : sign("sha256", Buffer.from(bytes), { key: keys.devicePair.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64url");
  const envDigest = createHash("sha256").update(bytes).digest();
  const envSig = sign(null, envDigest, keys.envPair.privateKey).toString("base64url");

  return {
    ...body,
    proof: { payload, signature: deviceSig },
    environmentProof: { environmentKeyPem: keys.envKeyPem, signature: envSig },
  };
}

function makeMas(active = true) {
  return {
    introspect: async () =>
      active
        ? {
          active: true,
          token_type: "access_token",
          client_id: CONFIG.nativeClientId,
          sub: "user_sub_0676",
          iss: CONFIG.issuer,
          exp: NOW_SEC + 600,
          nbf: NOW_SEC - 10,
          scope: "openid",
        }
        : { active: false },
  };
}

function makeRequest(method: string, body?: unknown, headers: Record<string, string> = {}) {
  const init: RequestInit = {
    method,
    headers: {
      Authorization: "Bearer mat_valid_token",
      [COMPANY_BASE_MAC_CONTRACT_HEADER]: COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE,
      ...(body !== undefined ? { "Content-Type": "application/json" } : {}),
      ...headers,
    },
    ...(body !== undefined ? { body: JSON.stringify(body) } : {}),
  };
  return new Request(`https://api.atumplatform.com/api/matrix/v1/companies/${COMPANY_ID}/base-mac`, init);
}

describe("company-base-mac sealing & AAD binding", () => {
  it("seals and opens only under identical purpose, company, device, enrollment, environment, epoch, endpoint, and expiry", () => {
    const binding = {
      companyId: COMPANY_ID,
      deviceServiceId: DEVICE_ID,
      enrollmentId: "enr_01",
      environmentId: ENV_ID,
      epoch: 1,
      endpoint: "https://base1.atumplatform.com",
      expiresAt: NOW_SEC + 86_400,
    };
    const raw = mintCompanyBaseMacCredential();
    expect(raw.startsWith("cbm_")).toBe(true);
    const sealed = sealCompanyBaseMacCredential(raw, CUSTODY, binding);
    expect(sealed).not.toContain(raw);
    expect(openCompanyBaseMacCredential(sealed, CUSTODY, binding)).toBe(raw);

    // Every single AAD field change MUST fail closed!
    expect(() => openCompanyBaseMacCredential(sealed, CUSTODY, { ...binding, epoch: 2 })).toThrow();
    expect(() => openCompanyBaseMacCredential(sealed, CUSTODY, { ...binding, companyId: "06760000-0000-4000-8000-00000000c999" })).toThrow();
    expect(() => openCompanyBaseMacCredential(sealed, CUSTODY, { ...binding, endpoint: "https://other.atumplatform.com" })).toThrow();
    expect(() => openCompanyBaseMacCredential(sealed, CUSTODY, { ...binding, expiresAt: binding.expiresAt + 1 })).toThrow();
    expect(() => openCompanyBaseMacCredential(sealed, { sealingKey: randomBytes(32), keyVersion: 1 }, binding)).toThrow();
  });
});

describe("matrixCompanyBaseMac route handler", () => {
  it("fails closed on missing contract header, disabled flag, forbidden headers, and unauthenticated tokens", async () => {
    const rpc: Rpc = async () => {
      throw new Error("should not call rpc");
    };
    const handler = matrixCompanyBaseMac(CONFIG, makeMas(), rpc, {
      enabled: () => true,
      custody: () => CUSTODY,
      nowMs: () => NOW_MS,
    });

    const badContract = await handler(makeRequest("GET", undefined, { [COMPANY_BASE_MAC_CONTRACT_HEADER]: "99" }), COMPANY_ID);
    expect(badContract.status).toBe(426);

    const withCookie = await handler(makeRequest("GET", undefined, { cookie: "a=b" }), COMPANY_ID);
    expect(withCookie.status).toBe(403);

    const disabledHandler = matrixCompanyBaseMac(CONFIG, makeMas(), rpc, {
      enabled: () => false,
      custody: () => CUSTODY,
      nowMs: () => NOW_MS,
    });
    expect((await disabledHandler(makeRequest("GET"), COMPANY_ID)).status).toBe(403);

    const unauthHandler = matrixCompanyBaseMac(CONFIG, makeMas(false), rpc, {
      enabled: () => true,
      custody: () => CUSTODY,
      nowMs: () => NOW_MS,
    });
    expect((await unauthHandler(makeRequest("GET"), COMPANY_ID)).status).toBe(401);
  });

  it("verifies Ed25519 + P-256 enrolled-Mac proofs, environment proof, seals credential, and returns metadata-only status", async () => {
    for (const kind of ["ed25519", "p256"] as const) {
      const keys = makeDeviceAndEnvKeys(kind);
      let capturedSetArgs: Record<string, unknown> | null = null;
      const rpc: Rpc = async (name, args) => {
        if (name === "matrix_resolve_principal") return { principal: ACTOR_ID };
        if (name === "work_phone_device_identity") {
          return {
            deviceServiceId: DEVICE_ID,
            enrollmentEpoch: 2,
            identityKey: keys.deviceSpkiB64u,
            identityKeyId: keys.deviceKeyId,
            state: "active",
          };
        }
        if (name === "company_base_mac_set") {
          capturedSetArgs = args;
          return {
            ok: true,
            replaced: null,
            status: {
              companyId: COMPANY_ID,
              state: "active",
              epoch: 1,
              ready: true,
              expired: false,
              heartbeatFresh: true,
              deviceServiceId: DEVICE_ID,
              enrollmentEpoch: 2,
              enrollmentId: "enr_mac_01",
              environmentId: ENV_ID,
              environmentKeySha256: keys.envKeySha256,
              endpoint: "https://base1.atumplatform.com",
              custodianPrincipal: ACTOR_ID,
              expiresAt: "2027-01-01T00:00:00.000000Z",
              lastHeartbeatAt: "2026-12-23T00:00:00.000000Z",
              clearReason: null,
              updatedBy: ACTOR_ID,
              updatedAt: "2026-12-23T00:00:00.000000Z",
            },
          };
        }
        throw new Error(`unexpected rpc ${name}`);
      };

      const handler = matrixCompanyBaseMac(CONFIG, makeMas(), rpc, {
        enabled: () => true,
        custody: () => CUSTODY,
        nowMs: () => NOW_MS,
      });

      const reqBody = buildSignedSetRequest(keys);
      const res = await handler(makeRequest("POST", reqBody), COMPANY_ID);
      expect(res.status).toBe(200);
      expect(res.headers.get("cache-control")).toBe("no-store");
      const json = (await res.json()) as Record<string, unknown>;
      expect(json.ok).toBe(true);
      expect(JSON.stringify(json)).not.toContain("cbm_");
      expect(JSON.stringify(json)).not.toContain("credentialRef");

      // Verify sealed credential passed to SQL opens under target epoch 1
      expect(capturedSetArgs).not.toBeNull();
      const sealed = capturedSetArgs!.p_credential_ref as string;
      const opened = openCompanyBaseMacCredential(sealed, CUSTODY, {
        companyId: COMPANY_ID,
        deviceServiceId: DEVICE_ID,
        enrollmentId: "enr_mac_01",
        environmentId: ENV_ID,
        epoch: 1,
        endpoint: "https://base1.atumplatform.com",
        expiresAt: reqBody.expiresAt,
      });
      expect(opened.startsWith("cbm_")).toBe(true);
    }
  });

  it("rejects arbitrary endpoints, forged proofs, held companies, and supports offline DELETE clear", async () => {
    const keys = makeDeviceAndEnvKeys("ed25519");
    let holdActive = false;
    const rpc: Rpc = async (name, args) => {
      if (name === "matrix_resolve_principal") return { principal: ACTOR_ID };
      if (name === "work_phone_device_identity") {
        return {
          deviceServiceId: DEVICE_ID,
          enrollmentEpoch: 2,
          identityKey: keys.deviceSpkiB64u,
          identityKeyId: keys.deviceKeyId,
          state: "active",
        };
      }
      if (name === "company_base_mac_admitted") {
        if (args.p_operation === "status") {
          if (holdActive) return { ok: false, error: "rollout_held" };
          return {
            ok: true,
            actorRole: "owner",
            status: {
              companyId: COMPANY_ID,
              state: "unset",
              epoch: 0,
              ready: false,
              expired: false,
              heartbeatFresh: false,
              deviceServiceId: null,
              enrollmentEpoch: null,
              enrollmentId: null,
              environmentId: null,
              environmentKeySha256: null,
              endpoint: null,
              custodianPrincipal: null,
              expiresAt: null,
              lastHeartbeatAt: null,
              clearReason: null,
              updatedBy: null,
              updatedAt: null,
            },
          };
        }
        if (args.p_operation === "clear") {
          return {
            ok: true,
            alreadyCleared: false,
            revocation: {
              changed: true,
              clearedEpoch: 1,
              newEpoch: 2,
              revokedGrants: 1,
              cancelledInflightGrants: 0,
              cancelledTurns: 1,
            },
            status: {
              companyId: COMPANY_ID,
              state: "cleared",
              epoch: 2,
              ready: false,
              expired: false,
              heartbeatFresh: false,
              deviceServiceId: null,
              enrollmentEpoch: null,
              enrollmentId: null,
              environmentId: null,
              environmentKeySha256: null,
              endpoint: null,
              custodianPrincipal: null,
              expiresAt: null,
              lastHeartbeatAt: null,
              clearReason: "manual_clear",
              updatedBy: ACTOR_ID,
              updatedAt: "2026-12-23T00:00:00.000000Z",
            },
          };
        }
      }
      if (name === "company_base_mac_status") {
        if (holdActive) return { ok: false, error: "rollout_held" };
        return {
          ok: true,
          actorRole: "owner",
          status: {
            companyId: COMPANY_ID,
            state: "unset",
            epoch: 0,
            ready: false,
            expired: false,
            heartbeatFresh: false,
            deviceServiceId: null,
            enrollmentEpoch: null,
            enrollmentId: null,
            environmentId: null,
            environmentKeySha256: null,
            endpoint: null,
            custodianPrincipal: null,
            expiresAt: null,
            lastHeartbeatAt: null,
            clearReason: null,
            updatedBy: null,
            updatedAt: null,
          },
        };
      }
      if (name === "company_base_mac_clear") {
        return {
          ok: true,
          alreadyCleared: false,
          revocation: {
            changed: true,
            clearedEpoch: 1,
            newEpoch: 2,
            revokedGrants: 1,
            cancelledInflightGrants: 0,
            cancelledTurns: 1,
          },
          status: {
            companyId: COMPANY_ID,
            state: "cleared",
            epoch: 2,
            ready: false,
            expired: false,
            heartbeatFresh: false,
            deviceServiceId: null,
            enrollmentEpoch: null,
            enrollmentId: null,
            environmentId: null,
            environmentKeySha256: null,
            endpoint: null,
            custodianPrincipal: null,
            expiresAt: null,
            lastHeartbeatAt: null,
            clearReason: "manual_clear",
            updatedBy: ACTOR_ID,
            updatedAt: "2026-12-23T00:00:00.000000Z",
          },
        };
      }
      throw new Error(`unexpected rpc ${name} ${JSON.stringify(args)}`);
    };

    const handler = matrixCompanyBaseMac(CONFIG, makeMas(), rpc, {
      enabled: () => true,
      custody: () => CUSTODY,
      nowMs: () => NOW_MS,
    });

    // Arbitrary untrusted URL rejected
    const badUrl = buildSignedSetRequest(keys, { endpoint: "https://attacker.example.com" });
    const badUrlRes = await handler(makeRequest("POST", badUrl), COMPANY_ID);
    expect(badUrlRes.status).toBe(400);
    expect((await badUrlRes.json()).error).toBe("invalid_endpoint");

    // Tampered device signature rejected
    const tampered = buildSignedSetRequest(keys);
    tampered.proof.signature = "B".repeat(85) + "A";
    const tamperedRes = await handler(makeRequest("POST", tampered), COMPANY_ID);
    expect(tamperedRes.status).toBe(403);
    expect((await tamperedRes.json()).error).toBe("bad_proof");

    // The replacement key can countersign valid device bytes but the device never endorsed it.
    const swapped = buildSignedSetRequest(keys);
    const other = makeDeviceAndEnvKeys();
    swapped.environmentProof = {
      environmentKeyPem: other.envKeyPem,
      signature: sign(null, createHash("sha256").update(companyBaseMacProofBytes(swapped.proof.payload)).digest(),
        other.envPair.privateKey).toString("base64url"),
    };
    expect((await (await handler(makeRequest("POST", swapped), COMPANY_ID)).json()).error).toBe("bad_proof");

    // Held company fails closed on GET
    holdActive = true;
    const heldRes = await handler(makeRequest("GET"), COMPANY_ID);
    expect(heldRes.status).toBe(403);
    expect((await heldRes.json()).error).toBe("rollout_held");
    holdActive = false;

    // DELETE clear works with empty body (Mac offline!)
    const clearRes = await handler(makeRequest("DELETE"), COMPANY_ID);
    expect(clearRes.status).toBe(200);
    const clearJson = await clearRes.json();
    expect(clearJson.ok).toBe(true);
    expect(clearJson.status.state).toBe("cleared");
    expect(clearJson.status.epoch).toBe(2);
  });

  it("after a committed clear asks SQL for the runs that epoch retired, and never changes the clear response", async () => {
    const status = {
      companyId: COMPANY_ID, state: "cleared", epoch: 2, ready: false, expired: false, heartbeatFresh: false,
      deviceServiceId: null, enrollmentEpoch: null, enrollmentId: null, environmentId: null, environmentKeySha256: null,
      endpoint: null, custodianPrincipal: null, expiresAt: null, lastHeartbeatAt: null, clearReason: "manual_clear",
      updatedBy: ACTOR_ID, updatedAt: "2026-12-23T00:00:00.000000Z",
    };
    const summary = { newEpoch: 2, revokedGrants: 1, cancelledInflightGrants: 1, cancelledTurns: 1 };
    const cleared = { ok: true, alreadyCleared: false, status, revocation: { changed: true, clearedEpoch: 1, ...summary } };
    const clear = async (answer: unknown, selection: () => unknown) => {
      const calls: { name: string; args: Record<string, unknown> }[] = [];
      const rpc: Rpc = async (name, args) => {
        calls.push({ name, args });
        if (name === "company_base_mac_admitted") return answer;
        if (name === "scoped_work_cleared_targets") return selection();
        throw new Error(`unexpected rpc ${name}`);
      };
      const handler = matrixCompanyBaseMac(CONFIG, makeMas(), rpc, { enabled: () => true, custody: () => CUSTODY, nowMs: () => NOW_MS });
      const response = await handler(makeRequest("DELETE"), COMPANY_ID);
      return { status: response.status, body: await response.json(), selections: calls.filter(call => call.name === "scoped_work_cleared_targets") };
    };

    const ok = await clear(cleared, () => ({ targets: [], unavailable: 0 }));
    expect(ok.status).toBe(200);
    expect(ok.body).toEqual(cleared);
    expect(ok.selections).toEqual([{ name: "scoped_work_cleared_targets", args: { p_company: COMPANY_ID, p_cleared_epoch: 1 } }]);

    // A failed, malformed or undeliverable selection cannot undo or relabel the committed clear.
    for (const selection of [
      () => { throw new Error("database down"); }, () => null, () => ({ targets: [], unavailable: 2 }),
      () => ({ targets: [{ threadId: "thread:x", runId: "run:x" }], unavailable: 0 }),
    ]) {
      const still = await clear(cleared, selection);
      expect(still.status).toBe(200);
      expect(still.body).toEqual(cleared);
    }

    // Nothing was retired by this request: no selection is read and no earlier clear is replayed.
    for (const answer of [
      { ok: true, alreadyCleared: true, status, revocation: { changed: false, clearedEpoch: null, ...summary, revokedGrants: 0, cancelledInflightGrants: 0, cancelledTurns: 0 } },
      { ok: true, alreadyCleared: true, status },
      { ok: false, error: "epoch_conflict", currentEpoch: 3 },
    ]) {
      expect((await clear(answer, () => { throw new Error("must not be read"); })).selections).toEqual([]);
    }
  });

  it("mints and redeems one-time broker turn grants opening the sealed credential in memory only", async () => {
    const rawCred = mintCompanyBaseMacCredential();
    const expiresAt = NOW_SEC + 86_400;
    const sealed = sealCompanyBaseMacCredential(rawCred, CUSTODY, {
      companyId: COMPANY_ID,
      deviceServiceId: DEVICE_ID,
      enrollmentId: "enr_mac_01",
      environmentId: ENV_ID,
      epoch: 1,
      endpoint: "https://base1.atumplatform.com",
      expiresAt,
    });
    let storedDigest: string | null = null;
    const rpc: Rpc = async (name, args) => {
      if (name === "company_base_mac_grant_mint") {
        storedDigest = args.p_token_digest as string;
        return {
          ok: true,
          grantId: "06760000-0000-4000-8000-000000009999",
          companyId: COMPANY_ID,
          agentId: AGENT_ID,
          roomIncarnation: ROOM_INC,
          processGeneration: 4,
          deviceServiceId: DEVICE_ID,
          enrollmentId: "enr_mac_01",
          enrollmentEpoch: 2,
          environmentId: ENV_ID,
          environmentKeySha256: "a".repeat(64),
          epoch: 1,
          endpoint: "https://base1.atumplatform.com",
          model: "claude-sonnet-4",
          inputDigest: "b".repeat(64),
          expiresAt: "2027-01-01T00:00:00.000000Z",
        };
      }
      if (name === "company_base_mac_grant_redeem") {
        if (args.p_token_digest !== storedDigest) return { ok: false, error: "grant_not_found" };
        return {
          ok: true,
          grantId: "06760000-0000-4000-8000-000000009999",
          companyId: COMPANY_ID,
          agentId: AGENT_ID,
          roomIncarnation: ROOM_INC,
          processGeneration: 4,
          deviceServiceId: DEVICE_ID,
          enrollmentId: "enr_mac_01",
          enrollmentEpoch: 2,
          environmentId: ENV_ID,
          environmentKeySha256: "a".repeat(64),
          epoch: 1,
          endpoint: "https://base1.atumplatform.com",
          model: "claude-sonnet-4",
          inputDigest: "b".repeat(64),
          redeemedAt: "2026-12-23T00:00:00.000000Z",
          baseMacExpiresAtEpoch: expiresAt,
          credentialRef: sealed,
          credentialKeyVersion: 1,
        };
      }
      throw new Error(`unexpected rpc ${name}`);
    };

    const minted = await mintCompanyBaseMacTurnGrant(rpc, {
      turnId: "06760000-0000-4000-8000-000000009001",
      companyId: COMPANY_ID,
      agentId: AGENT_ID,
      roomIncarnation: ROOM_INC,
      processGeneration: 4,
      model: "claude-sonnet-4",
      inputDigest: "b".repeat(64),
    });
    expect(minted.ok).toBe(true);
    if (!minted.ok) return;
    expect(minted.grantToken.startsWith("cbmg_")).toBe(true);
    expect(storedDigest).toBe(createHash("sha256").update(minted.grantToken, "utf8").digest("hex"));

    const redeemed = await redeemCompanyBaseMacTurnGrant(rpc, CUSTODY, {
      grantToken: minted.grantToken,
      companyId: COMPANY_ID,
      agentId: AGENT_ID,
      roomIncarnation: ROOM_INC,
      processGeneration: 4,
      deviceServiceId: DEVICE_ID,
      epoch: 1,
      model: "claude-sonnet-4",
      inputDigest: "b".repeat(64),
    });
    expect(redeemed.ok).toBe(true);
    if (!redeemed.ok) return;
    expect(redeemed.credential).toBe(rawCred);
  });
});
