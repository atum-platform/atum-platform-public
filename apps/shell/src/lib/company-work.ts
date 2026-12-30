import { createHash, createPublicKey, verify } from "node:crypto";
import { readBoundedJson as readBoundedJsonBody } from "./http-body.ts";
import {
  UUID_LOWER_RE,
  asPlainObject as asRecord,
  bearerToken,
  findForbiddenHeader,
  hasJsonContentType,
  noStoreJson,
  resolveMatrixTransport,
  validIntrospectedAccessToken,
} from "./http-guards.ts";
import {
  COMPANY_WORK_CONTRACT_HEADER,
  COMPANY_WORK_CONTRACT_HEADER_VALUE,
  COMPANY_WORK_LIMITS,
  CompanyWorkActionsListResponseSchema,
  CompanyWorkEcP256JwkSchema,
  CompanyWorkHostAbandonRequestSchema,
  CompanyWorkHostAbandonResponseSchema,
  CompanyWorkHostAuthorityRequestSchema,
  CompanyWorkHostAuthorityResponseSchema,
  CompanyWorkHostEraseRequestSchema,
  CompanyWorkHostEraseResponseSchema,
  CompanyWorkHostReleaseResponseSchema,
  CompanyWorkMintRequestSchema,
  CompanyWorkMintResponseSchema,
  CompanyWorkSettingsRequestSchema,
  CompanyWorkSettingsResponseSchema,
  CompanyWorkSummaryResponseSchema,
  CompanyWorkTicketIssueRequestSchema,
  CompanyWorkTicketIssueResponseSchema,
  companyWorkActionBytes,
  companyWorkDecodeBase64Url,
  companyWorkHostProofBytes,
  companyWorkSignedBytes,
  type CompanyWorkClientKind,
  type CompanyWorkEcP256Jwk,
  type CompanyWorkEnabledActionKind,
  type CompanyWorkHostProofPayload,
  type CompanyWorkHostStatement,
  type CompanyWorkRefusalCode,
  type CompanyWorkRole,
  type CompanyWorkSignedDomain,
} from "@atum/protocol";
import {
  companyWorkAssertionSigner,
  type CompanyWorkAssertionSigner,
} from "./atum-company-work-assertion.ts";
import { CloudAuthorityError } from "./cloud-execution-authority.ts";
import {
  introspectedRequestIdentity,
  MatrixAuthorityError,
  nativeDomainAdmission,
  type MasAuthority,
  type MatrixAuthorityConfig,
  type Rpc,
} from "./matrix-authority.ts";

export type CompanyWorkRouteAction =
  | { kind: "summary"; companyId: string }
  | { kind: "settings"; companyId: string }
  | { kind: "host-authority"; companyId: string }
  | { kind: "host-release"; companyId: string }
  | { kind: "host-abandon"; companyId: string }
  | { kind: "host-erase"; companyId: string }
  | { kind: "assertion"; companyId: string }
  | { kind: "tickets"; companyId: string }
  | { kind: "actions"; companyId: string };

const UUID_RE = UUID_LOWER_RE;
const OPAQUE_ID_RE = /^[A-Za-z0-9:._-]{1,256}$/u;
const MAX_BODY_BYTES = 16_384;
const DEFAULT_ENDPOINT_SUFFIXES = [".atumplatform.com", ".trycloudflare.com"] as const;

import { RESPONSE_HEADERS, companyWorkErrorResponse, isCompanyWorkRefusalCode } from "./company-work-errors.ts";
export { CompanyWorkOperationError, companyWorkErrorResponse, isCompanyWorkRefusalCode } from "./company-work-errors.ts";

import {
  companyWorkRolloutEnabled,
  companyWorkTargetAudience,
  isCompanyWorkCallerEntitled,
} from "./company-work-config.ts";
export {
  companyWorkRolloutEnabled,
  companyWorkTargetAudience,
  isCompanyWorkCallerEntitled,
};

