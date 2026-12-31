import {
  createCipheriv,
  createDecipheriv,
  createHash,
  createPublicKey,
  randomBytes as systemRandomBytes,
  verify,
} from "node:crypto";
import {
  COMPANY_BASE_MAC_CONTRACT_HEADER,
  COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE,
  COMPANY_BASE_MAC_LIMITS,
  COMPANY_BASE_MAC_REFUSAL_STATUS,
  COMPANY_BASE_MAC_SEAL_PURPOSE,
  CompanyBaseMacClearRequestSchema,
  CompanyBaseMacClearResponseSchema,
  CompanyBaseMacGrantMintResponseSchema,
  CompanyBaseMacSetRequestSchema,
  CompanyBaseMacSetResponseSchema,
  CompanyBaseMacStatusResponseSchema,
  companyBaseMacProofBytes,
  companyWorkDecodeBase64Url,
  isAllowedCompanyBaseMacEndpoint,
  isCompanyBaseMacRefusalCode,
  type CompanyBaseMacProofPayload,
  type CompanyBaseMacRefusalCode,
} from "@atum/protocol";
import { companyBaseMacEnabled } from "./company-work-config.ts";
import { verifyCompanyWorkP256RawBytes } from "./company-work.ts";
import { provenDeviceIdentity, signedBodyMatches } from "./device-identity-proof.ts";
import { readBoundedJson as readBoundedJsonBody } from "./http-body.ts";
import {
  introspectedRequestIdentity,
  MatrixAuthorityError,
  nativeDomainAdmission,
  type MasAuthority,
  type MatrixAuthorityConfig,
  type Rpc,
} from "./matrix-authority.ts";
import { cachedMatrixAuthorityConfig, sharedMasAuthority } from "./shared-mas-authority.ts";
import {
  UUID_LOWER_RE,
  asPlainObject as asRecord,
  bearerToken,
  findForbiddenHeader,
  isMissingAdmittedRpcError,
  isMissingPgWrapperRpcError,
  resolveMatrixTransport,
  validIntrospectedAccessToken,
} from "./http-guards.ts";

