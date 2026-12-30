// @vitest-environment node
import { createHash, createPublicKey, generateKeyPairSync, verify, type JsonWebKey as CryptoJsonWebKey } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, describe, expect, it, vi } from "vitest";
import {
  WORK_PHONE_ASSERTION_TYP,
  WORK_PHONE_CAPABILITIES_HEADER,
  WORK_PHONE_CAPABILITIES_HEADER_VALUE,
  WORK_PHONE_CONTRACT,
  WORK_PHONE_CONTRACT_HEADER,
  WORK_PHONE_CONTRACT_HEADER_VALUE,
  WORK_PHONE_PLATFORM_REFUSAL_STATUS,
  checkWorkPhoneAssertionConformance,
  type WorkPhonePlatformRefusalCode,
} from "@atum/protocol";
import { connectAssertionSigner } from "../atum-connect-assertion";
import { workPhoneAssertionSigner } from "../atum-work-phone-assertion";
import { CloudAuthorityError } from "../cloud-execution-authority";
import { domainRpcError } from "../domain-rpc-error";
import {
  matrixDomainHandler,
  type MasAuthority,
  type MatrixAuthorityConfig,
  type Rpc,
} from "../matrix-authority";
import {
  isAllowedWorkPhoneEndpoint,
  matrixWorkPhone,
  verifyWorkPhoneEnvironmentSignature,
  verifyWorkPhoneP256Signature,
} from "../work-phone";
import { WORK_OPERATIONS, isWorkOperation, workBodyLimit, workOperation } from "../work-route";
import { GET as getWorkPhoneJwks } from "../../app/api/work/phone/jwks/route";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "../../../../..");

function loadJson<T = unknown>(relPath: string): T {
  return JSON.parse(readFileSync(path.join(REPO_ROOT, relPath), "utf8")) as T;
}

const SIG_VECTORS = loadJson<{
  publicKeys: Record<string, { spkiB64u: string; kid: string; pem?: string }>;
  cases: Array<{
    id: string;
    domain: "RegisterPhone" | "MintRequest" | "HostStatement" | "ProjectAttestation" | "Reply" | "Answer" | "Decision";
    keyName: string;
    payload: Record<string, unknown>;
    sig: string;
    tamperedSig: string;
    expectValid: boolean;
    environmentSig?: string;
    tamperedEnvironmentSig?: string;
    environmentKeyName?: string;
  }>;
}>("spec/work-phone/v1/fixtures/vectors/signatures.vectors.json");

const ME_VECTORS = loadJson<{
  cases: Array<{
    id: string;
    caller: "native" | "browser";
    capabilitiesHeaderPresent: boolean;
    flagEnabled: boolean;
    audience: "internal" | "public" | "lookup_failed";
    targetAudience: "internal" | "public";
    body: Record<string, unknown>;
    compactJsonSha256: string;
    byteIdenticalTo: string | null;
  }>;
}>("spec/mobile-native-api/v1.6/fixtures/vectors/me-byte-identity-b1-b6.vectors.json");

const OWNER = "22222222-2222-4222-8222-222222222222";
const MAC_ID = "11111111-1111-4111-8111-111111111111";
const PHONE_ID = "44444444-4444-4444-8444-444444444444";
const ISSUER = "https://auth.atum.test/";
const SUBJECT = "01JPHNUSER0000000000000001";
const IOS_DOMAIN_CLIENT = "01M4AFFPZJKYKMRFVGWZ1GP3FJ";
const IOS_COMBINED_CLIENT = "01MDQW96M08CJ0D1ZS9C69PAMX";
const MAC_DOMAIN_CLIENT = "01H00000000000000000000001";
const BROWSER_DOMAIN_CLIENT = "01H00000000000000000000002";
const BROWSER_ORIGIN = "https://app.atum.test";

const BASE_CONFIG: MatrixAuthorityConfig = {
  issuer: ISSUER,
  nativeClientId: MAC_DOMAIN_CLIENT,
  introspectionClientId: "introspect-client",
  introspectionClientSecret: "introspect-secret",
  operatorClientId: "operator-client",
  operatorClientSecret: "operator-secret",
  adminBaseUrl: "https://admin.atum.test/",
  iosDomainClientId: IOS_DOMAIN_CLIENT,
  iosMatrixClientId: "01M4AFFPZJKYKMRFVGWZ1GP3FK",
  iosCombinedClientId: IOS_COMBINED_CLIENT,
  browser: {
    clientId: BROWSER_DOMAIN_CLIENT,
    origins: [BROWSER_ORIGIN],
  },
};

function makeSignerEnv() {
  const pair = generateKeyPairSync("ed25519");
  const d = pair.privateKey.export({ format: "jwk" }).d!;
  const kid = createHash("sha256")
    .update(pair.publicKey.export({ format: "der", type: "spki" }))
    .digest("base64url");
  return {
    ATUM_WORK_PHONE_ASSERTION_PRIVATE_KEY: d,
    ATUM_WORK_PHONE_ASSERTION_KEY_ID: kid,
    ATUM_WORK_PHONE_ASSERTION_ISSUER: "https://api.atum.test",
  };
}

afterEach(() => {
  vi.unstubAllEnvs();
  vi.restoreAllMocks();
});

// ---------------------------------------------------------------------------
// 1. P-0: /api/matrix/v1/me capability negotiation & B-1..B-6 byte identity
// ---------------------------------------------------------------------------