export function companyWorkAllowedEndpointSuffixes(
  env: Record<string, string | undefined> = process.env,
): readonly string[] {
  const configured = env.ATUM_COMPANY_WORK_ENDPOINT_SUFFIXES ?? env.ATUM_WORK_PHONE_ENDPOINT_SUFFIXES;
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

export function isAllowedCompanyWorkEndpoint(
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
  const suffixes = explicitSuffixes ?? companyWorkAllowedEndpointSuffixes(env);
  return suffixes.some((suffix) => hostname.endsWith(suffix) && hostname.length > suffix.length);
}

const companyWorkUnauthenticatedResponse = (): Response => noStoreJson({ error: "unauthenticated" }, 401, RESPONSE_HEADERS);
const companyWorkJson = (body: unknown, status = 200): Response => noStoreJson(body, status, RESPONSE_HEADERS);

function importP256Spki(spkiB64u: string) {
  const spkiBytes = companyWorkDecodeBase64Url(spkiB64u);
  if (!spkiBytes || spkiBytes.byteLength !== 91) return null;
  const key = createPublicKey({ key: Buffer.from(spkiBytes), format: "der", type: "spki" });
  if (key.asymmetricKeyType !== "ec" || key.asymmetricKeyDetails?.namedCurve !== "prime256v1") {
    return null;
  }
  return key;
}

export function exportCompanyWorkP256Jwk(spkiB64u: string): CompanyWorkEcP256Jwk | null {
  try {
    const key = importP256Spki(spkiB64u);
    if (!key) return null;
    const jwk = key.export({ format: "jwk" }) as Record<string, unknown>;
    const parsed = CompanyWorkEcP256JwkSchema.safeParse({
      kty: jwk.kty,
      crv: jwk.crv,
      x: jwk.x,
      y: jwk.y,
    });
    return parsed.success ? parsed.data : null;
  } catch {
    return null;
  }
}

/**
 * Verifies an ES256 (P-256, SHA-256, IEEE P1363 64-byte r||s) signature over raw bytes.
 */
export function verifyCompanyWorkP256RawBytes(
  spkiB64u: string,
  bytes: Uint8Array,
  sigB64u: string,
): boolean {
  try {
    const key = importP256Spki(spkiB64u);
    if (!key) return false;
    const sigBytes = companyWorkDecodeBase64Url(sigB64u);
    if (!sigBytes || sigBytes.byteLength !== 64) return false;
    return verify(
      "sha256",
      Buffer.from(bytes),
      { key, dsaEncoding: "ieee-p1363" },
      Buffer.from(sigBytes),
    );
  } catch {
    return false;
  }
}

/**
 * Verifies an ES256 (P-256, SHA-256, IEEE P1363 64-byte r||s) signature over
 * `"atum.company-work.v1\0<Domain>\0" || sorted-key JSON(payload)`.
 */
export function verifyCompanyWorkP256Signature(
  spkiB64u: string,
  domain: CompanyWorkSignedDomain,
  payload: unknown,
  sigB64u: string,
): boolean {
  try {
    const bytes = companyWorkSignedBytes(domain, payload);
    return verifyCompanyWorkP256RawBytes(spkiB64u, bytes, sigB64u);
  } catch {
    return false;
  }
}

/**
 * Verifies a §6.4 `HostOp` host proof signature under the designated host's P-256 identity key.
 */
export function verifyCompanyWorkHostProofSignature(
  spkiB64u: string,
  proof: CompanyWorkHostProofPayload,
  sigB64u: string,
): boolean {
  try {
    const { bytes } = companyWorkHostProofBytes(proof);
    return verifyCompanyWorkP256RawBytes(spkiB64u, bytes, sigB64u);
  } catch {
    return false;
  }
}

/**
 * Verifies the Work environment Ed25519 countersignature over
 * `SHA-256("atum.company-work.v1\0HostStatement\0" || sorted-key JSON(statement))`.
 */
export function verifyCompanyWorkEnvironmentSignature(
  environmentKeyPem: string,
  statement: CompanyWorkHostStatement,
  envSigB64u: string,
): boolean {
  try {
    const sigBytes = companyWorkDecodeBase64Url(envSigB64u);
    if (!sigBytes || sigBytes.byteLength !== 64) return false;
    const key = createPublicKey(environmentKeyPem);
    if (key.asymmetricKeyType !== "ed25519") return false;
    const digest = createHash("sha256")
      .update(companyWorkSignedBytes("HostStatement", statement))
      .digest();
    return verify(null, digest, key, Buffer.from(sigBytes));
  } catch {
    return false;
  }
}

type CompanyWorkAdmissionConfig = Pick<
  MatrixAuthorityConfig,
  "issuer" | "nativeClientId" | "iosDomainClientId" | "iosCombinedClientId" | "macCombinedClientId"
>;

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

interface VerifiedClientIdentity {
  kind: CompanyWorkClientKind;
  spkiB64u: string;
  keyId: string;
}

async function lookupCallerClientIdentity(
  rpc: Rpc,
  ownerPrincipal: string,
  clientId: string,
  expectedEpoch: number,
): Promise<VerifiedClientIdentity | null> {
  const deviceRaw = await rpc("work_phone_device_identity", {
    p_owner: ownerPrincipal,
    p_device_service: clientId,
  });
  const device = asRecord(deviceRaw);
  if (device !== null) {
    if (
      device.deviceServiceId === clientId
      && device.state === "active"
      && device.enrollmentEpoch === expectedEpoch
      && typeof device.identityKey === "string"
      && typeof device.identityKeyId === "string"
    ) {
      return {
        kind: "desktop",
        spkiB64u: device.identityKey,
        keyId: device.identityKeyId,
      };
    }
    return null;
  }

  const phoneRaw = await rpc("work_phone_registration", {
    p_owner: ownerPrincipal,
    p_phone_id: clientId,
  });
  const phone = asRecord(phoneRaw);
  if (phone !== null) {
    if (
      phone.phoneId === clientId
      && phone.state === "active"
      && phone.epoch === expectedEpoch
      && typeof phone.identityKey === "string"
      && typeof phone.identityKeyId === "string"
    ) {
      return {
        kind: "ios",
        spkiB64u: phone.identityKey,
        keyId: phone.identityKeyId,
      };
    }
    return null;
  }
  return null;
}

function unwrapSqlPayload(
  raw: unknown,
): { ok: true; data: Record<string, unknown> } | { ok: false; error: CompanyWorkRefusalCode } {
  const rec = asRecord(raw);
  if (!rec || typeof rec.ok !== "boolean") {
    return { ok: false, error: "unavailable" };
  }
  if (!rec.ok) {
    const code = isCompanyWorkRefusalCode(rec.error) ? rec.error : "unavailable";
    return { ok: false, error: code };
  }
  const { ok: _ok, ...rest } = rec;
  return { ok: true, data: rest };
}

export interface CompanyWorkRateLimitResult {
  allowed: boolean;
  retryAfterSeconds?: number;
}

export interface MatrixCompanyWorkOptions {
  enabled?: () => boolean;
  targetAudience?: () => "internal" | "public";
  signer?: () => CompanyWorkAssertionSigner;
  allowedEndpointSuffixes?: () => readonly string[];
  nowMs?: () => number;
  checkRateLimit?: (
    owner: string,
    kind: "read" | "manage" | "mint" | "ticket",
  ) => Promise<CompanyWorkRateLimitResult>;
}

const RATE_LIMIT_CONFIG = {
  read: { count: 600, windowSeconds: 3600 },
  manage: { count: 120, windowSeconds: 3600 },
  mint: { count: 360, windowSeconds: 3600 },
  ticket: { count: 360, windowSeconds: 3600 },
} as const;

type ParsedMintRequest = ReturnType<typeof CompanyWorkMintRequestSchema.parse>;
type ParsedTicketIssueRequest = ReturnType<typeof CompanyWorkTicketIssueRequestSchema.parse>;

type CompanyWorkAdmittedOutcome =
  | { status: "ok"; actorPrincipal: string; result: unknown }
  | { status: "capability_off" }
  | { status: "unavailable" }
  | { status: "rate_limited"; retryAfterSeconds: number }
  | { status: "refusal"; error: CompanyWorkRefusalCode };

type CompanyWorkClientIdentityAdmittedOutcome =
  | { status: "ok"; actorPrincipal: string; client: VerifiedClientIdentity | null }
  | { status: "admitted"; actorPrincipal: string }
  | { status: "capability_off" }
  | { status: "unavailable" }
  | { status: "rate_limited"; retryAfterSeconds: number }
  | { status: "refusal"; error: CompanyWorkRefusalCode };

function isMissingRpcError(error: unknown): boolean {
  if (typeof error !== "object" || error === null) return false;
  const code = (error as { code?: unknown }).code;
  return code === "42883" || code === "PGRST202";
}

function parseCompanyWorkAdmittedBase(
  rec: Record<string, unknown> | null,
):
  | { status: "capability_off" }
  | { status: "unavailable" }
  | { status: "rate_limited"; retryAfterSeconds: number }
  | { status: "refusal"; error: CompanyWorkRefusalCode }
  | null {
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
      isCompanyWorkRefusalCode(rec.error) && rec.error !== "fresh_acceptance_required"
        ? rec.error
        : "unavailable";
    return { status: "refusal", error: err };
  }
  return null;
}