const UUID_RE = UUID_LOWER_RE;
const SEALED_CREDENTIAL_RE = /^v1\.[A-Za-z0-9_-]{16}\.[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{16,10924}$/u;
const ED25519_SPKI_PREFIX = Buffer.from("302a300506032b6570032100", "hex");
const MAX_BODY_BYTES = 16_384;

export const COMPANY_BASE_MAC_RESPONSE_HEADERS = {
  "Cache-Control": "no-store",
  Pragma: "no-cache",
  Vary: "Authorization",
} as const;

export interface CompanyBaseMacCustody {
  readonly sealingKey: Buffer;
  readonly keyVersion: number;
}

export interface CompanyBaseMacSealBinding {
  readonly companyId: string;
  readonly deviceServiceId: string;
  readonly enrollmentId: string;
  readonly environmentId: string;
  readonly epoch: number;
  readonly endpoint: string;
  readonly expiresAt: number;
}

export type CompanyBaseMacActionKind = "status" | "set" | "clear";

export interface MatrixCompanyBaseMacOptions {
  enabled?: () => boolean;
  custody?: () => CompanyBaseMacCustody | null;
  allowedEndpointSuffixes?: () => readonly string[];
  nowMs?: () => number;
  randomBytes?: (size: number) => Buffer;
}

type CompanyBaseMacAdmissionConfig = Pick<
  MatrixAuthorityConfig,
  "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId" | "macCombinedClientId"
>;

function cleanKeyString(value: string | undefined, max = 128): value is string {
  return Boolean(value && value.length <= max && value.trim() === value && !/[\r\n\0]/u.test(value));
}

export { companyBaseMacEnabled };

export function companyBaseMacAllowedEndpointSuffixes(
  env: Record<string, string | undefined> = process.env,
): readonly string[] {
  const configured = env.ATUM_COMPANY_BASE_MAC_ENDPOINT_SUFFIXES;
  if (configured !== undefined && configured.trim() !== "") {
    return configured
      .split(",")
      .map((s) => s.trim().toLowerCase())
      .filter((s) => s.startsWith(".") && s.length > 2 && !s.includes(".."));
  }
  const macSuffix = env.ATUM_MAC_HOST_SUFFIX?.trim().toLowerCase();
  if (macSuffix && macSuffix.startsWith(".") && macSuffix.length > 2 && !macSuffix.includes("..")) {
    return Array.from(new Set([macSuffix, ...COMPANY_BASE_MAC_LIMITS.allowedEndpointSuffixes]));
  }
  return COMPANY_BASE_MAC_LIMITS.allowedEndpointSuffixes;
}

export function companyBaseMacCustody(
  env: Record<string, string | undefined> = process.env,
): CompanyBaseMacCustody | null {
  const raw = env.ATUM_COMPANY_BASE_MAC_SEALING_KEY ?? env.ATUM_PROVIDER_CONNECTION_SEALING_KEY;
  const rawVersion = env.ATUM_COMPANY_BASE_MAC_SEALING_KEY_VERSION
    ?? env.ATUM_PROVIDER_CONNECTION_SEALING_KEY_VERSION
    ?? "1";
  if (!cleanKeyString(raw, 128) || !/^[1-9][0-9]{0,8}$/u.test(rawVersion)) return null;
  let key: Buffer;
  try {
    key = Buffer.from(raw, "base64url");
  } catch {
    return null;
  }
  if (key.byteLength !== 32 || key.toString("base64url") !== raw) return null;
  return { sealingKey: key, keyVersion: Number(rawVersion) };
}

export function companyBaseMacSealAad(binding: CompanyBaseMacSealBinding): Buffer {
  return Buffer.from(
    `atum.company-base-mac/1\0${COMPANY_BASE_MAC_SEAL_PURPOSE}\0${binding.companyId}\0${binding.deviceServiceId}\0${binding.enrollmentId}\0${binding.environmentId}\0${binding.epoch}\0${binding.endpoint}\0${binding.expiresAt}`,
    "utf8",
  );
}

/** Mint 32 fresh random bytes for a company-scoped Base Mac credential (Standing Rule 2). */
export function mintCompanyBaseMacCredential(
  randomBytes: (size: number) => Buffer = systemRandomBytes,
): string {
  const raw = randomBytes(32);
  if (raw.byteLength !== 32) throw new Error("random_bytes_failed");
  return `cbm_${raw.toString("base64url")}`;
}

/**
 * Seal a company-scoped Base Mac credential with AES-256-GCM and AAD bound to
 * company_base_mac_v1 + company/device/enrollment/environment/epoch/endpoint/expiry.
 */
export function sealCompanyBaseMacCredential(
  plaintext: string,
  custody: CompanyBaseMacCustody,
  binding: CompanyBaseMacSealBinding,
  randomBytes: (size: number) => Buffer = systemRandomBytes,
): string {
  if (!plaintext || plaintext.length < 16 || plaintext.length > 512 || custody.sealingKey.byteLength !== 32) {
    throw new Error("invalid_seal_input");
  }
  const nonce = randomBytes(12);
  if (nonce.byteLength !== 12) throw new Error("invalid_nonce");
  const cipher = createCipheriv("aes-256-gcm", custody.sealingKey, nonce);
  cipher.setAAD(companyBaseMacSealAad(binding));
  const encrypted = Buffer.concat([cipher.update(plaintext, "utf8"), cipher.final()]);
  const sealed = `v1.${nonce.toString("base64url")}.${cipher.getAuthTag().toString("base64url")}.${encrypted.toString("base64url")}`;
  if (!SEALED_CREDENTIAL_RE.test(sealed)) throw new Error("invalid_sealed_envelope");
  return sealed;
}

/**
 * Open a sealed Base Mac credential for trusted broker execution only.
 * Any mismatch in purpose, company, device, enrollment, environment, epoch, endpoint, or expiry fails closed.
 */
export function openCompanyBaseMacCredential(
  sealed: string,
  custody: CompanyBaseMacCustody,
  binding: CompanyBaseMacSealBinding,
): string {
  if (!SEALED_CREDENTIAL_RE.test(sealed) || custody.sealingKey.byteLength !== 32) {
    throw new Error("credential_unavailable");
  }
  try {
    const [, nonceB64, tagB64, cipherB64] = sealed.split(".");
    const decipher = createDecipheriv("aes-256-gcm", custody.sealingKey, Buffer.from(nonceB64!, "base64url"));
    decipher.setAAD(companyBaseMacSealAad(binding));
    decipher.setAuthTag(Buffer.from(tagB64!, "base64url"));
    const plaintext = Buffer.concat([
      decipher.update(Buffer.from(cipherB64!, "base64url")),
      decipher.final(),
    ]);
    const value = plaintext.toString("utf8");
    plaintext.fill(0);
    if (!value || value.length < 16 || value.length > 512) {
      throw new Error("invalid_plaintext");
    }
    return value;
  } catch {
    throw new Error("credential_unavailable");
  }
}

/**
 * Verify an enrolled Mac's device identity signature.
 * Supports Ed25519 SPKI (44-byte DER) and P-256 SPKI (91-byte DER, native device_services registry key).
 */
export function verifyCompanyBaseMacDeviceSignature(
  identityKeySpkiB64u: string,
  bytes: Uint8Array,
  sigB64u: string,
): boolean {
  try {
    const spkiBytes = companyWorkDecodeBase64Url(identityKeySpkiB64u);
    if (!spkiBytes) return false;
    if (
      spkiBytes.byteLength === 44
      && Buffer.from(spkiBytes.subarray(0, ED25519_SPKI_PREFIX.byteLength)).equals(ED25519_SPKI_PREFIX)
    ) {
      const sigBytes = companyWorkDecodeBase64Url(sigB64u);
      if (!sigBytes || sigBytes.byteLength !== 64) return false;
      const key = createPublicKey({ key: Buffer.from(spkiBytes), format: "der", type: "spki" });
      if (key.asymmetricKeyType !== "ed25519") return false;
      return verify(null, Buffer.from(bytes), key, Buffer.from(sigBytes));
    }
    return verifyCompanyWorkP256RawBytes(identityKeySpkiB64u, bytes, sigB64u);
  } catch {
    return false;
  }
}

/**
 * Verify the Work environment Ed25519 countersignature over SHA-256(proofBytes)
 * and return the canonical SHA-256 hex digest of the Ed25519 SPKI DER public key.
 */
export function verifyCompanyBaseMacEnvironmentProof(
  environmentKeyPem: string,
  payload: CompanyBaseMacProofPayload,
  signatureB64u: string,
): string | null {
  try {
    const sigBytes = companyWorkDecodeBase64Url(signatureB64u);
    if (!sigBytes || sigBytes.byteLength !== 64) return null;
    const key = createPublicKey(environmentKeyPem);
    if (key.asymmetricKeyType !== "ed25519") return null;
    const digest = createHash("sha256").update(companyBaseMacProofBytes(payload)).digest();
    if (!verify(null, digest, key, Buffer.from(sigBytes))) return null;
    const spkiDer = key.export({ format: "der", type: "spki" }) as Buffer;
    return createHash("sha256").update(spkiDer).digest("hex");
  } catch {
    return null;
  }
}

export function companyBaseMacErrorResponse(
  code: CompanyBaseMacRefusalCode,
  extra?: { currentEpoch?: number | undefined },
): Response {
  const body: Record<string, unknown> = { error: code };
  if (extra?.currentEpoch !== undefined) body.currentEpoch = extra.currentEpoch;
  return Response.json(body, {
    status: COMPANY_BASE_MAC_REFUSAL_STATUS[code],
    headers: COMPANY_BASE_MAC_RESPONSE_HEADERS,
  });
}

function unwrapSqlResult(
  raw: unknown,
): { ok: true; data: Record<string, unknown> } | { ok: false; error: CompanyBaseMacRefusalCode; currentEpoch?: number | undefined } {
  const rec = asRecord(raw);
  if (!rec || typeof rec.ok !== "boolean") {
    return { ok: false, error: "unavailable" };
  }
  if (!rec.ok) {
    const code = isCompanyBaseMacRefusalCode(rec.error) ? rec.error : "unavailable";
    const currentEpoch = typeof rec.currentEpoch === "number" && Number.isSafeInteger(rec.currentEpoch)
      ? rec.currentEpoch
      : undefined;
    return currentEpoch === undefined
      ? { ok: false, error: code }
      : { ok: false, error: code, currentEpoch };
  }
  return { ok: true, data: rec };
}

/**
 * Trusted broker helper: mints a random opaque turn grant token, persists only its SHA-256 digest
 * in SQL (`atum.company_base_mac_grant_mint`), and returns the token + bound metadata.
 */
export async function mintCompanyBaseMacTurnGrant(
  rpc: Rpc,
  params: {
    companyId: string;
    agentId: string;
    roomIncarnation: string;
    processGeneration: number;
    model: string;
    inputDigest: string;
    ttlSeconds?: number;
    turnId: string;
    heartbeatMaxAgeSeconds?: number;
  },
  randomBytes: (size: number) => Buffer = systemRandomBytes,
): Promise<{ ok: true; grantToken: string; grant: Record<string, unknown> } | { ok: false; error: CompanyBaseMacRefusalCode }> {
  const tokenBytes = randomBytes(32);
  if (tokenBytes.byteLength !== 32) return { ok: false, error: "unavailable" };
  const grantToken = `cbmg_${tokenBytes.toString("base64url")}`;
  const tokenDigest = createHash("sha256").update(grantToken, "utf8").digest("hex");

  const unwrapped = unwrapSqlResult(
    await rpc("company_base_mac_grant_mint", {
      p_company: params.companyId,
      p_agent: params.agentId,
      p_room_incarnation: params.roomIncarnation,
      p_process_generation: params.processGeneration,
      p_model: params.model,
      p_input_digest: params.inputDigest,
      p_token_digest: tokenDigest,
      p_ttl_seconds: params.ttlSeconds ?? 60,
      p_turn_id: params.turnId,
      p_heartbeat_max_age_seconds: params.heartbeatMaxAgeSeconds ?? COMPANY_BASE_MAC_LIMITS.defaultHeartbeatMaxAgeSeconds,
    }),
  );
  if (!unwrapped.ok) return { ok: false, error: unwrapped.error };
  const wire = CompanyBaseMacGrantMintResponseSchema.safeParse({ ...unwrapped.data, grantToken });
  if (!wire.success) return { ok: false, error: "unavailable" };
  const { grantToken: token, ...grant } = wire.data;
  if (
    grant.companyId !== params.companyId || grant.agentId !== params.agentId
    || grant.roomIncarnation !== params.roomIncarnation || grant.processGeneration !== params.processGeneration
    || grant.model !== params.model || grant.inputDigest !== params.inputDigest
    || !isAllowedCompanyBaseMacEndpoint(grant.endpoint, companyBaseMacAllowedEndpointSuffixes())
  ) return { ok: false, error: "unavailable" };
  return { ok: true, grantToken: token, grant };
}

/**
 * Trusted broker helper: redeems an opaque turn grant online and opens the sealed credential in memory.
 * The opened credential must NEVER be serialized to HTTP replies, SQL, prompts, or logs.
 */
export async function redeemCompanyBaseMacTurnGrant(
  rpc: Rpc,
  custody: CompanyBaseMacCustody,
  params: {
    grantToken: string;
    companyId: string;
    agentId: string;
    roomIncarnation: string;
    processGeneration: number;
    deviceServiceId: string;
    epoch: number;
    model: string;
    inputDigest: string;
    heartbeatMaxAgeSeconds?: number;
  },
): Promise<
  | {
    ok: true;
    grantId: string;
    endpoint: string;
    environmentId: string;
    environmentKeySha256: string;
    credential: string;
  }
  | { ok: false; error: CompanyBaseMacRefusalCode }
> {
  const tokenDigest = createHash("sha256").update(params.grantToken, "utf8").digest("hex");
  const unwrapped = unwrapSqlResult(
    await rpc("company_base_mac_grant_redeem", {
      p_token_digest: tokenDigest,
      p_company: params.companyId,
      p_agent: params.agentId,
      p_room_incarnation: params.roomIncarnation,
      p_process_generation: params.processGeneration,
      p_device_service_id: params.deviceServiceId,
      p_epoch: params.epoch,
      p_model: params.model,
      p_input_digest: params.inputDigest,
      p_heartbeat_max_age_seconds: params.heartbeatMaxAgeSeconds ?? COMPANY_BASE_MAC_LIMITS.defaultHeartbeatMaxAgeSeconds,
    }),
  );
  if (!unwrapped.ok) return { ok: false, error: unwrapped.error };
  const data = unwrapped.data;
  if (
    typeof data.grantId !== "string"
    || typeof data.endpoint !== "string"
    || !isAllowedCompanyBaseMacEndpoint(data.endpoint, companyBaseMacAllowedEndpointSuffixes())
    || data.credentialKeyVersion !== custody.keyVersion
    || data.companyId !== params.companyId || data.agentId !== params.agentId
    || data.roomIncarnation !== params.roomIncarnation || data.processGeneration !== params.processGeneration
    || data.deviceServiceId !== params.deviceServiceId || data.epoch !== params.epoch
    || data.model !== params.model || data.inputDigest !== params.inputDigest
    || typeof data.enrollmentId !== "string"
    || typeof data.environmentId !== "string"
    || typeof data.environmentKeySha256 !== "string"
    || typeof data.credentialRef !== "string"
    || typeof data.baseMacExpiresAtEpoch !== "number"
  ) {
    return { ok: false, error: "unavailable" };
  }
  try {
    const credential = openCompanyBaseMacCredential(data.credentialRef, custody, {
      companyId: params.companyId,
      deviceServiceId: params.deviceServiceId,
      enrollmentId: data.enrollmentId,
      environmentId: data.environmentId,
      epoch: params.epoch,
      endpoint: data.endpoint,
      expiresAt: data.baseMacExpiresAtEpoch,
    });
    return {
      ok: true,
      grantId: data.grantId,
      endpoint: data.endpoint,
      environmentId: data.environmentId,
      environmentKeySha256: data.environmentKeySha256,
      credential,
    };
  } catch {
    return { ok: false, error: "unavailable" };
  }
}

/**
 * Authenticated Matrix API handler for `/api/matrix/v1/companies/{companyId}/base-mac`.
 *   GET    -> metadata-only status (zero raw credentials)
 *   POST   -> set/replace Base Mac with enrolled-Mac + Work-environment possession proofs,
 *             independent trusted endpoint validation, and AAD-bound credential sealing
 *   DELETE -> clear Base Mac (works even when old Mac is offline)
 */
export function matrixCompanyBaseMac(
  config: CompanyBaseMacAdmissionConfig,
  mas: Pick<MasAuthority, "introspect">,
  rpc: Rpc,
  options: MatrixCompanyBaseMacOptions = {},
) {
  const native = nativeDomainAdmission(config);
  const isEnabled = options.enabled ?? (() => companyBaseMacEnabled(process.env));
  const getCustody = options.custody ?? (() => companyBaseMacCustody(process.env));
  const getAllowedSuffixes =
    options.allowedEndpointSuffixes ?? (() => companyBaseMacAllowedEndpointSuffixes(process.env));
  const getNowMs = options.nowMs ?? (() => Date.now());
  const getRandomBytes = options.randomBytes ?? systemRandomBytes;

  return async (request: Request, companyId: string): Promise<Response> => {
    try {
      if (findForbiddenHeader(request.headers)) return companyBaseMacErrorResponse("capability_off");

      if (request.method !== "GET" && request.method !== "POST" && request.method !== "DELETE") {
        return new Response(null, {
          status: 405,
          headers: { ...COMPANY_BASE_MAC_RESPONSE_HEADERS, Allow: "GET, POST, DELETE" },
        });
      }

      const url = new URL(request.url);
      if (url.search) return companyBaseMacErrorResponse("invalid");

      if (request.headers.get(COMPANY_BASE_MAC_CONTRACT_HEADER) !== COMPANY_BASE_MAC_CONTRACT_HEADER_VALUE) {
        return companyBaseMacErrorResponse("contract_unsupported");
      }

      if (!isEnabled()) return companyBaseMacErrorResponse("capability_off");

      const token = bearerToken(request);
      if (!token) {
        return companyBaseMacErrorResponse("unauthenticated");
      }

      const nowMs = getNowMs();
      const nowSec = Math.floor(nowMs / 1000);
      const introspected = validIntrospectedAccessToken(await mas.introspect(token), native.issuer, nowSec);
      if (!introspected) {
        return companyBaseMacErrorResponse("unauthenticated");
      }

      if (!resolveMatrixTransport(config, introspected.client_id)) {
        return companyBaseMacErrorResponse("capability_off");
      }

      const identity = introspectedRequestIdentity(
        introspected,
        native,
        token,
        request.headers.get("x-atum-matrix-authorization"),
        nowMs,
      );

      const validCompanyId = UUID_RE.test(companyId);

      if (request.method === "GET") {
        let rawStatus: unknown;
        let usedAdmitted = false;
        if (validCompanyId) {
          const text = await request.text().catch(() => null);
          if (text === null || text.length > 0) return companyBaseMacErrorResponse("invalid");
        }
        try {
          rawStatus = await rpc("company_base_mac_admitted", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
            p_operation: "status",
            p_company: validCompanyId ? companyId : null,
          });
          usedAdmitted = true;
        } catch (error) {
          if (!isMissingAdmittedRpcError("company_base_mac_admitted", error)) throw error;
        }
        if (!usedAdmitted) {
          const principalRow = asRecord(
            await rpc("matrix_resolve_principal", {
              p_issuer: identity.issuer,
              p_subject: identity.subject,
            }),
          );
          const actorPrincipal = typeof principalRow?.principal === "string" ? principalRow.principal : null;
          if (!actorPrincipal || !UUID_RE.test(actorPrincipal)) {
            return companyBaseMacErrorResponse("unavailable");
          }
          if (!validCompanyId) {
            return companyBaseMacErrorResponse("authority_denied");
          }
          rawStatus = await rpc("company_base_mac_status", {
            p_actor: actorPrincipal,
            p_company: companyId,
          });
        }
        const unwrapped = unwrapSqlResult(rawStatus);
        if (!unwrapped.ok) return companyBaseMacErrorResponse(unwrapped.error);
        const wire = CompanyBaseMacStatusResponseSchema.safeParse(unwrapped.data);
        if (!wire.success || wire.data.status.companyId !== companyId) {
          return companyBaseMacErrorResponse("unavailable");
        }
        return Response.json(wire.data, { status: 200, headers: COMPANY_BASE_MAC_RESPONSE_HEADERS });
      }

      if (request.method === "DELETE") {
        let expectedEpoch: number | null = null;
        if (validCompanyId) {
          const text = await request.text().catch(() => null);
          if (text === null || Buffer.byteLength(text, "utf8") > MAX_BODY_BYTES) {
            return companyBaseMacErrorResponse("invalid");
          }
          if (text.length > 0) {
            const contentType = request.headers.get("content-type") ?? "";
            if (contentType.split(";", 1)[0]?.trim().toLowerCase() !== "application/json") {
              return companyBaseMacErrorResponse("invalid");
            }
            let parsedJson: unknown;
            try {
              parsedJson = JSON.parse(text);
            } catch {
              return companyBaseMacErrorResponse("invalid");
            }
            const parsedClear = CompanyBaseMacClearRequestSchema.safeParse(parsedJson);
            if (!parsedClear.success) return companyBaseMacErrorResponse("invalid");
            expectedEpoch = parsedClear.data.expectedEpoch ?? null;
          }
        }

        let rawClear: unknown;
        let usedAdmitted = false;
        try {
          rawClear = await rpc("company_base_mac_admitted", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
            p_operation: "clear",
            p_company: validCompanyId ? companyId : null,
            p_expected_epoch: expectedEpoch,
          });
          usedAdmitted = true;
        } catch (error) {
          if (!isMissingAdmittedRpcError("company_base_mac_admitted", error)) throw error;
        }
        if (!usedAdmitted) {
          const principalRow = asRecord(
            await rpc("matrix_resolve_principal", {
              p_issuer: identity.issuer,
              p_subject: identity.subject,
            }),
          );
          const actorPrincipal = typeof principalRow?.principal === "string" ? principalRow.principal : null;
          if (!actorPrincipal || !UUID_RE.test(actorPrincipal)) {
            return companyBaseMacErrorResponse("unavailable");
          }
          if (!validCompanyId) {
            return companyBaseMacErrorResponse("authority_denied");
          }
          rawClear = await rpc("company_base_mac_clear", {
            p_actor: actorPrincipal,
            p_company: companyId,
            p_expected_epoch: expectedEpoch,
          });
        }
        const unwrapped = unwrapSqlResult(rawClear);
        if (!unwrapped.ok) {
          return companyBaseMacErrorResponse(unwrapped.error, { currentEpoch: unwrapped.currentEpoch });
        }
        const wire = CompanyBaseMacClearResponseSchema.safeParse(unwrapped.data);
        if (!wire.success || wire.data.status.companyId !== companyId) {
          return companyBaseMacErrorResponse("unavailable");
        }
        const { revocation } = wire.data;
        if (revocation?.changed && revocation.clearedEpoch !== null) {
          // The clear is committed. Stop the runs SQL selected for the epoch it
          // retired; a failed delivery never changes this response.
          await import("./scoped-work-relay.ts").then(relay => relay.stopWithdrawnScopedWork(rpc,
            "scoped_work_cleared_targets", { p_company: companyId, p_cleared_epoch: revocation.clearedEpoch }), () => undefined);
        }
        return Response.json(wire.data, { status: 200, headers: COMPANY_BASE_MAC_RESPONSE_HEADERS });
      }

      const principalRow = asRecord(
        await rpc("matrix_resolve_principal", {
          p_issuer: identity.issuer,
          p_subject: identity.subject,
        }),
      );
      const actorPrincipal = typeof principalRow?.principal === "string" ? principalRow.principal : null;
      if (!actorPrincipal || !UUID_RE.test(actorPrincipal)) {
        return companyBaseMacErrorResponse("unavailable");
      }

      if (!validCompanyId) {
        return companyBaseMacErrorResponse("authority_denied");
      }

      // POST -> Set/replace Company Base Mac
      const contentType = request.headers.get("content-type") ?? "";
      if (contentType.split(";", 1)[0]?.trim().toLowerCase() !== "application/json") {
        return companyBaseMacErrorResponse("invalid");
      }
      let rawBody: unknown;
      try {
        rawBody = await readBoundedJsonBody(request, MAX_BODY_BYTES, {
          checkContentLength: "decimal",
          requireBody: true,
          requireNonEmpty: true,
        });
      } catch {
        return companyBaseMacErrorResponse("invalid");
      }

      const parsed = CompanyBaseMacSetRequestSchema.safeParse(rawBody);
      if (!parsed.success) return companyBaseMacErrorResponse("invalid");
      const req = parsed.data;
      const { proof, environmentProof, ...bodyWithoutProofs } = req;

      // 1. Independent trusted endpoint verification (no arbitrary URL).
      if (!isAllowedCompanyBaseMacEndpoint(req.endpoint, getAllowedSuffixes())) {
        return companyBaseMacErrorResponse("invalid_endpoint");
      }

      // 2. Expiry bounds check.
      const expiryDelta = req.expiresAt - nowSec;
      if (
        expiryDelta <= COMPANY_BASE_MAC_LIMITS.minExpirySeconds
        || expiryDelta > COMPANY_BASE_MAC_LIMITS.maxExpirySeconds
      ) {
        return companyBaseMacErrorResponse("invalid_expiry");
      }

      // 3. Proof envelope, freshness, and canonical bodyDigest verification.
      const payload = proof.payload;
      const proofTtl = payload.expiresAt - nowSec;
      if (
        payload.operation !== "company_base_mac_set"
        || payload.companyId !== companyId
        || payload.deviceServiceId !== req.deviceServiceId
        || payload.enrollmentId !== req.enrollmentId
        || payload.enrollmentEpoch !== req.enrollmentEpoch
        || payload.environmentId !== req.environmentId
        || payload.expectedEpoch !== req.expectedEpoch
        || payload.endpoint !== req.endpoint
        || proofTtl <= 0
        || proofTtl > COMPANY_BASE_MAC_LIMITS.proofMaxTtlSeconds
        || !signedBodyMatches(bodyWithoutProofs, payload.bodyDigest)
      ) {
        return companyBaseMacErrorResponse("bad_proof");
      }

      // 4. Enrolled Mac possession proof via shared device-identity-proof registry helper.
      const proofBytes = companyBaseMacProofBytes(payload);
      let verifiedDevice;
      try {
        verifiedDevice = await provenDeviceIdentity(
          rpc,
          actorPrincipal,
          { deviceServiceId: req.deviceServiceId, enrollmentEpoch: req.enrollmentEpoch },
          (identityKey) => verifyCompanyBaseMacDeviceSignature(identityKey, proofBytes, proof.signature),
        );
      } catch {
        return companyBaseMacErrorResponse("unavailable");
      }
      if (!verifiedDevice) {
        return companyBaseMacErrorResponse("bad_proof");
      }

      // 5. Work environment Ed25519 possession countersignature.
      const environmentKeySha256 = verifyCompanyBaseMacEnvironmentProof(
        environmentProof.environmentKeyPem,
        payload,
        environmentProof.signature,
      );
      if (!environmentKeySha256 || environmentKeySha256 !== payload.environmentKeySha256) {
        return companyBaseMacErrorResponse("bad_proof");
      }

      // 6. Mint and seal company-scoped random credential bound to exact target epoch & parameters.
      const custody = getCustody();
      if (!custody) {
        return companyBaseMacErrorResponse("unavailable");
      }
      const targetEpoch = req.expectedEpoch + 1;
      let credentialRef: string;
      try {
        const rawCredential = mintCompanyBaseMacCredential(getRandomBytes);
        credentialRef = sealCompanyBaseMacCredential(
          rawCredential,
          custody,
          {
            companyId,
            deviceServiceId: req.deviceServiceId,
            enrollmentId: req.enrollmentId,
            environmentId: req.environmentId,
            epoch: targetEpoch,
            endpoint: req.endpoint,
            expiresAt: req.expiresAt,
          },
          getRandomBytes,
        );
      } catch {
        return companyBaseMacErrorResponse("unavailable");
      }

      // 7. Commit atomically under SQL lock (rechecks hold, role, device, nonce replay, monotonic epoch).
      const unwrapped = unwrapSqlResult(
        await rpc("company_base_mac_set", {
          p_actor: actorPrincipal,
          p_company: companyId,
          p_input: {
            deviceServiceId: req.deviceServiceId,
            enrollmentId: req.enrollmentId,
            enrollmentEpoch: req.enrollmentEpoch,
            environmentId: req.environmentId,
            environmentKeySha256,
            endpoint: req.endpoint,
            expectedEpoch: req.expectedEpoch,
            expiresAt: req.expiresAt,
          },
          p_proof: payload,
          p_verified_key_id: verifiedDevice.identityKeyId,
          p_credential_ref: credentialRef,
          p_credential_key_version: custody.keyVersion,
        }),
      );
      if (!unwrapped.ok) {
        return companyBaseMacErrorResponse(unwrapped.error, { currentEpoch: unwrapped.currentEpoch });
      }
      const wire = CompanyBaseMacSetResponseSchema.safeParse(unwrapped.data);
      if (!wire.success || wire.data.status.companyId !== companyId) {
        return companyBaseMacErrorResponse("unavailable");
      }
      return Response.json(wire.data, { status: 200, headers: COMPANY_BASE_MAC_RESPONSE_HEADERS });
    } catch (error) {
      if (error instanceof MatrixAuthorityError) {
        if (error.status === 401) return companyBaseMacErrorResponse("unauthenticated");
        if (error.status === 403) return companyBaseMacErrorResponse("authority_denied");
        if (error.status === 400) return companyBaseMacErrorResponse("invalid");
      }
      return companyBaseMacErrorResponse("unavailable");
    }
  };
}

/**
 * Self-contained Next.js route entrypoint for `/api/matrix/v1/companies/[companyId]/base-mac`.
 * Reuses Supabase service-role client & MAS authority directly without modifying matrix-domain-server.ts.
 */
export async function handleMatrixCompanyBaseMac(request: Request, companyId: string): Promise<Response> {
  const config = cachedMatrixAuthorityConfig(process.env);
  if (!config) return companyBaseMacErrorResponse("unavailable");
  const { createServiceRoleClient } = await import("./supabase/service.ts");
  const rpc: Rpc = async (name, args, options) => {
    const service = createServiceRoleClient();
    if (!service) throw new MatrixAuthorityError(503);
    const query = service.schema("atum").rpc(name, args);
    const { data, error } = await (options?.signal ? query.abortSignal(options.signal) : query);
    if (error) {
      if (name === "company_base_mac_admitted" && isMissingPgWrapperRpcError(name, error)) {
        throw Object.assign(new MatrixAuthorityError(503), { code: error.code, missingRpc: name });
      }
      throw new MatrixAuthorityError(503);
    }
    return data;
  };
  const handler = matrixCompanyBaseMac(config, sharedMasAuthority(config), rpc);
  return handler(request, companyId);
}