describe("P-0 GET /api/matrix/v1/me capability negotiation (spec/mobile-native-api/v1.6)", () => {
  it("matches every frozen B-1..B-6 byte-identity vector sha256 exactly", async () => {
    const outputs = new Map<string, string>();
    for (const vec of ME_VECTORS.cases) {
      const notes: Array<{ event: string; fields: Record<string, unknown> }> = [];
      const isBrowser = vec.caller === "browser";
      const mas: MasAuthority = {
        async userStatus() {
          return "active";
        },
        async introspect() {
          return {
            active: true,
            client_id: isBrowser ? BROWSER_DOMAIN_CLIENT : IOS_DOMAIN_CLIENT,
            sub: SUBJECT,
            token_type: "access_token",
            scope: "openid",
            nbf: Math.floor(Date.now() / 1000) - 10,
            exp: Math.floor(Date.now() / 1000) + 3600,
          };
        },
        async session() {
          throw new Error("unused");
        },
        async agentUser() {
          throw new Error("unused");
        },
      };
      const rpc: Rpc = async (name) => {
        if (name === "matrix_resolve_principal") {
          return { issuer: ISSUER, subject: SUBJECT, principal: OWNER };
        }
        if (name === "roster_policy_effective") {
          if (vec.audience === "lookup_failed") throw new Error("db_unavailable");
          return { audience: vec.audience };
        }
        throw new Error(`unexpected rpc ${name}`);
      };

      const handle = matrixDomainHandler(
        {
          ...BASE_CONFIG,
          workPhoneEnabled: vec.flagEnabled,
          workPhoneAudience: vec.targetAudience,
          workPhoneCapabilitiesRevision: "cap-rev-1",
        },
        mas,
        rpc,
        undefined,
        undefined,
        undefined,
        undefined,
        (event, fields) => notes.push({ event, fields: { ...fields } }),
        undefined,
        isBrowser ? BASE_CONFIG.browser : undefined,
      );

      const headers: Record<string, string> = { authorization: "Bearer test-token" };
      if (isBrowser) headers.origin = BROWSER_ORIGIN;
      if (vec.capabilitiesHeaderPresent) {
        headers[WORK_PHONE_CAPABILITIES_HEADER] = WORK_PHONE_CAPABILITIES_HEADER_VALUE;
      }

      const res = await handle(new Request("https://api.atum.test/api/matrix/v1/me", { method: "GET", headers }), "me");
      expect(res.status, `case ${vec.id}`).toBe(200);
      const rawText = await res.text();
      const parsed = JSON.parse(rawText) as Record<string, unknown>;
      expect(parsed, `case ${vec.id} body`).toEqual(vec.body);
      expect(rawText, `case ${vec.id} no company_work`).not.toContain("company_work");
      const sha = createHash("sha256").update(rawText, "utf8").digest("hex");
      expect(sha, `case ${vec.id} compactJsonSha256`).toBe(vec.compactJsonSha256);
      outputs.set(vec.id, rawText);

      if (!isBrowser && vec.audience === "lookup_failed") {
        expect(notes).toContainEqual({
          event: "atum_matrix_beta_audience_unavailable",
          fields: { reason: "lookup_failed" },
        });
      }
    }

    for (const vec of ME_VECTORS.cases) {
      if (vec.byteIdenticalTo) {
        expect(outputs.get(vec.id), `${vec.id} === ${vec.byteIdenticalTo}`).toBe(
          outputs.get(vec.byteIdenticalTo),
        );
      }
    }
  });

  it("defaults ATUM_WORK_PHONE_ENABLED to OFF when env vars are unset", async () => {
    vi.stubEnv("ATUM_WORK_PHONE_ENABLED", "");
    vi.stubEnv("ATUM_WORK_PHONE_AUDIENCE", "");
    const mas: MasAuthority = {
      async userStatus() { return "active"; },
      async introspect() {
        return {
          active: true,
          client_id: IOS_DOMAIN_CLIENT,
          sub: SUBJECT,
          token_type: "access_token",
          scope: "openid",
          nbf: Math.floor(Date.now() / 1000) - 10,
          exp: Math.floor(Date.now() / 1000) + 3600,
        };
      },
      async session() { throw new Error("unused"); },
      async agentUser() { throw new Error("unused"); },
    };
    const rpc: Rpc = async (name) => {
      if (name === "matrix_resolve_principal") return { issuer: ISSUER, subject: SUBJECT, principal: OWNER };
      if (name === "roster_policy_effective") return { audience: "internal" };
      throw new Error(`unexpected ${name}`);
    };
    const handle = matrixDomainHandler(BASE_CONFIG, mas, rpc);
    const res = await handle(
      new Request("https://api.atum.test/api/matrix/v1/me", {
        method: "GET",
        headers: {
          authorization: "Bearer test-token",
          [WORK_PHONE_CAPABILITIES_HEADER]: WORK_PHONE_CAPABILITIES_HEADER_VALUE,
        },
      }),
      "me",
    );
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({
      issuer: ISSUER,
      subject: SUBJECT,
      principal: OWNER,
      betaFeatures: true,
      capabilities: { revision: "cap-rev-1", account: {}, companies: {} },
    });
  });
});

// ---------------------------------------------------------------------------
// 2. P-1: Ed25519 Assertion Signer & /api/work/phone/jwks (isolated from Connect)
// ---------------------------------------------------------------------------

describe("P-1 Ed25519 Work Phone Assertion Signer & /api/work/phone/jwks", () => {
  it("mints verifiable atum-work-phone+jwt assertions passing protocol conformance and isolates Connect", async () => {
    const env = makeSignerEnv();
    vi.stubEnv("ATUM_WORK_PHONE_ASSERTION_PRIVATE_KEY", env.ATUM_WORK_PHONE_ASSERTION_PRIVATE_KEY);
    vi.stubEnv("ATUM_WORK_PHONE_ASSERTION_KEY_ID", env.ATUM_WORK_PHONE_ASSERTION_KEY_ID);
    vi.stubEnv("ATUM_WORK_PHONE_ASSERTION_ISSUER", env.ATUM_WORK_PHONE_ASSERTION_ISSUER);

    const jwksRes = await getWorkPhoneJwks();
    expect(jwksRes.status).toBe(200);
    expect(jwksRes.headers.get("cache-control")).toBe("no-store");
    const jwks = (await jwksRes.json()) as { keys: Array<Record<string, unknown>> };
    expect(jwks.keys).toHaveLength(1);
    expect(jwks.keys[0]!.d).toBeUndefined();
    expect(jwks.keys[0]!.kid).toBe(env.ATUM_WORK_PHONE_ASSERTION_KEY_ID);

    const signer = workPhoneAssertionSigner(env);
    const now = 1797140000;
    const minted = signer.mint(
      {
        owner: OWNER,
        purpose: "decide",
        mac: { id: MAC_ID, epoch: 3, route: 7 },
        env: "33333333-3333-4333-8333-333333333333",
        phone: { id: PHONE_ID, epoch: 1 },
        phoneKeyId: SIG_VECTORS.publicKeys.phoneIdentity!.kid,
        grantGen: 4,
        clsGen: 12,
      },
      now,
    );
    expect(minted.expiresAt).toBe(now + 60);

    const [hB64, pB64, sB64] = minted.assertion.split(".");
    const header = JSON.parse(Buffer.from(hB64!, "base64url").toString("utf8"));
    const claims = JSON.parse(Buffer.from(pB64!, "base64url").toString("utf8"));
    expect(header.typ).toBe(WORK_PHONE_ASSERTION_TYP);
    expect(header.alg).toBe("EdDSA");

    const pubKey = createPublicKey({ key: jwks.keys[0]! as CryptoJsonWebKey, format: "jwk" });
    expect(
      verify(null, Buffer.from(`${hB64}.${pB64}`, "utf8"), pubKey, Buffer.from(sB64!, "base64url")),
    ).toBe(true);

    const conformance = checkWorkPhoneAssertionConformance(header, claims, {
      expectedIssuer: "https://api.atum.test",
      expectedOwner: OWNER,
      expectedMacId: MAC_ID,
      expectedMacEpoch: 3,
      expectedMacRoute: 7,
      expectedEnv: "33333333-3333-4333-8333-333333333333",
      expectedPhoneId: PHONE_ID,
      expectedPhoneEpoch: 1,
      expectedPhoneKeyId: SIG_VECTORS.publicKeys.phoneIdentity!.kid,
      expectedPurpose: "decide",
      expectedGrantGen: 4,
      expectedClsGen: 12,
      nowSeconds: now + 10,
    });
    expect(conformance.ok).toBe(true);

    // Connect signer remains completely isolated (fails closed without ATUM_CONNECT_* env vars).
    expect(() => connectAssertionSigner(env)).toThrow("connect_signer_unavailable");
  });

  it("fails closed on missing/mismatched env vars and returns 503 on /api/work/phone/jwks", async () => {
    vi.stubEnv("ATUM_WORK_PHONE_ASSERTION_PRIVATE_KEY", "");
    vi.stubEnv("ATUM_WORK_PHONE_ASSERTION_KEY_ID", "");
    vi.stubEnv("ATUM_WORK_PHONE_ASSERTION_ISSUER", "");
    const res = await getWorkPhoneJwks();
    expect(res.status).toBe(503);
    expect(await res.json()).toEqual({ error: "unavailable" });

    const env = makeSignerEnv();
    expect(() => workPhoneAssertionSigner({ ...env, ATUM_WORK_PHONE_ASSERTION_KEY_ID: "wrong" })).toThrow(
      "work_phone_signer_unavailable",
    );
    expect(() =>
      workPhoneAssertionSigner({ ...env, ATUM_WORK_PHONE_ASSERTION_ISSUER: "http://insecure.test" }),
    ).toThrow("work_phone_policy_unavailable");
  });
});