function parseCompanyWorkAdmitted(raw: unknown): CompanyWorkAdmittedOutcome {
  const rec = asRecord(raw);
  const base = parseCompanyWorkAdmittedBase(rec);
  if (base) return base;
  if (
    rec
    && rec.status === "ok"
    && typeof rec.actorPrincipal === "string"
    && UUID_RE.test(rec.actorPrincipal)
    && Object.hasOwn(rec, "result")
  ) {
    return { status: "ok", actorPrincipal: rec.actorPrincipal, result: rec.result };
  }
  return { status: "unavailable" };
}

function parseCompanyWorkClientIdentityAdmitted(
  raw: unknown,
): CompanyWorkClientIdentityAdmittedOutcome {
  const rec = asRecord(raw);
  const base = parseCompanyWorkAdmittedBase(rec);
  if (base) return base;
  if (
    rec
    && rec.status === "admitted"
    && typeof rec.actorPrincipal === "string"
    && UUID_RE.test(rec.actorPrincipal)
  ) {
    return { status: "admitted", actorPrincipal: rec.actorPrincipal };
  }
  if (
    rec
    && rec.status === "ok"
    && typeof rec.actorPrincipal === "string"
    && UUID_RE.test(rec.actorPrincipal)
    && Object.hasOwn(rec, "client")
  ) {
    if (rec.client === null) {
      return { status: "ok", actorPrincipal: rec.actorPrincipal, client: null };
    }
    const clientRec = asRecord(rec.client);
    if (
      clientRec
      && (clientRec.kind === "desktop" || clientRec.kind === "ios")
      && typeof clientRec.spkiB64u === "string"
      && typeof clientRec.keyId === "string"
    ) {
      return {
        status: "ok",
        actorPrincipal: rec.actorPrincipal,
        client: {
          kind: clientRec.kind,
          spkiB64u: clientRec.spkiB64u,
          keyId: clientRec.keyId,
        },
      };
    }
  }
  return { status: "unavailable" };
}

function formatCompanyWorkActionResponse(
  action: Exclude<CompanyWorkRouteAction, { kind: "assertion" } | { kind: "tickets" }>,
  rawSql: unknown,
  meta: { designationId?: string | undefined; thread?: string | undefined } = {},
): Response {
  const unwrapped = unwrapSqlPayload(rawSql);
  if (!unwrapped.ok) return companyWorkErrorResponse(unwrapped.error);
  if (action.kind === "summary") {
    const wire = CompanyWorkSummaryResponseSchema.safeParse(unwrapped.data);
    if (!wire.success || wire.data.companyId !== action.companyId) {
      return companyWorkErrorResponse("unavailable");
    }
    return companyWorkJson(wire.data, 200);
  }
  if (action.kind === "settings") {
    const wire = CompanyWorkSettingsResponseSchema.safeParse(unwrapped.data);
    if (!wire.success || wire.data.companyId !== action.companyId) {
      return companyWorkErrorResponse("unavailable");
    }
    return companyWorkJson(wire.data, 200);
  }
  if (action.kind === "host-authority") {
    const wire = CompanyWorkHostAuthorityResponseSchema.safeParse(unwrapped.data);
    if (!wire.success) return companyWorkErrorResponse("unavailable");
    return companyWorkJson(wire.data, 200);
  }
  if (action.kind === "host-release") {
    if (unwrapped.data.cleanupKind === "erase") {
      return companyWorkErrorResponse("erase_authorized");
    }
    const wire = CompanyWorkHostReleaseResponseSchema.safeParse(unwrapped.data);
    if (!wire.success) return companyWorkErrorResponse("unavailable");
    return companyWorkJson(wire.data, 200);
  }
  if (action.kind === "host-abandon") {
    const wire = CompanyWorkHostAbandonResponseSchema.safeParse(unwrapped.data);
    if (!wire.success || wire.data.designationId !== meta.designationId) {
      return companyWorkErrorResponse("unavailable");
    }
    return companyWorkJson(wire.data, 200);
  }
  if (action.kind === "host-erase") {
    const wire = CompanyWorkHostEraseResponseSchema.safeParse(unwrapped.data);
    if (!wire.success || wire.data.designationId !== meta.designationId) {
      return companyWorkErrorResponse("unavailable");
    }
    return companyWorkJson(wire.data, 200);
  }
  const wire = CompanyWorkActionsListResponseSchema.safeParse(unwrapped.data);
  if (!wire.success || wire.data.companyId !== action.companyId || wire.data.thread !== meta.thread) {
    return companyWorkErrorResponse("unavailable");
  }
  return companyWorkJson(wire.data, 200);
}

