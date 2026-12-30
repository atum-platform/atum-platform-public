import { createHash, createPublicKey, verify } from "node:crypto";
import { readBoundedJson as readBoundedJsonBody } from "./http-body.ts";
import {
  NO_STORE_HEADERS,
  UUID_LOWER_RE,
  asPlainObject as asRecord,
  bearerToken,
  findForbiddenHeader,
  hasJsonContentType,
  noStoreJson,
  validIntrospectedAccessToken,
} from "./http-guards.ts";
import {
  WORK_PHONE_CONTRACT_HEADER,
  WORK_PHONE_CONTRACT_HEADER_VALUE,
  WORK_PHONE_LIMITS,
  WORK_PHONE_PLATFORM_REFUSAL_STATUS,
  WorkPhoneHostStatementSchema,
  WorkPhoneHostsResponseSchema,
  WorkPhoneMintRequestSchema,
  WorkPhoneMintResponseSchema,
  WorkPhonePlatformErrorResponseSchema,
  WorkPhoneRegisterRequestSchema,
  WorkPhoneRegisterResponseSchema,
  WorkPhoneRevokeResponseSchema,
  decodeBase64Url,
  workPhoneSignedBytes,
  type WorkPhoneHostStatement,
  type WorkPhonePlatformRefusalCode,
  type WorkPhonePurpose,
  type WorkPhoneSignedDomain,
} from "@atum/protocol";
import { workPhoneAssertionSigner, type WorkPhoneAssertionSigner } from "./atum-work-phone-assertion.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import {
  introspectedRequestIdentity,
  MatrixAuthorityError,
  nativeDomainAdmission,
  type MasAuthority,
  type MatrixAuthorityConfig,
  type Rpc,
} from "./matrix-authority.ts";

export type WorkPhoneRouteAction =
  | { kind: "registration" }
  | { kind: "registration-item"; phoneId: string }
  | { kind: "hosts"; phoneId: string }
  | { kind: "assertion"; phoneId: string };

const UUID_RE = UUID_LOWER_RE;
const REGISTRATION_MAX_BODY_BYTES = 16_384;
const ASSERTION_MAX_BODY_BYTES = 8_192;
const DEFAULT_ENDPOINT_SUFFIXES = [".atumplatform.com", ".trycloudflare.com"] as const;
const RESPONSE_HEADERS = NO_STORE_HEADERS;

export function workPhoneErrorResponse(
  code: WorkPhonePlatformRefusalCode,
  retryAfterSeconds?: number,
): Response {
  const body = WorkPhonePlatformErrorResponseSchema.parse({ error: code });
  const status = WORK_PHONE_PLATFORM_REFUSAL_STATUS[code];
  return Response.json(body, {
    status,
    headers:
      retryAfterSeconds === undefined
        ? RESPONSE_HEADERS
        : { ...RESPONSE_HEADERS, "Retry-After": String(retryAfterSeconds) },
  });
}

const workPhoneUnauthenticatedResponse = (): Response => noStoreJson({ error: "unauthenticated" }, 401, RESPONSE_HEADERS);
const workPhoneJson = (body: unknown, status = 200): Response => noStoreJson(body, status, RESPONSE_HEADERS);

/**
 * Verifies an ES256 (P-256, SHA-256, IEEE P1363 64-byte r||s) signature over
 * `"atum.work-phone.v1\0<Domain>\0" || sorted-key JSON(payload)`.
 */
export function verifyWorkPhoneP256Signature(
  spkiB64u: string,
  domain: WorkPhoneSignedDomain,
  payload: unknown,
  sigB64u: string,
): boolean {
  try {
    const spkiBytes = decodeBase64Url(spkiB64u);
    if (!spkiBytes || spkiBytes.byteLength !== 91) return false;
    const sigBytes = decodeBase64Url(sigB64u);
    if (!sigBytes || sigBytes.byteLength !== 64) return false;
    const key = createPublicKey({ key: Buffer.from(spkiBytes), format: "der", type: "spki" });
    if (key.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1") {
      return false;
    }
    const bytes = workPhoneSignedBytes(domain, payload);
    return verify("sha256", Buffer.from(bytes), { key, dsaEncoding: "ieee-p1363" }, Buffer.from(sigBytes));
  } catch {
    return false;
  }
}