// ---------------------------------------------------------------------------
// 3. Frozen Cryptographic Signature Vectors (valid + tampered)
// ---------------------------------------------------------------------------

describe("Frozen spec/work-phone/v1 cryptographic signature vectors", () => {
  it("verifies every valid vector and rejects every tampered signature", () => {
    for (const c of SIG_VECTORS.cases) {
      const pub = SIG_VECTORS.publicKeys[c.keyName]!;
      expect(
        verifyWorkPhoneP256Signature(pub.spkiB64u, c.domain, c.payload, c.sig),
        `valid ${c.id}`,
      ).toBe(c.expectValid);
      expect(
        verifyWorkPhoneP256Signature(pub.spkiB64u, c.domain, c.payload, c.tamperedSig),
        `tampered ${c.id}`,
      ).toBe(false);

      if (c.environmentSig && c.environmentKeyName) {
        const envPub = SIG_VECTORS.publicKeys[c.environmentKeyName]!;
        expect(
          verifyWorkPhoneEnvironmentSignature(envPub.pem!, c.payload as never, c.environmentSig),
          `valid envSig ${c.id}`,
        ).toBe(true);
        expect(
          verifyWorkPhoneEnvironmentSignature(envPub.pem!, c.payload as never, c.tamperedEnvironmentSig!),
          `tampered envSig ${c.id}`,
        ).toBe(false);
      }
    }
  });

  it("enforces strict HTTPS origin and subdomain suffix allowlist", () => {
    const suffixes = [".work-tunnel.atum.test"];
    expect(isAllowedWorkPhoneEndpoint("https://mac-a.work-tunnel.atum.test", {}, suffixes)).toBe(true);
    expect(isAllowedWorkPhoneEndpoint("http://mac-a.work-tunnel.atum.test", {}, suffixes)).toBe(false);
    expect(isAllowedWorkPhoneEndpoint("https://work-tunnel.atum.test", {}, suffixes)).toBe(false);
    expect(isAllowedWorkPhoneEndpoint("https://evil-work-tunnel.atum.test", {}, suffixes)).toBe(false);
    expect(isAllowedWorkPhoneEndpoint("https://mac-a.work-tunnel.atum.test/path", {}, suffixes)).toBe(false);
  });
});

// ---------------------------------------------------------------------------
// 4. P-1 Phone Routes (/api/matrix/v1/work/phone/*)
// ---------------------------------------------------------------------------