export function mapErrorToCompanyWorkRefusal(error: unknown): Response {
  if (error instanceof CloudAuthorityError) {
    const reason = error.reason;
    if (reason && isCompanyWorkRefusalCode(reason) && reason !== "fresh_acceptance_required") {
      return companyWorkErrorResponse(reason, { retryAfterSeconds: error.retryAfterSeconds });
    }
    if (error.status === 400) return companyWorkErrorResponse("bad_signature");
    if (error.status === 401) return companyWorkErrorResponse("bad_host_proof");
    if (error.status === 403) return companyWorkErrorResponse("authority_denied");
    if (error.status === 409) return companyWorkErrorResponse("stale_binding");
    if (error.status === 429) {
      return companyWorkErrorResponse("rate_limited", { retryAfterSeconds: error.retryAfterSeconds });
    }
    return companyWorkErrorResponse("unavailable");
  }
  if (error instanceof MatrixAuthorityError) {
    if (error.status === 401) return companyWorkUnauthenticatedResponse();
    if (error.status === 403) return companyWorkErrorResponse("authority_denied");
    if (error.status === 404) return companyWorkErrorResponse("host_unknown");
    if (error.status === 400) return companyWorkErrorResponse("bad_signature");
    if (error.status === 429) {
      return companyWorkErrorResponse("rate_limited", { retryAfterSeconds: error.retryAfterSeconds });
    }
    return companyWorkErrorResponse("unavailable");
  }
  return companyWorkErrorResponse("unavailable");
}

function expectedMethodFor(action: CompanyWorkRouteAction["kind"]): string {
  switch (action) {
    case "summary":
    case "actions":
      return "GET";
    case "settings":
      return "PUT";
    case "host-authority":
      return "PATCH";
    case "host-release":
      return "DELETE";
    case "host-abandon":
    case "host-erase":
    case "assertion":
    case "tickets":
      return "POST";
  }
}

function rateLimitKindFor(
  action: CompanyWorkRouteAction["kind"],
): "read" | "manage" | "mint" | "ticket" {
  switch (action) {
    case "summary":
    case "actions":
      return "read";
    case "assertion":
      return "mint";
    case "tickets":
      return "ticket";
    default:
      return "manage";
  }
}

/**
 * Handler for all nine `/api/matrix/v1/companies/{companyId}/work/**` teammate routes
 * (Plan Rev 4 §10.2, spec/company-work/v1, spec/mobile-native-api/v1.7).
 * Enforces MAS introspection (Desktop + iOS native clients), no-cookie, no-Origin,
 * `Cache-Control: no-store`, `x-atum-company-work-contract: 1`, `ATUM_COMPANY_WORK_ENABLED`,
 * entitlement, rate limits, G-ACP HOLD (`AllowOnce`/`Answer` -> 403 `kind_not_enabled`),
 * P-256 request verification, and purpose-separated Ed25519 JWT signing.
 */