/**
 * Verifies the Work environment Ed25519 countersignature over
 * `SHA-256("atum.work-phone.v1\0HostStatement\0" || sorted-key JSON(statement))`.
 */
export function verifyWorkPhoneEnvironmentSignature(
  environmentKeyPem: string,
  statement: WorkPhoneHostStatement,
  envSigB64u: string,
): boolean {
  try {
    const sigBytes = decodeBase64Url(envSigB64u);
    if (!sigBytes || sigBytes.byteLength !== 64) return false;
    const key = createPublicKey(environmentKeyPem);
    if (key.asymmetricKeyType !== "ed25519") return false;
    const digest = createHash("sha256").update(workPhoneSignedBytes("HostStatement", statement)).digest();
    return verify(null, digest, key, Buffer.from(sigBytes));
  } catch {
    return false;
  }
}

export function workPhoneAllowedEndpointSuffixes(
  env: Record<string, string | undefined> = process.env,
): readonly string[] {
  const configured = env.ATUM_WORK_PHONE_ENDPOINT_SUFFIXES;
  if (configured !== undefined && configured.trim() !== "") {
    return configured
      .split(",")
      .map((s) => s.trim().toLowerCase())
      .filter((s) => s.startsWith(".") && s.length > 2 && !s.includes(".."));
  }
  const macSuffix = env.ATUM_MAC_HOST_SUFFIX?.trim().toLowerCase();
  if (macSuffix && macSuffix.startsWith(".") && macSuffix.length > 2 && !macSuffix.includes("..")) {
    return Array.from(new Set([macSuffix, ...DEFAULT_ENDPOINT_SUFFIXES]));
  }
  return DEFAULT_ENDPOINT_SUFFIXES;
}

export function isAllowedWorkPhoneEndpoint(
  endpoint: string,
  env: Record<string, string | undefined> = process.env,
  explicitSuffixes?: readonly string[],
): boolean {
  let url: URL;
  try {
    url = new URL(endpoint);
  } catch {
    return false;
  }
  if (url.protocol !== "https:" || url.origin !== endpoint || url.username || url.password) {
    return false;
  }
  const hostname = url.hostname.toLowerCase();
  const suffixes = explicitSuffixes ?? workPhoneAllowedEndpointSuffixes(env);
  return suffixes.some((suffix) => hostname.endsWith(suffix) && hostname.length > suffix.length);
}

type WorkPhoneAdmissionConfig = Pick<
  MatrixAuthorityConfig,
  "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId"
>;

function isAdmittedIosClient(config: WorkPhoneAdmissionConfig, clientId: string): boolean {
  return (
    (config.iosDomainClientId !== undefined && clientId === config.iosDomainClientId)
    || (config.iosCombinedClientId !== undefined && clientId === config.iosCombinedClientId)
  );
}

async function readBoundedJson(request: Request, maxBytes: number): Promise<unknown> {
  if (!hasJsonContentType(request)) {
    throw new CloudAuthorityError(400, "bad_signature");
  }
  try {
    return await readBoundedJsonBody(request, maxBytes, {
      checkContentLength: "decimal",
      requireBody: true,
      requireNonEmpty: true,
    });
  } catch {
    throw new CloudAuthorityError(400, "bad_signature");
  }
}

async function requireEmptyBody(request: Request): Promise<void> {
  const text = await request.text().catch(() => {
    throw new CloudAuthorityError(400, "bad_signature");
  });
  if (text.length > 0) throw new CloudAuthorityError(400, "bad_signature");
}

export interface WorkPhoneRateLimitResult {
  allowed: boolean;
  retryAfterSeconds?: number;
}