describe("P-1 Phone Routes (/api/matrix/v1/work/phone/*)", () => {
  const registerReq = loadJson<Record<string, unknown>>("spec/work-phone/v1/fixtures/platform/register.request.accept.json");
  const registerRes = loadJson<Record<string, unknown>>("spec/work-phone/v1/fixtures/platform/register.response.accept.json");
  const registerRotReq = loadJson<Record<string, unknown>>("spec/work-phone/v1/fixtures/platform/register-rotation.request.accept.json");
  const revokeRes = loadJson<Record<string, unknown>>("spec/work-phone/v1/fixtures/platform/revoke.response.accept.json");
  const hostsRes = loadJson<Record<string, unknown>>("spec/work-phone/v1/fixtures/platform/hosts.response.accept.json");
  const mintReq = loadJson<{ deviceServiceId: string; purpose: "read" | "reply" | "decide"; iat: number; nonce: string; sig: string }>(
    "spec/work-phone/v1/fixtures/platform/mint.request.accept.json",
  );
  const hostSetReq = loadJson<{ statement: Record<string, unknown>; ttlMs: number; signature: string; environmentSig: string }>(
    "spec/work-route/v1.7/fixtures/1.7/host-set.request.accept.json",
  );

  function buildPhoneHarness(opts: {
    clientId?: string;
    scope?: string;
    enabled?: boolean;
    audience?: "internal" | "public";
    targetAudience?: "internal" | "public";
    rateAllowed?: boolean;
    nowMs?: number;
    rpc?: Rpc;
  } = {}) {
    const nowMs = opts.nowMs ?? 1797140000 * 1000;
    const nowSec = Math.floor(nowMs / 1000);
    const clientId = opts.clientId ?? IOS_DOMAIN_CLIENT;
    const scope =
      opts.scope
      ?? (clientId === IOS_COMBINED_CLIENT
        ? "openid urn:atum:account urn:matrix:client:api:* urn:matrix:client:device:IOSCOMBINED1"
        : "openid");
    const signerEnv = makeSignerEnv();
    const signer = workPhoneAssertionSigner(signerEnv);

    const mas: Pick<MasAuthority, "introspect"> = {
      async introspect() {
        const wallNowSec = Math.floor(Date.now() / 1000);
        return {
          active: true,
          token_type: "access_token",
          client_id: clientId,
          sub: SUBJECT,
          scope,
          nbf: wallNowSec - 60,
          exp: wallNowSec + 3600,
        };
      },
    };

    const rpc: Rpc = async (name, args) => {
      if (name === "matrix_resolve_principal") {
        return { issuer: ISSUER, subject: SUBJECT, principal: OWNER };
      }
      if (name === "roster_policy_effective") {
        return { audience: opts.audience ?? "internal" };
      }
      if (opts.rpc) return opts.rpc(name, args);
      throw new Error(`unhandled rpc ${name}`);
    };

    const handler = matrixWorkPhone(BASE_CONFIG, mas, rpc, {
      enabled: () => opts.enabled ?? true,
      targetAudience: () => opts.targetAudience ?? "internal",
      signer: () => signer,
      allowedEndpointSuffixes: () => [".work-tunnel.atum.test"],
      nowMs: () => nowMs,
      checkRateLimit: async () => ({ allowed: opts.rateAllowed ?? true, retryAfterSeconds: 60 }),
    });

    return { handler, signer };
  }

  function phoneHeaders(extra: Record<string, string> = {}) {
    return {
      authorization: "Bearer ios-token",
      [WORK_PHONE_CONTRACT_HEADER]: WORK_PHONE_CONTRACT_HEADER_VALUE,
      ...extra,
    };
  }

  it("enforces contract header (426), flag/entitlement/client/header guards (403), and rate limits (429)", async () => {
    const { handler } = buildPhoneHarness();

    // Missing contract header -> 426 contract_unsupported
    const noContract = await handler(
      new Request("https://api.atum.test/api/matrix/v1/work/phone/registration", {
        method: "POST",
        headers: { authorization: "Bearer ios-token", "content-type": "application/json" },
        body: JSON.stringify(registerReq),
      }),
      { kind: "registration" },
    );
    expect(noContract.status).toBe(426);
    expect(await noContract.json()).toEqual({ error: "contract_unsupported" });

    // Cookie or Origin -> 403 capability_off
    for (const badHeader of [{ cookie: "a=b" }, { origin: "https://evil.test" }]) {
      const res = await handler(
        new Request("https://api.atum.test/api/matrix/v1/work/phone/registration", {
          method: "POST",
          headers: phoneHeaders({ "content-type": "application/json", ...badHeader }),
          body: JSON.stringify(registerReq),
        }),
        { kind: "registration" },
      );
      expect(res.status).toBe(403);
      expect(await res.json()).toEqual({ error: "capability_off" });
    }

    // Flag OFF -> 403 capability_off
    const off = buildPhoneHarness({ enabled: false });
    const offRes = await off.handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, {
        method: "GET",
        headers: phoneHeaders(),
      }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(offRes.status).toBe(403);
    expect(await offRes.json()).toEqual({ error: "capability_off" });

    // Mac client token refused (only ios_domain & ios_combined admitted)
    const macCaller = buildPhoneHarness({ clientId: MAC_DOMAIN_CLIENT });
    const macRes = await macCaller.handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, {
        method: "GET",
        headers: phoneHeaders(),
      }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(macRes.status).toBe(403);
    expect(await macRes.json()).toEqual({ error: "capability_off" });

    // Unentitled public user when targetAudience is internal -> 403 capability_off
    const unentitled = buildPhoneHarness({ audience: "public", targetAudience: "internal" });
    const unentitledRes = await unentitled.handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, {
        method: "GET",
        headers: phoneHeaders(),
      }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(unentitledRes.status).toBe(403);
    expect(await unentitledRes.json()).toEqual({ error: "capability_off" });

    // Rate limited -> 429 rate_limited + Retry-After
    const limited = buildPhoneHarness({ rateAllowed: false });
    const limitedRes = await limited.handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, {
        method: "GET",
        headers: phoneHeaders(),
      }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(limitedRes.status).toBe(429);
    expect(limitedRes.headers.get("retry-after")).toBe("60");
    expect(await limitedRes.json()).toEqual({ error: "rate_limited" });
  });

  it("handles POST /registration (initial + rotation + tampered reject) for both ios_domain and ios_combined", async () => {
    for (const clientId of [IOS_DOMAIN_CLIENT, IOS_COMBINED_CLIENT]) {
      const { handler } = buildPhoneHarness({
        clientId,
        rpc: async (name) => {
          if (name === "work_phone_registration") return null;
          if (name === "work_phone_register") return { outcome: "registered", record: registerRes };
          throw new Error(`unexpected ${name}`);
        },
      });
      const res = await handler(
        new Request("https://api.atum.test/api/matrix/v1/work/phone/registration", {
          method: "POST",
          headers: phoneHeaders({ "content-type": "application/json" }),
          body: JSON.stringify(registerReq),
        }),
        { kind: "registration" },
      );
      expect(res.status).toBe(201);
      expect(res.headers.get("cache-control")).toBe("no-store");
      expect(await res.json()).toEqual(registerRes);
    }

    // Verified rotation with previousApproval signature
    let sawPreviousVerified = false;
    const rot = buildPhoneHarness({
      rpc: async (name, args) => {
        if (name === "work_phone_registration") {
          return {
            phoneId: PHONE_ID,
            epoch: 1,
            state: "active",
            identityKey: SIG_VECTORS.publicKeys.phoneIdentity!.spkiB64u,
            identityKeyId: SIG_VECTORS.publicKeys.phoneIdentity!.kid,
            approvalKey: SIG_VECTORS.publicKeys.phonePrevApproval!.spkiB64u,
            approvalKeyId: SIG_VECTORS.publicKeys.phonePrevApproval!.kid,
          };
        }
        if (name === "work_phone_register") {
          sawPreviousVerified = args.p_previous_verified === true;
          return { outcome: "rotated", record: { ...registerRes, epoch: 2 } };
        }
        throw new Error(`unexpected ${name}`);
      },
    });
    const rotRes = await rot.handler(
      new Request("https://api.atum.test/api/matrix/v1/work/phone/registration", {
        method: "POST",
        headers: phoneHeaders({ "content-type": "application/json" }),
        body: JSON.stringify(registerRotReq),
      }),
      { kind: "registration" },
    );
    expect(rotRes.status).toBe(200);
    expect(sawPreviousVerified).toBe(true);

    // Tampered identity signature -> 400 bad_signature (never calls SQL)
    const tampered = structuredClone(registerReq) as { body: Record<string, unknown>; sigs: Record<string, string> };
    tampered.sigs.identity = SIG_VECTORS.cases.find((c) => c.id === "register-identity")!.tamperedSig;
    const badRes = await rot.handler(
      new Request("https://api.atum.test/api/matrix/v1/work/phone/registration", {
        method: "POST",
        headers: phoneHeaders({ "content-type": "application/json" }),
        body: JSON.stringify(tampered),
      }),
      { kind: "registration" },
    );
    expect(badRes.status).toBe(400);
    expect(await badRes.json()).toEqual({ error: "bad_signature" });

    // Golden reject fixtures (control char name, same key, missing prev sig, forbidden owner) -> 400
    for (const rejectFile of [
      "spec/work-phone/v1/fixtures/platform/register-control-char-name.request.reject.json",
      "spec/work-phone/v1/fixtures/platform/register-forbidden-owner.request.reject.json",
      "spec/work-phone/v1/fixtures/platform/register-missing-prev-sig.request.reject.json",
      "spec/work-phone/v1/fixtures/platform/register-same-key.request.reject.json",
    ]) {
      const rejectRes = await rot.handler(
        new Request("https://api.atum.test/api/matrix/v1/work/phone/registration", {
          method: "POST",
          headers: phoneHeaders({ "content-type": "application/json" }),
          body: JSON.stringify(loadJson(rejectFile)),
        }),
        { kind: "registration" },
      );
      expect(rejectRes.status, rejectFile).toBe(400);
      expect(await rejectRes.json()).toEqual({ error: "bad_signature" });
    }
  });

  it("handles DELETE /registration/[phoneId] and GET /[phoneId]/hosts (including Mac without statement)", async () => {
    const { handler } = buildPhoneHarness({
      rpc: async (name) => {
        if (name === "work_phone_revoke") return revokeRes;
        if (name === "work_phone_hosts") return hostsRes;
        throw new Error(`unexpected ${name}`);
      },
    });
    const delRes = await handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/registration/${PHONE_ID}`, {
        method: "DELETE",
        headers: phoneHeaders(),
      }),
      { kind: "registration-item", phoneId: PHONE_ID },
    );
    expect(delRes.status).toBe(200);
    expect(await delRes.json()).toEqual(revokeRes);

    const getHosts = await handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, {
        method: "GET",
        headers: phoneHeaders(),
      }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(getHosts.status).toBe(200);
    const body = (await getHosts.json()) as { hosts: Array<{ access: string; purposes: string[] }> };
    expect(body).toEqual(hostsRes);
    // Mac without pairing/statement is listed, never dropped
    expect(body.hosts.some((h) => h.access === "needs_setup_on_mac" && h.purposes.length === 0)).toBe(true);
  });

  it("handles POST /[phoneId]/assertion with golden fixtures, clock skew, tampered sigs, managed:true, and all refusal codes", async () => {
    const validFacts = {
      owner: OWNER,
      phoneId: PHONE_ID,
      phoneEpoch: 1,
      phoneIdentityKey: SIG_VECTORS.publicKeys.phoneIdentity!.spkiB64u,
      phoneIdentityKeyId: SIG_VECTORS.publicKeys.phoneIdentity!.kid,
      deviceServiceId: MAC_ID,
      macIdentityKey: SIG_VECTORS.publicKeys.macIdentity!.spkiB64u,
      enrollmentEpoch: 3,
      routeEpoch: 7,
      environmentId: "33333333-3333-4333-8333-333333333333",
      environmentKeyPem: SIG_VECTORS.publicKeys.envEd25519!.pem!,
      endpoint: "https://mac-a.work-tunnel.atum.test",
      statement: hostSetReq.statement,
      signature: hostSetReq.signature,
      environmentSignature: hostSetReq.environmentSig,
      issuedAtMs: 1797140000000,
      expiresAtMs: 1797140900000,
      grantGen: 4,
      clsGen: 12,
    };

    const okHarness = buildPhoneHarness({
      nowMs: 1797140000 * 1000,
      rpc: async (name) => {
        if (name === "work_phone_mint_check") return { ok: true, facts: validFacts };
        throw new Error(`unexpected ${name}`);
      },
    });
    const mintRes = await okHarness.handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/assertion`, {
        method: "POST",
        headers: phoneHeaders({ "content-type": "application/json" }),
        body: JSON.stringify(mintReq),
      }),
      { kind: "assertion", phoneId: PHONE_ID },
    );
    expect(mintRes.status).toBe(200);
    const minted = (await mintRes.json()) as { assertion: string; expiresAt: number; endpoint: string };
    expect(minted.expiresAt).toBe(1797140060);
    expect(minted.endpoint).toBe("https://mac-a.work-tunnel.atum.test");

    // Clock skew > 60s -> 400 bad_signature
    const skewHarness = buildPhoneHarness({ nowMs: (1797140000 + 61) * 1000 });
    const skewRes = await skewHarness.handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/assertion`, {
        method: "POST",
        headers: phoneHeaders({ "content-type": "application/json" }),
        body: JSON.stringify(mintReq),
      }),
      { kind: "assertion", phoneId: PHONE_ID },
    );
    expect(skewRes.status).toBe(400);
    expect(await skewRes.json()).toEqual({ error: "bad_signature" });

    // Tampered MintRequest sig -> 400 bad_signature even on host_unknown (no oracle leak)
    const tamperedMint = {
      ...mintReq,
      sig: SIG_VECTORS.cases.find((c) => c.id === "mint-request")!.tamperedSig,
    };
    const oracleGuard = buildPhoneHarness({
      nowMs: 1797140000 * 1000,
      rpc: async () => ({
        ok: false,
        error: "host_unknown",
        phoneIdentityKey: SIG_VECTORS.publicKeys.phoneIdentity!.spkiB64u,
      }),
    });
    const oracleRes = await oracleGuard.handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/assertion`, {
        method: "POST",
        headers: phoneHeaders({ "content-type": "application/json" }),
        body: JSON.stringify(tamperedMint),
      }),
      { kind: "assertion", phoneId: PHONE_ID },
    );
    expect(oracleRes.status).toBe(400);
    expect(await oracleRes.json()).toEqual({ error: "bad_signature" });

    // Tampered HostStatement Mac sig or environmentSig -> 503 host_unavailable
    for (const patch of [
      { signature: SIG_VECTORS.cases.find((c) => c.id === "host-statement")!.tamperedSig },
      { environmentSignature: SIG_VECTORS.cases.find((c) => c.id === "host-statement")!.tamperedEnvironmentSig! },
      { endpoint: "https://mac-a.evil.test", statement: { ...hostSetReq.statement, endpoint: "https://mac-a.evil.test" } },
    ]) {
      const badStmt = buildPhoneHarness({
        nowMs: 1797140000 * 1000,
        rpc: async () => ({ ok: true, facts: { ...validFacts, ...patch } }),
      });
      const r = await badStmt.handler(
        new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/assertion`, {
          method: "POST",
          headers: phoneHeaders({ "content-type": "application/json" }),
          body: JSON.stringify(mintReq),
        }),
        { kind: "assertion", phoneId: PHONE_ID },
      );
      expect(r.status).toBe(503);
      expect(await r.json()).toEqual({ error: "host_unavailable" });
    }

    // managed: true -> 403 host_restricted
    const managedHarness = buildPhoneHarness({
      nowMs: 1797140000 * 1000,
      rpc: async () => ({
        ok: true,
        facts: { ...validFacts, statement: { ...hostSetReq.statement, managed: true } },
      }),
    });
    const managedRes = await managedHarness.handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/assertion`, {
        method: "POST",
        headers: phoneHeaders({ "content-type": "application/json" }),
        body: JSON.stringify(mintReq),
      }),
      { kind: "assertion", phoneId: PHONE_ID },
    );
    expect(managedRes.status).toBe(403);
    expect(await managedRes.json()).toEqual({ error: "host_restricted" });

    // Closed SQL refusal codes pass through with exact HTTP status
    const sqlRefusals: WorkPhonePlatformRefusalCode[] = [
      "phone_unknown",
      "phone_revoked",
      "host_unknown",
      "host_revoked",
      "host_restricted",
      "host_unavailable",
      "not_paired",
    ];
    for (const code of sqlRefusals) {
      const h = buildPhoneHarness({
        nowMs: 1797140000 * 1000,
        rpc: async () => ({
          ok: false,
          error: code,
          ...(code.startsWith("phone_") ? {} : { phoneIdentityKey: SIG_VECTORS.publicKeys.phoneIdentity!.spkiB64u }),
        }),
      });
      const r = await h.handler(
        new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/assertion`, {
          method: "POST",
          headers: phoneHeaders({ "content-type": "application/json" }),
          body: JSON.stringify(mintReq),
        }),
        { kind: "assertion", phoneId: PHONE_ID },
      );
      expect(r.status, code).toBe(WORK_PHONE_PLATFORM_REFUSAL_STATUS[code]);
      expect(await r.json()).toEqual({ error: code });
    }
  });
});

// ---------------------------------------------------------------------------
// 5. P-1 6 Mac Operations on work-route (spec/work-route/v1.7)
// ---------------------------------------------------------------------------

describe("P-1 6 Mac work-route operations (spec/work-route/v1.7)", () => {
  const hostSetReq = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/host-set.request.accept.json");
  const hostSetRes = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/host-set.response.accept.json");
  const hostClearReq = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/host-clear.request.accept.json");
  const hostClearRes = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/host-clear.response.accept.json");
  const dirReq = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/directory-read.request.accept.json");
  const dirRes = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/directory-read.response.accept.json");
  const classifyReq = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classify.request.accept.json");
  const classifyPersonalRes = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classify-personal.response.accept.json");
  const classifyC1Res = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classify-c1-company-host.response.accept.json");
  const classifyC2Res = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classify-c2-managed-mac.response.accept.json");
  const classifyC3Res = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classify-c3-company-claim.response.accept.json");
  const clearClsReq = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classification-clear.request.accept.json");
  const clearClsRes = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classification-clear.response.accept.json");
  const readClsReq = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classifications-read.request.accept.json");
  const readClsRes = loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/project-classifications-read.response.accept.json");

  const macIdentityRow = {
    deviceServiceId: MAC_ID,
    enrollmentEpoch: 3,
    identityKey: SIG_VECTORS.publicKeys.macIdentity!.spkiB64u,
    identityKeyId: SIG_VECTORS.publicKeys.macIdentity!.kid,
    state: "active",
  };

  const wpOpts = {
    nowMs: () => 1797140001000,
    allowedEndpointSuffixes: [".work-tunnel.atum.test"],
  };

  it("registers all 6 operations in WORK_OPERATIONS and widens body limit for work_phone_host_set", () => {
    for (const op of [
      "work_phone_host_set",
      "work_phone_host_clear",
      "work_phone_directory_read",
      "work_project_classify",
      "work_project_classification_clear",
      "work_project_classifications_read",
    ]) {
      expect(isWorkOperation(op)).toBe(true);
      expect(WORK_OPERATIONS).toContain(op);
    }
    expect(workBodyLimit("work_phone_host_set")).toBe(16384);
  });

  it("verifies both Mac and environment signatures on work_phone_host_set and rejects all golden reject fixtures", async () => {
    const rpc: Rpc = async (name) => {
      if (name === "work_phone_device_identity") return macIdentityRow;
      if (name === "work_phone_host_set") return hostSetRes;
      throw new Error(`unexpected ${name}`);
    };
    const ok = await workOperation(
      rpc,
      OWNER,
      { operation: "work_phone_host_set", ...hostSetReq },
      null,
      false,
      false,
      false,
      false,
      wpOpts,
    );
    expect(ok).toEqual(hostSetRes);

    // Tampered Mac signature -> 400 bad_signature
    const hostVec = SIG_VECTORS.cases.find((c) => c.id === "host-statement")!;
    await expect(
      workOperation(
        rpc,
        OWNER,
        { operation: "work_phone_host_set", ...hostSetReq, signature: hostVec.tamperedSig },
        null,
        false,
        false,
        false,
        false,
        wpOpts,
      ),
    ).rejects.toMatchObject({ status: 400, reason: "bad_signature" });

    // Tampered Ed25519 environmentSig -> 400 bad_signature
    await expect(
      workOperation(
        rpc,
        OWNER,
        { operation: "work_phone_host_set", ...hostSetReq, environmentSig: hostVec.tamperedEnvironmentSig },
        null,
        false,
        false,
        false,
        false,
        wpOpts,
      ),
    ).rejects.toMatchObject({ status: 400, reason: "bad_signature" });

    // Every frozen v1.7 host-set reject fixture is rejected before touching SQL
    const noCallRpc: Rpc = async () => {
      throw new Error("must not call SQL on invalid request");
    };
    for (const rejectFile of [
      "spec/work-route/v1.7/fixtures/1.7/host-set-exp-not-after-iat.request.reject.json",
      "spec/work-route/v1.7/fixtures/1.7/host-set-forbidden-path.request.reject.json",
      "spec/work-route/v1.7/fixtures/1.7/host-set-lifetime-negative.request.reject.json",
      "spec/work-route/v1.7/fixtures/1.7/host-set-lifetime-overlong.request.reject.json",
      "spec/work-route/v1.7/fixtures/1.7/host-set-lifetime-zero.request.reject.json",
      "spec/work-route/v1.7/fixtures/1.7/host-set-overlong-ttl.request.reject.json",
      "spec/work-route/v1.7/fixtures/1.7/host-set-wrong-contract.request.reject.json",
    ]) {
      await expect(
        workOperation(
          noCallRpc,
          OWNER,
          { operation: "work_phone_host_set", ...loadJson<Record<string, unknown>>(rejectFile) },
          null,
          false,
          false,
          false,
          false,
          wpOpts,
        ),
        rejectFile,
      ).rejects.toBeInstanceOf(CloudAuthorityError);
    }
  });

  it("handles work_phone_host_clear, work_phone_directory_read, work_project_classify (C1-C4), clear, and read", async () => {
    const rpc: Rpc = async (name) => {
      if (name === "work_phone_device_identity") return macIdentityRow;
      if (name === "work_phone_host_clear") return hostClearRes;
      if (name === "work_phone_directory") return dirRes;
      if (name === "work_project_classification_clear") return clearClsRes;
      if (name === "work_project_classifications_read") return readClsRes;
      throw new Error(`unexpected ${name}`);
    };

    expect(await workOperation(rpc, OWNER, { operation: "work_phone_host_clear", ...hostClearReq }, null)).toEqual(hostClearRes);
    expect(await workOperation(rpc, OWNER, { operation: "work_phone_directory_read", ...dirReq }, null)).toEqual(dirRes);
    expect(
      await workOperation(rpc, OWNER, { operation: "work_project_classification_clear", ...clearClsReq }, null),
    ).toEqual(clearClsRes);
    expect(
      await workOperation(rpc, OWNER, { operation: "work_project_classifications_read", ...readClsReq }, null),
    ).toEqual(readClsRes);

    // Reject forbidden owner on clear & directory read
    await expect(
      workOperation(
        rpc,
        OWNER,
        { operation: "work_phone_host_clear", ...loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/host-clear-forbidden-owner.request.reject.json") },
        null,
      ),
    ).rejects.toMatchObject({ status: 400 });
    await expect(
      workOperation(
        rpc,
        OWNER,
        { operation: "work_phone_directory_read", ...loadJson<Record<string, unknown>>("spec/work-route/v1.7/fixtures/1.7/directory-read-forbidden-owner.request.reject.json") },
        null,
      ),
    ).rejects.toMatchObject({ status: 400 });

    // work_project_classify accepts C1, C2, C3, C4 responses after verifying Mac identity signature
    for (const expected of [classifyPersonalRes, classifyC1Res, classifyC2Res, classifyC3Res]) {
      const clsRpc: Rpc = async (name) => {
        if (name === "work_phone_device_identity") return macIdentityRow;
        if (name === "work_project_classify") return expected;
        throw new Error(`unexpected ${name}`);
      };
      expect(
        await workOperation(clsRpc, OWNER, { operation: "work_project_classify", ...classifyReq }, null),
      ).toEqual(expected);
    }

    // Tampered ProjectAttestation signature -> 400 bad_signature
    const attVec = SIG_VECTORS.cases.find((c) => c.id === "project-attestation")!;
    await expect(
      workOperation(
        rpc,
        OWNER,
        { operation: "work_project_classify", ...classifyReq, signature: attVec.tamperedSig },
        null,
      ),
    ).rejects.toMatchObject({ status: 400, reason: "bad_signature" });

    // Golden reject fixtures for project-classify
    for (const rejectFile of [
      "spec/work-route/v1.7/fixtures/1.7/project-classify-forbidden-path.request.reject.json",
      "spec/work-route/v1.7/fixtures/1.7/project-classify-wrong-attestation.request.reject.json",
    ]) {
      await expect(
        workOperation(
          rpc,
          OWNER,
          { operation: "work_project_classify", ...loadJson<Record<string, unknown>>(rejectFile) },
          null,
        ),
        rejectFile,
      ).rejects.toMatchObject({ status: 400 });
    }

    // domainRpcError maps work_phone_* / work_project_* SQL errors cleanly
    expect(domainRpcError("work_phone_revoke", { code: "P0001", message: "matrix_not_found", details: "phone_unknown" }))
      .toMatchObject({ status: 404 });
    expect(domainRpcError("work_phone_register", { code: "PT409", message: "matrix_conflict", details: "phone_limit_reached" }))
      .toMatchObject({ status: 409, reason: "phone_limit_reached" });
    expect(domainRpcError("work_project_classify", { code: "P0001", message: "matrix_denied", details: "host_revoked" }))
      .toMatchObject({ status: 403, reason: "host_revoked" });
  });
});

// ---------------------------------------------------------------------------
// 5. Batch 5C (0679): Single-RPC fast path & 42883/PGRST202 fallback parity
// ---------------------------------------------------------------------------

describe("Batch 5C (0679) work-phone single-RPC fast path & 42883/PGRST202 fallback parity", () => {
  const revokeRes = loadJson<Record<string, unknown>>("spec/work-phone/v1/fixtures/platform/revoke.response.accept.json");
  const hostsRes = loadJson<Record<string, unknown>>("spec/work-phone/v1/fixtures/platform/hosts.response.accept.json");
  const mintReq = loadJson<{ deviceServiceId: string; purpose: "read" | "reply" | "decide"; iat: number; nonce: string; sig: string }>(
    "spec/work-phone/v1/fixtures/platform/mint.request.accept.json",
  );
  const hostSetReq = loadJson<{ statement: Record<string, unknown>; ttlMs: number; signature: string; environmentSig: string }>(
    "spec/work-route/v1.7/fixtures/1.7/host-set.request.accept.json",
  );

  const validFacts = {
    owner: OWNER,
    phoneId: PHONE_ID,
    phoneEpoch: 1,
    phoneIdentityKey: SIG_VECTORS.publicKeys.phoneIdentity!.spkiB64u,
    phoneIdentityKeyId: SIG_VECTORS.publicKeys.phoneIdentity!.kid,
    deviceServiceId: MAC_ID,
    macIdentityKey: SIG_VECTORS.publicKeys.macIdentity!.spkiB64u,
    enrollmentEpoch: 3,
    routeEpoch: 7,
    environmentId: "33333333-3333-4333-8333-333333333333",
    environmentKeyPem: SIG_VECTORS.publicKeys.envEd25519!.pem!,
    endpoint: "https://mac-a.work-tunnel.atum.test",
    statement: hostSetReq.statement,
    signature: hostSetReq.signature,
    environmentSignature: hostSetReq.environmentSig,
    issuedAtMs: 1797140000000,
    expiresAtMs: 1797140900000,
    grantGen: 4,
    clsGen: 12,
  };

  function makeMas(): Pick<MasAuthority, "introspect"> {
    return {
      async introspect() {
        const wallNowSec = Math.floor(Date.now() / 1000);
        return {
          active: true,
          token_type: "access_token",
          client_id: IOS_DOMAIN_CLIENT,
          sub: SUBJECT,
          scope: "openid",
          nbf: wallNowSec - 60,
          exp: wallNowSec + 3600,
        };
      },
    };
  }

  function hdrs(extra: Record<string, string> = {}) {
    return {
      authorization: "Bearer ios-token",
      [WORK_PHONE_CONTRACT_HEADER]: WORK_PHONE_CONTRACT_HEADER_VALUE,
      ...extra,
    };
  }

  it("collapses hosts, revoke, and assertion to 1 RPC each when 0679 is installed", async () => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const signer = workPhoneAssertionSigner(makeSignerEnv());
    const rpc: Rpc = async (name, args) => {
      calls.push({ name, args });
      if (name === "work_phone_hosts_admitted") {
        return { status: "ok", ownerPrincipal: OWNER, result: hostsRes };
      }
      if (name === "work_phone_revoke_admitted") {
        return { status: "ok", ownerPrincipal: OWNER, result: revokeRes };
      }
      if (name === "work_phone_mint_admitted") {
        return { status: "ok", ownerPrincipal: OWNER, result: { ok: true, facts: validFacts } };
      }
      throw new Error(`unexpected rpc ${name}`);
    };

    const handler = matrixWorkPhone(BASE_CONFIG, makeMas(), rpc, {
      enabled: () => true,
      targetAudience: () => "internal",
      signer: () => signer,
      allowedEndpointSuffixes: () => [".work-tunnel.atum.test"],
      nowMs: () => 1797140000 * 1000,
    });

    // 1. GET /hosts -> 1 RPC
    calls.length = 0;
    const hRes = await handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, { method: "GET", headers: hdrs() }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(hRes.status).toBe(200);
    expect(await hRes.json()).toEqual(hostsRes);
    expect(calls.map((c) => c.name)).toEqual(["work_phone_hosts_admitted"]);

    // 2. DELETE /registration/[phoneId] -> 1 RPC
    calls.length = 0;
    const rRes = await handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/registration/${PHONE_ID}`, { method: "DELETE", headers: hdrs() }),
      { kind: "registration-item", phoneId: PHONE_ID },
    );
    expect(rRes.status).toBe(200);
    expect(await rRes.json()).toEqual(revokeRes);
    expect(calls.map((c) => c.name)).toEqual(["work_phone_revoke_admitted"]);

    // 3. POST /[phoneId]/assertion -> 1 RPC
    calls.length = 0;
    const mRes = await handler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/assertion`, {
        method: "POST",
        headers: hdrs({ "content-type": "application/json" }),
        body: JSON.stringify(mintReq),
      }),
      { kind: "assertion", phoneId: PHONE_ID },
    );
    expect(mRes.status).toBe(200);
    expect((await mRes.json()).endpoint).toBe("https://mac-a.work-tunnel.atum.test");
    expect(calls.map((c) => c.name)).toEqual(["work_phone_mint_admitted"]);
  });

  it("preserves rate-limit, entitlement, refusal, and non-fallback 503 semantics on the 0679 path", async () => {
    const signer = workPhoneAssertionSigner(makeSignerEnv());

    // Rate limited -> 429 + Retry-After
    const rlHandler = matrixWorkPhone(
      BASE_CONFIG,
      makeMas(),
      async () => ({ status: "rate_limited", retryAfterSeconds: 47 }),
      { enabled: () => true, targetAudience: () => "internal", signer: () => signer },
    );
    const rlRes = await rlHandler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, { method: "GET", headers: hdrs() }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(rlRes.status).toBe(429);
    expect(rlRes.headers.get("retry-after")).toBe("47");
    expect(await rlRes.json()).toEqual({ error: "rate_limited" });

    // Capability off -> 403 capability_off
    const capHandler = matrixWorkPhone(
      BASE_CONFIG,
      makeMas(),
      async () => ({ status: "capability_off" }),
      { enabled: () => true, targetAudience: () => "internal", signer: () => signer },
    );
    const capRes = await capHandler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, { method: "GET", headers: hdrs() }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(capRes.status).toBe(403);
    expect(await capRes.json()).toEqual({ error: "capability_off" });

    // Refusal -> phone_revoked (403)
    const revHandler = matrixWorkPhone(
      BASE_CONFIG,
      makeMas(),
      async () => ({ status: "refusal", error: "phone_revoked" }),
      { enabled: () => true, targetAudience: () => "internal", signer: () => signer },
    );
    const revRes = await revHandler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, { method: "GET", headers: hdrs() }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(revRes.status).toBe(403);
    expect(await revRes.json()).toEqual({ error: "phone_revoked" });

    // Genuine 503 error must NOT fall back to legacy RPCs
    const errCalls: string[] = [];
    const errHandler = matrixWorkPhone(
      BASE_CONFIG,
      makeMas(),
      async (name) => {
        errCalls.push(name);
        throw new CloudAuthorityError(503, "unavailable");
      },
      { enabled: () => true, targetAudience: () => "internal", signer: () => signer },
    );
    const errRes = await errHandler(
      new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, { method: "GET", headers: hdrs() }),
      { kind: "hosts", phoneId: PHONE_ID },
    );
    expect(errRes.status).toBe(503);
    expect(await errRes.json()).toEqual({ error: "unavailable" });
    expect(errCalls).toEqual(["work_phone_hosts_admitted"]);
  });

  it.each(["42883", "PGRST202"] as const)(
    "falls back cleanly to the legacy 4-RPC sequence on %s without double-reading request bodies",
    async (missingCode) => {
      const calls: string[] = [];
      const signer = workPhoneAssertionSigner(makeSignerEnv());
      const rpc: Rpc = async (name) => {
        calls.push(name);
        if (name === "work_phone_hosts_admitted" || name === "work_phone_revoke_admitted" || name === "work_phone_mint_admitted") {
          throw Object.assign(new CloudAuthorityError(503, "unavailable"), { code: missingCode });
        }
        if (name === "matrix_resolve_principal") return { issuer: ISSUER, subject: SUBJECT, principal: OWNER };
        if (name === "roster_policy_effective") return { audience: "internal" };
        if (name === "check_rate_limit") return [{ allowed: true, retry_after_seconds: 60 }];
        if (name === "work_phone_hosts") return hostsRes;
        if (name === "work_phone_revoke") return revokeRes;
        if (name === "work_phone_mint_check") return { ok: true, facts: validFacts };
        throw new Error(`unexpected rpc ${name}`);
      };

      const handler = matrixWorkPhone(BASE_CONFIG, makeMas(), rpc, {
        enabled: () => true,
        targetAudience: () => "internal",
        signer: () => signer,
        allowedEndpointSuffixes: () => [".work-tunnel.atum.test"],
        nowMs: () => 1797140000 * 1000,
      });

      // hosts fallback
      calls.length = 0;
      const hRes = await handler(
        new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/hosts`, { method: "GET", headers: hdrs() }),
        { kind: "hosts", phoneId: PHONE_ID },
      );
      expect(hRes.status).toBe(200);
      expect(await hRes.json()).toEqual(hostsRes);
      expect(calls).toEqual([
        "work_phone_hosts_admitted",
        "matrix_resolve_principal",
        "roster_policy_effective",
        "check_rate_limit",
        "work_phone_hosts",
      ]);

      // revoke fallback
      calls.length = 0;
      const rRes = await handler(
        new Request(`https://api.atum.test/api/matrix/v1/work/phone/registration/${PHONE_ID}`, { method: "DELETE", headers: hdrs() }),
        { kind: "registration-item", phoneId: PHONE_ID },
      );
      expect(rRes.status).toBe(200);
      expect(await rRes.json()).toEqual(revokeRes);
      expect(calls).toEqual([
        "work_phone_revoke_admitted",
        "matrix_resolve_principal",
        "roster_policy_effective",
        "check_rate_limit",
        "work_phone_revoke",
      ]);

      // assertion fallback (POST body already parsed once — must NOT throw body-already-read)
      calls.length = 0;
      const mRes = await handler(
        new Request(`https://api.atum.test/api/matrix/v1/work/phone/${PHONE_ID}/assertion`, {
          method: "POST",
          headers: hdrs({ "content-type": "application/json" }),
          body: JSON.stringify(mintReq),
        }),
        { kind: "assertion", phoneId: PHONE_ID },
      );
      expect(mRes.status).toBe(200);
      expect((await mRes.json()).endpoint).toBe("https://mac-a.work-tunnel.atum.test");
      expect(calls).toEqual([
        "work_phone_mint_admitted",
        "matrix_resolve_principal",
        "roster_policy_effective",
        "check_rate_limit",
        "work_phone_mint_check",
      ]);
    },
  );
});