export function matrixCompanyWork(
  config: CompanyWorkAdmissionConfig,
  mas: Pick<MasAuthority, "introspect">,
  rpc: Rpc,
  options: MatrixCompanyWorkOptions = {},
) {
  const native = nativeDomainAdmission(config);
  const isEnabled = options.enabled ?? (() => companyWorkRolloutEnabled(process.env));
  const getTargetAudience = options.targetAudience ?? (() => companyWorkTargetAudience(process.env));
  const getSigner = options.signer ?? (() => companyWorkAssertionSigner(process.env));
  const getAllowedSuffixes =
    options.allowedEndpointSuffixes ?? (() => companyWorkAllowedEndpointSuffixes(process.env));
  const getNowMs = options.nowMs ?? (() => Date.now());
  const customRateLimit = options.checkRateLimit;
  const checkRateLimit =
    customRateLimit
    ?? (async (owner: string, kind: "read" | "manage" | "mint" | "ticket") => {
      const cfg = RATE_LIMIT_CONFIG[kind];
      const raw = await rpc("check_rate_limit", {
        bucket_key: `company-work:${owner}:${kind}`,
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

  return async (request: Request, action: CompanyWorkRouteAction): Promise<Response> => {
    try {
      if (findForbiddenHeader(request.headers)) return companyWorkErrorResponse("capability_off");

      const expectedMethod = expectedMethodFor(action.kind);
      if (request.method !== expectedMethod) {
        return new Response(null, {
          status: 405,
          headers: { ...RESPONSE_HEADERS, Allow: expectedMethod },
        });
      }

      const url = new URL(request.url);
      if (action.kind !== "actions" && url.search) {
        return companyWorkErrorResponse("bad_signature");
      }

      if (
        request.headers.get(COMPANY_WORK_CONTRACT_HEADER) !== COMPANY_WORK_CONTRACT_HEADER_VALUE
      ) {
        return companyWorkErrorResponse("contract_unsupported");
      }

      if (!isEnabled()) {
        return companyWorkErrorResponse("capability_off");
      }

      const token = bearerToken(request);
      if (!token) {
        return companyWorkUnauthenticatedResponse();
      }

      const introspected = validIntrospectedAccessToken(await mas.introspect(token), native.issuer, Date.now() / 1000);
      const nowMs = getNowMs();
      const nowSec = Math.floor(nowMs / 1000);
      if (!introspected) {
        return companyWorkUnauthenticatedResponse();
      }

      if (!resolveMatrixTransport(config, introspected.client_id)) {
        return companyWorkErrorResponse("capability_off");
      }

      const identity = introspectedRequestIdentity(
        introspected,
        native,
        token,
        request.headers.get("x-atum-matrix-authorization"),
      );

      let preReadSimple:
        | { ok: true; params: Record<string, unknown>; designationId?: string; thread?: string }
        | { ok: false }
        | undefined;
      let preReadAssertion: { ok: true; data: ParsedMintRequest } | { ok: false } | undefined;
      let preReadTicket:
        | { ok: true; data: ParsedTicketIssueRequest }
        | { ok: false; error: CompanyWorkRefusalCode }
        | undefined;
      let fastActorPrincipal: string | undefined;
      let fastClientIdentity: VerifiedClientIdentity | null | undefined;

      // Batch 5C (0679): collapse matrix_resolve_principal + roster_policy_effective +
      // check_rate_limit + domain read/write (or client identity lookup) into 1 RPC when
      // using the default DB rate limiter, with automatic 42883/PGRST202 fallback.
      if (customRateLimit === undefined) {
        const companyIdValid = UUID_RE.test(action.companyId);
        const limitKind = rateLimitKindFor(action.kind);
        const cfg = RATE_LIMIT_CONFIG[limitKind];

        if (action.kind !== "assertion" && action.kind !== "tickets") {
          let params: Record<string, unknown> = {};
          let execute = false;
          let designationId: string | undefined;
          let thread: string | undefined;

          if (companyIdValid) {
            if (action.kind === "summary" || action.kind === "host-release") {
              const empty = await requireEmptyBody(request).then(() => true, () => false);
              execute = empty;
              preReadSimple = empty ? { ok: true, params } : { ok: false };
            } else if (action.kind === "actions") {
              const empty = await requireEmptyBody(request).then(() => true, () => false);
              const keys = Array.from(url.searchParams.keys());
              const threads = url.searchParams.getAll("thread");
              if (empty && keys.length === 1 && threads.length === 1 && OPAQUE_ID_RE.test(threads[0]!)) {
                thread = threads[0]!;
                params = { thread };
                execute = true;
                preReadSimple = { ok: true, params, thread };
              } else {
                preReadSimple = { ok: false };
              }
            } else {
              try {
                const raw = await readBoundedJson(request, MAX_BODY_BYTES);
                if (action.kind === "settings") {
                  const parsed = CompanyWorkSettingsRequestSchema.safeParse(raw);
                  if (parsed.success) {
                    params = { enabled: parsed.data.enabled };
                    execute = true;
                    preReadSimple = { ok: true, params };
                  } else {
                    preReadSimple = { ok: false };
                  }
                } else if (action.kind === "host-authority") {
                  const parsed = CompanyWorkHostAuthorityRequestSchema.safeParse(raw);
                  if (parsed.success) {
                    params = { memberAuthority: parsed.data.memberAuthority };
                    execute = true;
                    preReadSimple = { ok: true, params };
                  } else {
                    preReadSimple = { ok: false };
                  }
                } else if (action.kind === "host-abandon") {
                  const parsed = CompanyWorkHostAbandonRequestSchema.safeParse(raw);
                  if (parsed.success) {
                    designationId = parsed.data.designationId;
                    params = { designationId };
                    execute = true;
                    preReadSimple = { ok: true, params, designationId };
                  } else {
                    preReadSimple = { ok: false };
                  }
                } else {
                  const parsed = CompanyWorkHostEraseRequestSchema.safeParse(raw);
                  if (parsed.success) {
                    designationId = parsed.data.designationId;
                    params = { designationId };
                    execute = true;
                    preReadSimple = { ok: true, params, designationId };
                  } else {
                    preReadSimple = { ok: false };
                  }
                }
              } catch {
                preReadSimple = { ok: false };
              }
            }
          }

          let rawAdmitted: unknown;
          let fallback = false;
          try {
            rawAdmitted = await rpc("company_work_admitted", {
              p_issuer: identity.issuer,
              p_subject: identity.subject,
              p_target_audience: getTargetAudience(),
              p_company: companyIdValid ? action.companyId : null,
              p_action: action.kind,
              p_params: params,
              p_limit: cfg.count,
              p_window_seconds: cfg.windowSeconds,
              p_execute: execute,
            });
          } catch (error) {
            if (isMissingRpcError(error)) {
              fallback = true;
            } else {
              throw error;
            }
          }
          if (!fallback) {
            const admitted = parseCompanyWorkAdmitted(rawAdmitted);
            if (admitted.status === "capability_off") return companyWorkErrorResponse("capability_off");
            if (admitted.status === "unavailable") return companyWorkErrorResponse("unavailable");
            if (admitted.status === "rate_limited") {
              return companyWorkErrorResponse("rate_limited", {
                retryAfterSeconds: admitted.retryAfterSeconds,
              });
            }
            if (admitted.status === "refusal") return companyWorkErrorResponse(admitted.error);
            return formatCompanyWorkActionResponse(action, admitted.result, { designationId, thread });
          }
        } else {
          let clientId: string | null = null;
          let clientEpoch: number | null = null;
          let doLookup = false;

          if (companyIdValid) {
            if (action.kind === "assertion") {
              try {
                const raw = await readBoundedJson(request, MAX_BODY_BYTES);
                const parsed = CompanyWorkMintRequestSchema.safeParse(raw);
                if (
                  parsed.success
                  && parsed.data.body.company === action.companyId
                  && Math.abs(nowSec - parsed.data.body.iat) <= COMPANY_WORK_LIMITS.mintRequestIatWindowSeconds
                ) {
                  preReadAssertion = { ok: true, data: parsed.data };
                  clientId = parsed.data.body.client.id;
                  clientEpoch = parsed.data.body.client.epoch;
                  doLookup = true;
                } else {
                  preReadAssertion = { ok: false };
                }
              } catch {
                preReadAssertion = { ok: false };
              }
            } else {
              try {
                const raw = await readBoundedJson(request, MAX_BODY_BYTES);
                const rawObj = asRecord(raw);
                if (rawObj?.kind === "AllowOnce" || rawObj?.kind === "Answer") {
                  preReadTicket = { ok: false, error: "kind_not_enabled" };
                } else {
                  const parsed = CompanyWorkTicketIssueRequestSchema.safeParse(raw);
                  if (
                    parsed.success
                    && parsed.data.action.company === action.companyId
                    && Math.abs(nowSec - parsed.data.action.iat) <= COMPANY_WORK_LIMITS.ticketIssueIatWindowSeconds
                  ) {
                    preReadTicket = { ok: true, data: parsed.data };
                    clientId = parsed.data.action.client.id;
                    clientEpoch = parsed.data.action.client.epoch;
                    doLookup = true;
                  } else {
                    preReadTicket = { ok: false, error: "bad_signature" };
                  }
                }
              } catch {
                preReadTicket = { ok: false, error: "bad_signature" };
              }
            }
          }

          let rawAdmitted: unknown;
          let fallback = false;
          try {
            rawAdmitted = await rpc("company_work_client_identity_admitted", {
              p_issuer: identity.issuer,
              p_subject: identity.subject,
              p_target_audience: getTargetAudience(),
              p_company: companyIdValid ? action.companyId : null,
              p_limit_kind: action.kind === "assertion" ? "mint" : "ticket",
              p_client_id: clientId,
              // Wire epochs are safe integers, but both stored epochs and this RPC use int4.
              // An impossible epoch must still reach admission and resolve to a null client.
              p_client_epoch: clientEpoch !== null && clientEpoch > 2_147_483_647 ? null : clientEpoch,
              p_limit: cfg.count,
              p_window_seconds: cfg.windowSeconds,
              p_lookup: doLookup,
            });
          } catch (error) {
            if (isMissingRpcError(error)) {
              fallback = true;
            } else {
              throw error;
            }
          }
          if (!fallback) {
            const admitted = parseCompanyWorkClientIdentityAdmitted(rawAdmitted);
            if (admitted.status === "capability_off") return companyWorkErrorResponse("capability_off");
            if (admitted.status === "unavailable") return companyWorkErrorResponse("unavailable");
            if (admitted.status === "rate_limited") {
              return companyWorkErrorResponse("rate_limited", {
                retryAfterSeconds: admitted.retryAfterSeconds,
              });
            }
            if (admitted.status === "refusal") return companyWorkErrorResponse(admitted.error);
            if (admitted.status === "admitted") {
              if (action.kind === "tickets" && preReadTicket && !preReadTicket.ok) {
                return companyWorkErrorResponse(preReadTicket.error);
              }
              return companyWorkErrorResponse("bad_signature");
            }
            fastActorPrincipal = admitted.actorPrincipal;
            fastClientIdentity = admitted.client;
          }
        }
      }

      let actorPrincipal: string;
      if (fastActorPrincipal !== undefined) {
        actorPrincipal = fastActorPrincipal;
      } else {
        const ownerRow = asRecord(
          await rpc("matrix_resolve_principal", {
            p_issuer: identity.issuer,
            p_subject: identity.subject,
          }),
        );
        const resolved = typeof ownerRow?.principal === "string" ? ownerRow.principal : null;
        if (!resolved || !UUID_RE.test(resolved)) {
          return companyWorkErrorResponse("unavailable");
        }
        actorPrincipal = resolved;

        const entitled = await isCompanyWorkCallerEntitled(rpc, actorPrincipal, getTargetAudience());
        if (!entitled) {
          return companyWorkErrorResponse("capability_off");
        }

        if (!UUID_RE.test(action.companyId)) {
          return companyWorkErrorResponse("not_member");
        }

        const rate = await checkRateLimit(actorPrincipal, rateLimitKindFor(action.kind));
        if (!rate.allowed) {
          return companyWorkErrorResponse("rate_limited", {
            retryAfterSeconds: rate.retryAfterSeconds,
          });
        }
      }

      if (action.kind === "summary") {
        if (preReadSimple === undefined) {
          await requireEmptyBody(request);
        } else if (!preReadSimple.ok) {
          return companyWorkErrorResponse("bad_signature");
        }
        return formatCompanyWorkActionResponse(
          action,
          await rpc("company_work_read", {
            p_actor: actorPrincipal,
            p_company: action.companyId,
          }),
        );
      }

      if (action.kind === "settings") {
        let enabled: boolean;
        if (preReadSimple !== undefined) {
          if (!preReadSimple.ok) return companyWorkErrorResponse("bad_signature");
          enabled = preReadSimple.params.enabled as boolean;
        } else {
          const raw = await readBoundedJson(request, MAX_BODY_BYTES);
          const parsed = CompanyWorkSettingsRequestSchema.safeParse(raw);
          if (!parsed.success) return companyWorkErrorResponse("bad_signature");
          enabled = parsed.data.enabled;
        }
        return formatCompanyWorkActionResponse(
          action,
          await rpc("company_work_configure", {
            p_actor: actorPrincipal,
            p_company: action.companyId,
            p_enabled: enabled,
          }),
        );
      }

      if (action.kind === "host-authority") {
        let memberAuthority: string;
        if (preReadSimple !== undefined) {
          if (!preReadSimple.ok) return companyWorkErrorResponse("bad_signature");
          memberAuthority = preReadSimple.params.memberAuthority as string;
        } else {
          const raw = await readBoundedJson(request, MAX_BODY_BYTES);
          const parsed = CompanyWorkHostAuthorityRequestSchema.safeParse(raw);
          if (!parsed.success) return companyWorkErrorResponse("bad_signature");
          memberAuthority = parsed.data.memberAuthority;
        }
        return formatCompanyWorkActionResponse(
          action,
          await rpc("company_work_set_authority", {
            p_actor: actorPrincipal,
            p_company: action.companyId,
            p_member_authority: memberAuthority,
          }),
        );
      }

      if (action.kind === "host-release") {
        if (preReadSimple === undefined) {
          await requireEmptyBody(request);
        } else if (!preReadSimple.ok) {
          return companyWorkErrorResponse("bad_signature");
        }
        return formatCompanyWorkActionResponse(
          action,
          await rpc("company_work_host_release", {
            p_actor: actorPrincipal,
            p_company: action.companyId,
          }),
        );
      }

      if (action.kind === "host-abandon") {
        let designationId: string;
        if (preReadSimple !== undefined) {
          if (!preReadSimple.ok || !preReadSimple.designationId) {
            return companyWorkErrorResponse("bad_signature");
          }
          designationId = preReadSimple.designationId;
        } else {
          const raw = await readBoundedJson(request, MAX_BODY_BYTES);
          const parsed = CompanyWorkHostAbandonRequestSchema.safeParse(raw);
          if (!parsed.success) return companyWorkErrorResponse("bad_signature");
          designationId = parsed.data.designationId;
        }
        return formatCompanyWorkActionResponse(
          action,
          await rpc("company_work_host_abandon", {
            p_actor: actorPrincipal,
            p_company: action.companyId,
            p_designation: designationId,
          }),
          { designationId },
        );
      }

      if (action.kind === "host-erase") {
        let designationId: string;
        if (preReadSimple !== undefined) {
          if (!preReadSimple.ok || !preReadSimple.designationId) {
            return companyWorkErrorResponse("bad_signature");
          }
          designationId = preReadSimple.designationId;
        } else {
          const raw = await readBoundedJson(request, MAX_BODY_BYTES);
          const parsed = CompanyWorkHostEraseRequestSchema.safeParse(raw);
          if (!parsed.success) return companyWorkErrorResponse("bad_signature");
          designationId = parsed.data.designationId;
        }
        return formatCompanyWorkActionResponse(
          action,
          await rpc("company_work_host_erase_request", {
            p_actor: actorPrincipal,
            p_company: action.companyId,
            p_designation: designationId,
          }),
          { designationId },
        );
      }

      if (action.kind === "actions") {
        let thread: string;
        if (preReadSimple !== undefined) {
          if (!preReadSimple.ok || !preReadSimple.thread) {
            return companyWorkErrorResponse("bad_signature");
          }
          thread = preReadSimple.thread;
        } else {
          await requireEmptyBody(request);
          const keys = Array.from(url.searchParams.keys());
          const threads = url.searchParams.getAll("thread");
          if (keys.length !== 1 || threads.length !== 1 || !OPAQUE_ID_RE.test(threads[0]!)) {
            return companyWorkErrorResponse("bad_signature");
          }
          thread = threads[0]!;
        }
        return formatCompanyWorkActionResponse(
          action,
          await rpc("company_work_directory", {
            p_actor: actorPrincipal,
            p_company: action.companyId,
            p_thread: thread,
          }),
          { thread },
        );
      }

      if (action.kind === "assertion") {
        let parsedAssertion: ParsedMintRequest;
        if (preReadAssertion !== undefined) {
          if (!preReadAssertion.ok) return companyWorkErrorResponse("bad_signature");
          parsedAssertion = preReadAssertion.data;
        } else {
          const raw = await readBoundedJson(request, MAX_BODY_BYTES);
          const parsed = CompanyWorkMintRequestSchema.safeParse(raw);
          if (!parsed.success) return companyWorkErrorResponse("bad_signature");
          if (parsed.data.body.company !== action.companyId) {
            return companyWorkErrorResponse("bad_signature");
          }
          if (Math.abs(nowSec - parsed.data.body.iat) > COMPANY_WORK_LIMITS.mintRequestIatWindowSeconds) {
            return companyWorkErrorResponse("bad_signature");
          }
          parsedAssertion = parsed.data;
        }
        const { body, sig } = parsedAssertion;

        const clientIdentity =
          fastActorPrincipal !== undefined
            ? fastClientIdentity ?? null
            : await lookupCallerClientIdentity(
                rpc,
                actorPrincipal,
                body.client.id,
                body.client.epoch,
              );
        if (!clientIdentity) {
          return companyWorkErrorResponse("device_not_registered");
        }
        if (!verifyCompanyWorkP256Signature(clientIdentity.spkiB64u, "MintRequest", body, sig)) {
          return companyWorkErrorResponse("bad_signature");
        }

        const unwrapped = unwrapSqlPayload(
          await rpc("company_work_mint_check", {
            p_actor: actorPrincipal,
            p_company: action.companyId,
            p_designation: body.designation,
            p_client: body.client.id,
            p_client_epoch: body.client.epoch,
            p_iat: body.iat,
            p_nonce: body.nonce,
            p_verified_key_id: clientIdentity.keyId,
          }),
        );
        if (!unwrapped.ok) return companyWorkErrorResponse(unwrapped.error);
        const facts = unwrapped.data;
        const host = asRecord(facts.host);
        const designation = asRecord(facts.designation);
        const client = asRecord(facts.client);
        if (
          typeof facts.sub !== "string"
          || typeof facts.authority !== "string"
          || facts.company !== action.companyId
          || typeof facts.cgen !== "number"
          || typeof facts.inc !== "number"
          || !host
          || typeof host.id !== "string"
          || typeof host.epoch !== "number"
          || typeof host.link !== "number"
          || !designation
          || typeof designation.id !== "string"
          || typeof designation.epoch !== "number"
          || typeof designation.agen !== "number"
          || typeof facts.env !== "string"
          || !client
          || (client.kind !== "desktop" && client.kind !== "ios")
          || client.id !== body.client.id
          || client.epoch !== body.client.epoch
          || client.jkt !== clientIdentity.keyId
          || typeof facts.endpoint !== "string"
        ) {
          return companyWorkErrorResponse("unavailable");
        }
        if (!isAllowedCompanyWorkEndpoint(facts.endpoint, process.env, getAllowedSuffixes())) {
          return companyWorkErrorResponse("host_unavailable");
        }

        let signer: CompanyWorkAssertionSigner;
        try {
          signer = getSigner();
        } catch {
          return companyWorkErrorResponse("unavailable");
        }

        const mintNow =
          typeof facts.serverTime === "number" && Number.isSafeInteger(facts.serverTime)
            ? facts.serverTime
            : nowSec;
        const minted = signer.mintReadAssertion(
          {
            memberRef: facts.sub,
            company: action.companyId,
            cgen: facts.cgen,
            inc: facts.inc,
            host: { id: host.id, epoch: host.epoch, link: host.link },
            designation: {
              id: designation.id,
              epoch: designation.epoch,
              agen: designation.agen,
            },
            env: facts.env,
            authority: facts.authority as "read" | "reply" | "approve",
            client: {
              kind: client.kind,
              id: client.id as string,
              epoch: client.epoch as number,
              jkt: client.jkt as string,
            },
          },
          mintNow,
        );

        const wire = CompanyWorkMintResponseSchema.safeParse({
          assertion: minted.assertion,
          expiresAt: minted.expiresAt,
          endpoint: facts.endpoint,
        });
        if (!wire.success) return companyWorkErrorResponse("unavailable");
        return companyWorkJson(wire.data, 200);
      }

      // action.kind === "tickets"
      let parsedTicket: ParsedTicketIssueRequest;
      if (preReadTicket !== undefined) {
        if (!preReadTicket.ok) return companyWorkErrorResponse(preReadTicket.error);
        parsedTicket = preReadTicket.data;
      } else {
        const raw = await readBoundedJson(request, MAX_BODY_BYTES);
        const rawObj = asRecord(raw);
        // Binding Gate G-ACP HOLD AllowOnce: refuse reserved kinds with 403 kind_not_enabled.
        if (rawObj?.kind === "AllowOnce" || rawObj?.kind === "Answer") {
          return companyWorkErrorResponse("kind_not_enabled");
        }
        const parsed = CompanyWorkTicketIssueRequestSchema.safeParse(raw);
        if (!parsed.success) return companyWorkErrorResponse("bad_signature");
        if (parsed.data.action.company !== action.companyId) {
          return companyWorkErrorResponse("bad_signature");
        }
        if (Math.abs(nowSec - parsed.data.action.iat) > COMPANY_WORK_LIMITS.ticketIssueIatWindowSeconds) {
          return companyWorkErrorResponse("bad_signature");
        }
        parsedTicket = parsed.data;
      }
      const { kind, action: actionPayload, sig } = parsedTicket;

      const clientIdentity =
        fastActorPrincipal !== undefined
          ? fastClientIdentity ?? null
          : await lookupCallerClientIdentity(
              rpc,
              actorPrincipal,
              actionPayload.client.id,
              actionPayload.client.epoch,
            );
      if (!clientIdentity) {
        return companyWorkErrorResponse("device_not_registered");
      }
      if (actionPayload.client.jkt !== clientIdentity.keyId) {
        return companyWorkErrorResponse("bad_signature");
      }

      const canonical = companyWorkActionBytes(kind, actionPayload as never);
      if (!canonical.enabled) {
        return companyWorkErrorResponse("kind_not_enabled");
      }
      if (!verifyCompanyWorkP256RawBytes(clientIdentity.spkiB64u, canonical.bytes, sig)) {
        return companyWorkErrorResponse("bad_signature");
      }

      const cnfJwk = exportCompanyWorkP256Jwk(clientIdentity.spkiB64u);
      if (!cnfJwk) {
        return companyWorkErrorResponse("unavailable");
      }

      const unwrapped = unwrapSqlPayload(
        await rpc("company_work_ticket_issue", {
          p_actor: actorPrincipal,
          p_company: action.companyId,
          p_kind: kind,
          p_action: actionPayload,
          p_digest: canonical.sha256,
          p_verified_key_id: clientIdentity.keyId,
        }),
      );
      if (!unwrapped.ok) return companyWorkErrorResponse(unwrapped.error);
      const issued = unwrapped.data;
      const actor = asRecord(issued.actor);
      const host = asRecord(issued.host);
      const designation = asRecord(issued.designation);
      const client = asRecord(issued.client);
      if (
        typeof issued.ticketId !== "string"
        || typeof issued.actionId !== "string"
        || issued.kind !== kind
        || issued.digest !== canonical.sha256
        || typeof issued.issuedAt !== "number"
        || typeof issued.expiresAt !== "number"
        || typeof issued.stampedAt !== "string"
        || issued.company !== action.companyId
        || typeof issued.cgen !== "number"
        || typeof issued.inc !== "number"
        || typeof issued.env !== "string"
        || !actor
        || typeof actor.ref !== "string"
        || (actor.role !== "owner" && actor.role !== "admin" && actor.role !== "member")
        || (actor.authority !== "reply" && actor.authority !== "approve")
        || !host
        || typeof host.id !== "string"
        || typeof host.epoch !== "number"
        || typeof host.link !== "number"
        || !designation
        || typeof designation.id !== "string"
        || typeof designation.epoch !== "number"
        || typeof designation.agen !== "number"
        || !client
        || (client.kind !== "desktop" && client.kind !== "ios")
        || client.id !== actionPayload.client.id
        || client.epoch !== actionPayload.client.epoch
        || client.jkt !== clientIdentity.keyId
      ) {
        return companyWorkErrorResponse("unavailable");
      }
      if (
        typeof issued.endpoint !== "string"
        || !isAllowedCompanyWorkEndpoint(issued.endpoint, process.env, getAllowedSuffixes())
      ) {
        return companyWorkErrorResponse("host_unavailable");
      }

      let signer: CompanyWorkAssertionSigner;
      try {
        signer = getSigner();
      } catch {
        return companyWorkErrorResponse("unavailable");
      }

      const signed = signer.mintActionTicket(
        {
          kind: kind as CompanyWorkEnabledActionKind,
          company: action.companyId,
          cgen: issued.cgen,
          inc: issued.inc,
          host: { id: host.id, epoch: host.epoch, link: host.link },
          designation: {
            id: designation.id,
            epoch: designation.epoch,
            agen: designation.agen,
          },
          env: issued.env,
          authority: actor.authority,
          client: {
            kind: client.kind,
            id: client.id as string,
            epoch: client.epoch as number,
            jkt: client.jkt as string,
          },
          act: {
            ticket: issued.ticketId,
            actionId: issued.actionId,
            digest: issued.digest,
          },
          actor: {
            ref: actor.ref,
            role: actor.role as CompanyWorkRole,
            authority: actor.authority,
          },
          cnf: {
            purpose: "identity",
            jkt: clientIdentity.keyId,
            jwk: cnfJwk,
          },
          stampedAt: issued.stampedAt,
        },
        issued.issuedAt,
      );

      const wire = CompanyWorkTicketIssueResponseSchema.safeParse({
        ticket: signed.ticket,
        ticketId: issued.ticketId,
        actionId: issued.actionId,
        kind,
        digest: issued.digest,
        expiresAt: signed.expiresAt,
        stampedAt: issued.stampedAt,
        endpoint: issued.endpoint,
      });
      if (!wire.success) return companyWorkErrorResponse("unavailable");
      return companyWorkJson(wire.data, 200);
    } catch (error) {
      return mapErrorToCompanyWorkRefusal(error);
    }
  };
}