export interface MatrixWorkPhoneOptions {
  enabled?: () => boolean;
  targetAudience?: () => "internal" | "public";
  signer?: () => WorkPhoneAssertionSigner;
  allowedEndpointSuffixes?: () => readonly string[];
  nowMs?: () => number;
  checkRateLimit?: (
    owner: string,
    kind: "reg" | "hosts" | "mint",
  ) => Promise<WorkPhoneRateLimitResult>;
}

const RATE_LIMIT_CONFIG = {
  reg: { count: 30, windowSeconds: 3600 },
  hosts: { count: 600, windowSeconds: 3600 },
  mint: { count: 360, windowSeconds: 3600 },
} as const;

type ParsedWorkPhoneMintRequest = ReturnType<typeof WorkPhoneMintRequestSchema.parse>;

type WorkPhoneAdmittedOutcome =
  | { status: "ok"; ownerPrincipal: string; result: unknown }
  | { status: "capability_off" }
  | { status: "unavailable" }
  | { status: "rate_limited"; retryAfterSeconds: number }
  | { status: "refusal"; error: WorkPhonePlatformRefusalCode };

function isMissingRpcError(error: unknown): boolean {
  if (typeof error !== "object" || error === null) return false;
  const code = (error as { code?: unknown }).code;
  return code === "42883" || code === "PGRST202";
}

function parseWorkPhoneAdmitted(raw: unknown): WorkPhoneAdmittedOutcome {
  const rec = asRecord(raw);
  if (!rec || typeof rec.status !== "string") return { status: "unavailable" };
  if (rec.status === "capability_off") return { status: "capability_off" };
  if (rec.status === "unavailable") return { status: "unavailable" };
  if (rec.status === "rate_limited") {
    const retry =
      typeof rec.retryAfterSeconds === "number"
      && Number.isInteger(rec.retryAfterSeconds)
      && rec.retryAfterSeconds >= 1
      && rec.retryAfterSeconds <= 86_400
        ? rec.retryAfterSeconds
        : 60;
    return { status: "rate_limited", retryAfterSeconds: retry };
  }
  if (rec.status === "refusal") {
    const err =
      typeof rec.error === "string" && Object.hasOwn(WORK_PHONE_PLATFORM_REFUSAL_STATUS, rec.error)
        ? (rec.error as WorkPhonePlatformRefusalCode)
        : "unavailable";
    return { status: "refusal", error: err };
  }
  if (
    rec.status === "ok"
    && typeof rec.ownerPrincipal === "string"
    && UUID_RE.test(rec.ownerPrincipal)
    && Object.hasOwn(rec, "result")
  ) {
    return { status: "ok", ownerPrincipal: rec.ownerPrincipal, result: rec.result };
  }
  return { status: "unavailable" };
}

function mapSqlErrorToWorkPhoneRefusal(error: unknown): Response {
  if (error instanceof CloudAuthorityError) {
    const reason = error.reason;
    if (reason && Object.hasOwn(WORK_PHONE_PLATFORM_REFUSAL_STATUS, reason)) {
      return workPhoneErrorResponse(reason as WorkPhonePlatformRefusalCode);
    }
    if (error.status === 400) return workPhoneErrorResponse("bad_signature");
    if (error.status === 403) return workPhoneErrorResponse("capability_off");
    if (error.status === 429) return workPhoneErrorResponse("rate_limited");
    return workPhoneErrorResponse("unavailable");
  }
  if (error instanceof MatrixAuthorityError) {
    if (error.status === 401) return workPhoneUnauthenticatedResponse();
    if (error.status === 403) return workPhoneErrorResponse("capability_off");
    if (error.status === 404) return workPhoneErrorResponse("phone_unknown");
    if (error.status === 400) return workPhoneErrorResponse("bad_signature");
    if (error.status === 429) return workPhoneErrorResponse("rate_limited", error.retryAfterSeconds);
    return workPhoneErrorResponse("unavailable");
  }
  return workPhoneErrorResponse("unavailable");
}

/**
 * Handler for all four `/api/matrix/v1/work/phone/*` routes (§8.4, spec/mobile-native-api/v1.6).
 * Admitted strictly for `ios_domain` and `ios_combined`, enforcing MAS introspection,
 * no-cookie, no-Origin, `Cache-Control: no-store`, `x-atum-work-phone-contract: 1`,
 * capability/audience entitlement, rate limits, and ES256/Ed25519 verification.
 */
export function matrixWorkPhone(
  config: WorkPhoneAdmissionConfig,
  mas: Pick<MasAuthority, "introspect">,
  rpc: Rpc,
  options: MatrixWorkPhoneOptions = {},
) {
  const native = nativeDomainAdmission(config);
  const isEnabled = options.enabled ?? (() => process.env.ATUM_WORK_PHONE_ENABLED === "true");
  const getTargetAudience =
    options.targetAudience
    ?? (() => (process.env.ATUM_WORK_PHONE_AUDIENCE === "public" ? "public" : "internal"));
  const getSigner = options.signer ?? (() => workPhoneAssertionSigner(process.env));
  const getAllowedSuffixes =
    options.allowedEndpointSuffixes ?? (() => workPhoneAllowedEndpointSuffixes(process.env));
  const getNowMs = options.nowMs ?? (() => Date.now());
  const customRateLimit = options.checkRateLimit;
  const checkRateLimit =
    customRateLimit
    ?? (async (owner: string, kind: "reg" | "hosts" | "mint") => {
      const cfg = RATE_LIMIT_CONFIG[kind];
      const raw = await rpc("check_rate_limit", {
        bucket_key: `work-phone:${owner}:${kind}`,
        limit_count: cfg.count,
        window_seconds: cfg.windowSeconds,
      });
      const row = asRecord(Array.isArray(raw) ? raw[0] : raw);
      if (!row || typeof row.allowed !== "boolean") {
        throw new CloudAuthorityError(503, "unavailable");
      }
      return {
        allowed: row.allowed,
        retryAfterSeconds: Math.max(1, Number(row.retry_after_seconds) || cfg.windowSeconds),
      };
    });

  return async (request: Request, action: WorkPhoneRouteAction): Promise<Response> => {
    try {
      if (findForbiddenHeader(request.headers)) return workPhoneErrorResponse("capability_off");

      const expectedMethod =
        action.kind === "registration" || action.kind === "assertion"
          ? "POST"
          : action.kind === "registration-item"
            ? "DELETE"
            : "GET";
      if (request.method !== expectedMethod) {
        return new Response(null, {
          status: 405,
          headers: { ...RESPONSE_HEADERS, Allow: expectedMethod },
        });
      }

      if (new URL(request.url).search) {
        return workPhoneErrorResponse("bad_signature");
      }

      if (request.headers.get(WORK_PHONE_CONTRACT_HEADER) !== WORK_PHONE_CONTRACT_HEADER_VALUE) {
        return workPhoneErrorResponse("contract_unsupported");
      }

      if (!isEnabled()) {
        return workPhoneErrorResponse("capability_off");
      }

      const token = bearerToken(request);
      if (!token) {
        return workPhoneUnauthenticatedResponse();
      }

      const introspected = validIntrospectedAccessToken(await mas.introspect(token), native.issuer, Date.now() / 1000);
      const nowMs = getNowMs();
      const nowSec = Math.floor(nowMs / 1000);
      if (!introspected) {
        return workPhoneUnauthenticatedResponse();
      }

      if (!isAdmittedIosClient(config, introspected.client_id)) {
        return workPhoneErrorResponse("capability_off");
      }

      const identity = introspectedRequestIdentity(
        introspected,
        native,
        token,
        request.headers.get("x-atum-matrix-authorization"),
      );

      let preEvaluatedBodyEmpty: boolean | undefined;
      let preParsedMintReq: ParsedWorkPhoneMintRequest | null | undefined;
      let fastOwnerPrincipal: string | undefined;
      let fastMintCheckRaw: unknown;

      // Batch 5C (0679): collapse matrix_resolve_principal + roster_policy_effective +
      // check_rate_limit + work_phone_{hosts,revoke,mint_check} into 1 DB round-trip when
      // using the default DB rate limiter, with automatic 42883/PGRST202 fallback.
      if (customRateLimit === undefined && action.kind !== "registration") {
        const phoneIdValid = UUID_RE.test(action.phoneId);
        if (action.kind === "hosts" || action.kind === "registration-item") {
          preEvaluatedBodyEmpty = phoneIdValid
            ? await requireEmptyBody(request).then(() => true, () => false)
            : true;
          const rpcName =
            action.kind === "hosts" ? "work_phone_hosts_admitted" : "work_phone_revoke_admitted";
          const cfg = action.kind === "hosts" ? RATE_LIMIT_CONFIG.hosts : RATE_LIMIT_CONFIG.reg;
          let rawAdmitted: unknown;
          let fallback = false;
          try {
            rawAdmitted = await rpc(rpcName, {
              p_issuer: identity.issuer,
              p_subject: identity.subject,
              p_target_audience: getTargetAudience(),
              p_phone_id: phoneIdValid ? action.phoneId : null,
              p_limit: cfg.count,
              p_window_seconds: cfg.windowSeconds,
              p_execute: phoneIdValid && preEvaluatedBodyEmpty,
            });
          } catch (error) {
            if (isMissingRpcError(error)) {
              fallback = true;
            } else {
              throw error;
            }
          }
          if (!fallback) {
            const admitted = parseWorkPhoneAdmitted(rawAdmitted);
            if (admitted.status === "capability_off") return workPhoneErrorResponse("capability_off");
            if (admitted.status === "unavailable") return workPhoneErrorResponse("unavailable");
            if (admitted.status === "rate_limited") {
              return workPhoneErrorResponse("rate_limited", admitted.retryAfterSeconds);
            }
            if (admitted.status === "refusal") return workPhoneErrorResponse(admitted.error);
            if (action.kind === "hosts") {
              const wire = WorkPhoneHostsResponseSchema.safeParse(admitted.result);
              if (!wire.success) return workPhoneErrorResponse("unavailable");
              return workPhoneJson(wire.data, 200);
            }
            const wire = WorkPhoneRevokeResponseSchema.safeParse(admitted.result);
            if (!wire.success || wire.data.phoneId !== action.phoneId) {
              return workPhoneErrorResponse("unavailable");
            }
            return workPhoneJson(wire.data, 200);
          }
        } else {
          // action.kind === "assertion"
          if (phoneIdValid) {
            try {
              const raw = await readBoundedJson(request, ASSERTION_MAX_BODY_BYTES);
              const parsed = WorkPhoneMintRequestSchema.safeParse(raw);
              if (
                parsed.success
                && Math.abs(nowSec - parsed.data.iat) <= WORK_PHONE_LIMITS.mintRequestIatWindowSeconds
              ) {
                preParsedMintReq = parsed.data;
              } else {
                preParsedMintReq = null;
              }
            } catch {
              preParsedMintReq = null;
            }
          } else {
            preParsedMintReq = null;
          }
          const cfg = RATE_LIMIT_CONFIG.mint;
          let rawAdmitted: unknown;
          let fallback = false;
          try {
            rawAdmitted = await rpc("work_phone_mint_admitted", {
              p_issuer: identity.issuer,
              p_subject: identity.subject,
              p_target_audience: getTargetAudience(),
              p_phone_id: phoneIdValid ? action.phoneId : null,
              p_device_service: preParsedMintReq?.deviceServiceId ?? null,
              p_purpose: preParsedMintReq?.purpose ?? null,
              p_limit: cfg.count,
              p_window_seconds: cfg.windowSeconds,
              p_execute: phoneIdValid && preParsedMintReq !== null,
            });
          } catch (error) {
            if (isMissingRpcError(error)) {
              fallback = true;
            } else {
              throw error;
            }
          }
          if (!fallback) {
            const admitted = parseWorkPhoneAdmitted(rawAdmitted);
            if (admitted.status === "capability_off") return workPhoneErrorResponse("capability_off");
            if (admitted.status === "unavailable") return workPhoneErrorResponse("unavailable");
            if (admitted.status === "rate_limited") {
              return workPhoneErrorResponse("rate_limited", admitted.retryAfterSeconds);
            }
            if (admitted.status === "refusal") return workPhoneErrorResponse(admitted.error);
            fastOwnerPrincipal = admitted.ownerPrincipal;
            fastMintCheckRaw = admitted.result;
          }
        }
      }

      let ownerPrincipal: string;
      if (fastOwnerPrincipal !== undefined) {
        ownerPrincipal = fastOwnerPrincipal;
      } else {
        const ownerRow = asRecord(
          await rpc("matrix_resolve_principal", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
          }),
        );
        const resolved = typeof ownerRow?.principal === "string" ? ownerRow.principal : null;
        if (!resolved || !UUID_RE.test(resolved)) {
          return workPhoneErrorResponse("unavailable");
        }
        ownerPrincipal = resolved;

        const policy = asRecord(await rpc("roster_policy_effective", { p_owner: ownerPrincipal }));
        if (!policy || (policy.audience !== "internal" && policy.audience !== "public")) {
          return workPhoneErrorResponse("capability_off");
        }
        const entitled = policy.audience === "internal" || getTargetAudience() === "public";
        if (!entitled) {
          return workPhoneErrorResponse("capability_off");
        }

        const limitKind =
          action.kind === "hosts" ? "hosts" : action.kind === "assertion" ? "mint" : "reg";
        const rate = await checkRateLimit(ownerPrincipal, limitKind);
        if (!rate.allowed) {
          return workPhoneErrorResponse("rate_limited", rate.retryAfterSeconds);
        }
      }

      if (action.kind === "registration") {
        const raw = await readBoundedJson(request, REGISTRATION_MAX_BODY_BYTES);
        const parsed = WorkPhoneRegisterRequestSchema.safeParse(raw);
        if (!parsed.success) return workPhoneErrorResponse("bad_signature");
        const { body, sigs } = parsed.data;

        if (!verifyWorkPhoneP256Signature(body.identityKey, "RegisterPhone", body, sigs.identity)) {
          return workPhoneErrorResponse("bad_signature");
        }
        if (!verifyWorkPhoneP256Signature(body.approvalKey, "RegisterPhone", body, sigs.approval)) {
          return workPhoneErrorResponse("bad_signature");
        }

        const stored = asRecord(
          await rpc("work_phone_registration", {
            p_owner: ownerPrincipal,
            p_phone_id: body.phoneId,
          }),
        );
        let previousVerified = false;
        if (stored !== null) {
          if (stored.state === "revoked") return workPhoneErrorResponse("phone_revoked");
          if (
            stored.state !== "active"
            || typeof stored.approvalKey !== "string"
            || typeof stored.approvalKeyId !== "string"
          ) {
            return workPhoneErrorResponse("unavailable");
          }
          if (
            body.previousApprovalKid !== stored.approvalKeyId
            || !sigs.previousApproval
            || !verifyWorkPhoneP256Signature(stored.approvalKey, "RegisterPhone", body, sigs.previousApproval)
          ) {
            return workPhoneErrorResponse("bad_signature");
          }
          previousVerified = true;
        } else if (body.previousApprovalKid !== undefined || sigs.previousApproval !== undefined) {
          return workPhoneErrorResponse("bad_signature");
        }

        const registered = asRecord(
          await rpc("work_phone_register", {
            p_owner: ownerPrincipal,
            p_body: body,
            p_previous_verified: previousVerified,
          }),
        );
        if (
          !registered
          || (registered.outcome !== "registered" && registered.outcome !== "rotated")
        ) {
          return workPhoneErrorResponse("unavailable");
        }
        const wire = WorkPhoneRegisterResponseSchema.safeParse(registered.record);
        if (!wire.success || wire.data.phoneId !== body.phoneId) {
          return workPhoneErrorResponse("unavailable");
        }
        return workPhoneJson(wire.data, registered.outcome === "registered" ? 201 : 200);
      }

      if (action.kind === "registration-item") {
        if (!UUID_RE.test(action.phoneId)) return workPhoneErrorResponse("phone_unknown");
        if (preEvaluatedBodyEmpty === undefined) {
          await requireEmptyBody(request);
        } else if (!preEvaluatedBodyEmpty) {
          return workPhoneErrorResponse("bad_signature");
        }
        const revoked = await rpc("work_phone_revoke", {
          p_owner: ownerPrincipal,
          p_phone_id: action.phoneId,
        });
        const wire = WorkPhoneRevokeResponseSchema.safeParse(revoked);
        if (!wire.success || wire.data.phoneId !== action.phoneId) {
          return workPhoneErrorResponse("unavailable");
        }
        return workPhoneJson(wire.data, 200);
      }

      if (action.kind === "hosts") {
        if (!UUID_RE.test(action.phoneId)) return workPhoneErrorResponse("phone_unknown");
        if (preEvaluatedBodyEmpty === undefined) {
          await requireEmptyBody(request);
        } else if (!preEvaluatedBodyEmpty) {
          return workPhoneErrorResponse("bad_signature");
        }
        const hosts = await rpc("work_phone_hosts", {
          p_owner: ownerPrincipal,
          p_phone_id: action.phoneId,
        });
        const wire = WorkPhoneHostsResponseSchema.safeParse(hosts);
        if (!wire.success) return workPhoneErrorResponse("unavailable");
        return workPhoneJson(wire.data, 200);
      }

      // action.kind === "assertion"
      if (!UUID_RE.test(action.phoneId)) return workPhoneErrorResponse("phone_unknown");
      let mintReq: ParsedWorkPhoneMintRequest;
      if (preParsedMintReq !== undefined) {
        if (preParsedMintReq === null) return workPhoneErrorResponse("bad_signature");
        mintReq = preParsedMintReq;
      } else {
        const raw = await readBoundedJson(request, ASSERTION_MAX_BODY_BYTES);
        const parsed = WorkPhoneMintRequestSchema.safeParse(raw);
        if (!parsed.success) return workPhoneErrorResponse("bad_signature");
        mintReq = parsed.data;
        if (Math.abs(nowSec - mintReq.iat) > WORK_PHONE_LIMITS.mintRequestIatWindowSeconds) {
          return workPhoneErrorResponse("bad_signature");
        }
      }

      const signedPayload = {
        deviceServiceId: mintReq.deviceServiceId,
        iat: mintReq.iat,
        nonce: mintReq.nonce,
        phoneId: action.phoneId,
        purpose: mintReq.purpose,
      };

      const check = asRecord(
        fastOwnerPrincipal !== undefined
          ? fastMintCheckRaw
          : await rpc("work_phone_mint_check", {
              p_owner: ownerPrincipal,
              p_phone_id: action.phoneId,
              p_device_service: mintReq.deviceServiceId,
              p_purpose: mintReq.purpose,
            }),
      );
      if (!check || typeof check.ok !== "boolean") {
        return workPhoneErrorResponse("unavailable");
      }

      if (!check.ok) {
        // When the phone itself is active, verify its MintRequest signature first so
        // an invalid signature cannot probe host state.
        if (
          typeof check.phoneIdentityKey === "string"
          && !verifyWorkPhoneP256Signature(check.phoneIdentityKey, "MintRequest", signedPayload, mintReq.sig)
        ) {
          return workPhoneErrorResponse("bad_signature");
        }
        const errCode = typeof check.error === "string" ? check.error : "unavailable";
        if (Object.hasOwn(WORK_PHONE_PLATFORM_REFUSAL_STATUS, errCode)) {
          return workPhoneErrorResponse(errCode as WorkPhonePlatformRefusalCode);
        }
        return workPhoneErrorResponse("unavailable");
      }

      const facts = asRecord(check.facts);
      if (
        !facts
        || facts.owner !== ownerPrincipal
        || facts.phoneId !== action.phoneId
        || facts.deviceServiceId !== mintReq.deviceServiceId
        || typeof facts.phoneIdentityKey !== "string"
        || typeof facts.phoneIdentityKeyId !== "string"
        || typeof facts.phoneEpoch !== "number"
        || typeof facts.macIdentityKey !== "string"
        || typeof facts.enrollmentEpoch !== "number"
        || typeof facts.routeEpoch !== "number"
        || typeof facts.environmentId !== "string"
        || typeof facts.environmentKeyPem !== "string"
        || typeof facts.endpoint !== "string"
        || typeof facts.signature !== "string"
        || typeof facts.environmentSignature !== "string"
        || typeof facts.grantGen !== "number"
        || typeof facts.clsGen !== "number"
      ) {
        return workPhoneErrorResponse("unavailable");
      }

      if (!verifyWorkPhoneP256Signature(facts.phoneIdentityKey, "MintRequest", signedPayload, mintReq.sig)) {
        return workPhoneErrorResponse("bad_signature");
      }

      const parsedStatement = WorkPhoneHostStatementSchema.safeParse(facts.statement);
      if (!parsedStatement.success) {
        return workPhoneErrorResponse("host_unavailable");
      }
      const statement = parsedStatement.data;

      if (statement.managed) {
        return workPhoneErrorResponse("host_restricted");
      }
      if (
        statement.owner !== ownerPrincipal
        || statement.deviceServiceId !== facts.deviceServiceId
        || statement.enrollmentEpoch !== facts.enrollmentEpoch
        || statement.routeEpoch !== facts.routeEpoch
        || statement.environmentId !== facts.environmentId
        || statement.environmentKeyPem !== facts.environmentKeyPem
        || statement.endpoint !== facts.endpoint
        || statement.expiresAt <= nowMs
      ) {
        return workPhoneErrorResponse("host_unavailable");
      }

      if (!isAllowedWorkPhoneEndpoint(facts.endpoint, process.env, getAllowedSuffixes())) {
        return workPhoneErrorResponse("host_unavailable");
      }

      if (!verifyWorkPhoneP256Signature(facts.macIdentityKey, "HostStatement", statement, facts.signature)) {
        return workPhoneErrorResponse("host_unavailable");
      }
      if (!verifyWorkPhoneEnvironmentSignature(statement.environmentKeyPem, statement, facts.environmentSignature)) {
        return workPhoneErrorResponse("host_unavailable");
      }

      const matchingGrant = statement.grants.find(
        (g) =>
          g.phoneId === facts.phoneId
          && g.phoneEpoch === facts.phoneEpoch
          && g.purpose === (mintReq.purpose as WorkPhonePurpose),
      );
      if (!matchingGrant || matchingGrant.generation !== facts.grantGen) {
        return workPhoneErrorResponse("not_paired");
      }

      let signer: WorkPhoneAssertionSigner;
      try {
        signer = getSigner();
      } catch {
        return workPhoneErrorResponse("unavailable");
      }

      const minted = signer.mint(
        {
          owner: ownerPrincipal,
          purpose: mintReq.purpose,
          mac: {
            id: facts.deviceServiceId,
            epoch: facts.enrollmentEpoch,
            route: facts.routeEpoch,
          },
          env: facts.environmentId,
          phone: {
            id: facts.phoneId,
            epoch: facts.phoneEpoch,
          },
          phoneKeyId: facts.phoneIdentityKeyId,
          grantGen: matchingGrant.generation,
          clsGen: statement.classGen,
        },
        nowSec,
      );

      const response = WorkPhoneMintResponseSchema.safeParse({
        assertion: minted.assertion,
        expiresAt: minted.expiresAt,
        endpoint: facts.endpoint,
      });
      if (!response.success) return workPhoneErrorResponse("unavailable");
      return workPhoneJson(response.data, 200);
    } catch (error) {
      return mapSqlErrorToWorkPhoneRefusal(error);
    }
  };
}
