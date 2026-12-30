import "server-only";
import { resolveAppRegistration, type AppRegistration } from "./app-registration";

import { createHmac, randomUUID } from "node:crypto";
import { lookup } from "node:dns/promises";
import { isIP } from "node:net";
import type { SupabaseClient } from "@supabase/supabase-js";
import { normalizeAuthPhoneIdentifier } from "./phone";

export const MOON_APP_ID = "00000000-0000-4000-8000-000000000002";
const MATCH_PROFILE = "atum.match/1";
const DEFAULT_MATCH_KEY_VERSION = 1;
const MAX_PROBE_RESPONSE_BYTES = 4_096;
const KEY_PATTERN = /^[A-Za-z0-9_-]{43}$/u;
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

type MatchEnvironment = Readonly<Record<string, string | undefined>>;
type MatchIdentifier = { kind: "email" | "phone"; value: string };
type MatchIdentity = {
  email?: string | null;
  email_confirmed_at?: string | null;
  phone?: string | null;
  phone_confirmed_at?: string | null;
};
type CandidateRow = {
  candidate_status: string;
  probe_authorized: boolean;
  probe_attempts: number;
};

export type AppMatchPublicStatus = "none" | "available" | "dismissed" | "linked";
export type AppMatchError =
  | "match_configuration_missing"
  | "match_identifier_unverified"
  | "match_provider_unavailable"
  | "match_state_unavailable"
  | "membership_inactive";

export function appMatchEnabled(
  environment: MatchEnvironment = process.env,
  userId?: string | null,
) {
  if (environment.ATUM_MOON_MATCH_ENABLED !== "true" || !userId || !UUID_PATTERN.test(userId)) {
    return false;
  }
  const cohort = (environment.ATUM_MOON_MATCH_COHORT_USER_IDS ?? "")
    .split(",")
    .map((entry) => entry.trim().toLowerCase())
    .filter(Boolean);
  return cohort.includes("*") || cohort.includes(userId.toLowerCase());
}

function decodeMatchKey(rawKey: string | undefined) {
  if (!rawKey || !KEY_PATTERN.test(rawKey)) return null;
  const decoded = Buffer.from(rawKey, "base64url");
  return decoded.length === 32 ? decoded : null;
}

function matchFingerprint(key: Buffer, kind: "email" | "phone", normalized: string) {
  return createHmac("sha256", key)
    .update(`atum.match/v1\0${kind}\0${normalized}`, "utf8")
    .digest("base64url");
}

export function appMatchFingerprints(
  user: MatchIdentity,
  rawKey = process.env.ATUM_MATCH_KEY,
  rawKeyVersion = process.env.ATUM_MATCH_KEY_VERSION,
): { identifiers: MatchIdentifier[]; keyVersion: number } | { error: AppMatchError } {
  const key = decodeMatchKey(rawKey);
  const keyVersion = rawKeyVersion === undefined || rawKeyVersion === ""
    ? DEFAULT_MATCH_KEY_VERSION
    : Number(rawKeyVersion);
  if (!key || !Number.isInteger(keyVersion) || keyVersion < 1 || keyVersion > 32_767) {
    return { error: "match_configuration_missing" };
  }
  const identifiers: MatchIdentifier[] = [];

  if (user.email && user.email_confirmed_at) {
    const normalized = user.email.trim().normalize("NFKC").toLowerCase();
    if (normalized) identifiers.push({ kind: "email", value: matchFingerprint(key, "email", normalized) });
  }
  if (user.phone && user.phone_confirmed_at) {
    const normalized = normalizeAuthPhoneIdentifier(user.phone);
    if (normalized) identifiers.push({ kind: "phone", value: matchFingerprint(key, "phone", normalized) });
  }
  if (identifiers.length === 0) return { error: "match_identifier_unverified" };
  return { identifiers, keyVersion };
}

function publicStatus(status: unknown): AppMatchPublicStatus {
  if (status === "matched") return "available";
  if (status === "dismissed") return "dismissed";
  if (status === "linked") return "linked";
  return "none";
}

function privateAddress(address: string) {
  if (isIP(address) === 4) {
    const [a = 0, b = 0] = address.split(".").map(Number);
    return a === 10 || a === 127 || a === 0 || (a === 169 && b === 254)
      || (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31)
      || (a === 100 && b >= 64 && b <= 127) || a >= 224;
  }
  const normalized = address.toLowerCase();
  const mappedIpv4 = normalized.match(/^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$/u)?.[1];
  if (mappedIpv4) return privateAddress(mappedIpv4);
  return normalized === "::" || normalized === "::1" || normalized.startsWith("fc")
    || normalized.startsWith("fd") || /^fe[89ab]/u.test(normalized)
    || normalized.startsWith("ff") || normalized.startsWith("64:ff9b::");
}

async function probeEndpoint(value: string | undefined, nodeEnvironment: string | undefined) {
  if (!value) return null;
  try {
    const url = new URL(value);
    if (url.username || url.password || url.search || url.hash) return null;
    const loopback = url.hostname === "127.0.0.1" || url.hostname === "localhost" || url.hostname === "::1";
    const localDevelopment = nodeEnvironment !== "production" && loopback;
    if (url.protocol !== "https:" && !(localDevelopment && url.protocol === "http:")) return null;
    if (!localDevelopment) {
      const addresses = await lookup(url.hostname, { all: true, verbatim: true });
      if (addresses.length === 0 || addresses.some(({ address }) => privateAddress(address))) return null;
    }
    return url.toString();
  } catch {
    return null;
  }
}

function probeResponse(value: unknown, requestId: string) {
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const record = value as Record<string, unknown>;
  if (Object.keys(record).sort().join(",") !== "matched,profile,request_id") return null;
  if (record.profile !== MATCH_PROFILE || record.request_id !== requestId
    || typeof record.matched !== "boolean") return null;
  return record.matched;
}

function membershipError(error: { message?: string } | null) {
  return error?.message?.includes("account_membership_inactive")
    ? "membership_inactive" as const
    : "match_state_unavailable" as const;
}

async function recordProbe(
  service: SupabaseClient,
  userId: string,
  appId: string,
  attempt: number,
  outcome: "matched" | "unmatched" | "probe_failed",
) {
  return service.schema("atum").rpc("record_app_match_probe", {
    target_user_id: userId,
    target_app_id: appId,
    expected_probe_attempt: attempt,
    probe_outcome: outcome,
  });
}

export async function discoverExistingAppAccount({
  user,
  service,
  appId = MOON_APP_ID,
  environment = process.env,
  fetchImpl = fetch,
}: {
  user: MatchIdentity & { id: string };
  service: SupabaseClient;
  appId?: string;
  environment?: MatchEnvironment;
  fetchImpl?: typeof fetch;
}): Promise<{ status: AppMatchPublicStatus } | { error: AppMatchError }> {
  if (!UUID_PATTERN.test(user.id) || !UUID_PATTERN.test(appId)) {
    return { error: "match_state_unavailable" };
  }
  const fingerprints = appMatchFingerprints(
    user,
    environment.ATUM_MATCH_KEY,
    environment.ATUM_MATCH_KEY_VERSION,
  );
  if ("error" in fingerprints) return fingerprints;
  const probeUrl = await probeEndpoint(environment.ATUM_MOON_MATCH_PROBE_URL, environment.NODE_ENV);
  const serviceToken = environment.ATUM_MOON_MATCH_SERVICE_TOKEN;
  if (!probeUrl || !serviceToken || serviceToken.length < 32) {
    return { error: "match_configuration_missing" };
  }

  const { data, error } = await service.schema("atum").rpc("begin_app_match_probe", {
    target_user_id: user.id,
    target_app_id: appId,
    target_match_key_version: fingerprints.keyVersion,
  }).single();
  if (error) return { error: membershipError(error) };
  const candidate = data as CandidateRow | null;
  if (!candidate || typeof candidate.candidate_status !== "string"
    || typeof candidate.probe_authorized !== "boolean"
    || !Number.isInteger(candidate.probe_attempts)) {
    return { error: "match_state_unavailable" };
  }
  if (!candidate.probe_authorized) return { status: publicStatus(candidate.candidate_status) };

  const requestId = randomUUID();
  const request = {
    profile: MATCH_PROFILE,
    request_id: requestId,
    key_version: fingerprints.keyVersion,
    identifiers: fingerprints.identifiers,
  };
  let matched: boolean | null = null;
  try {
    const response = await fetchImpl(probeUrl, {
      method: "POST",
      headers: {
        authorization: `Bearer ${serviceToken}`,
        "content-type": "application/json",
        // Every `/api/atum/*` surface rejects a request without this header with
        // 426 `unsupported_protocol_version`, before it looks at the body. The
        // probe omitted it, so every live probe failed closed and burned one of
        // the three attempts; the rest of the shell's outbound calls have always
        // sent it. Proven against Moon production 2026-08-18: without the header
        // 426, with it 200 `matched`.
        "atum-protocol-version": "0",
      },
      body: JSON.stringify(request),
      cache: "no-store",
      redirect: "error",
      signal: AbortSignal.timeout(2_500),
    });
    const declaredLength = Number(response.headers.get("content-length"));
    if (response.ok && (!Number.isFinite(declaredLength) || declaredLength <= MAX_PROBE_RESPONSE_BYTES)) {
      const body = await response.text();
      if (Buffer.byteLength(body, "utf8") <= MAX_PROBE_RESPONSE_BYTES) {
        matched = probeResponse(JSON.parse(body), requestId);
      }
    }
  } catch {
    matched = null;
  }

  const outcome = matched === null ? "probe_failed" : matched ? "matched" : "unmatched";
  const recorded = await recordProbe(service, user.id, appId, candidate.probe_attempts, outcome);
  if (recorded.error) return { error: membershipError(recorded.error) };
  if (outcome === "probe_failed") return { error: "match_provider_unavailable" };
  return { status: matched ? "available" : "none" };
}

export async function readAppMatchCandidate(
  userId: string,
  service: SupabaseClient,
  appId = MOON_APP_ID,
): Promise<{ status: AppMatchPublicStatus } | { error: AppMatchError }> {
  if (!UUID_PATTERN.test(userId) || !UUID_PATTERN.test(appId)) return { error: "match_state_unavailable" };
  const { data, error } = await service.schema("atum").rpc("app_match_candidate_for_user", {
    target_user_id: userId,
    target_app_id: appId,
  });
  return error ? { error: membershipError(error) } : { status: publicStatus(data) };
}

export async function dismissAppMatchCandidate(
  userId: string,
  service: SupabaseClient,
  appId = MOON_APP_ID,
): Promise<{ status: AppMatchPublicStatus } | { error: AppMatchError }> {
  if (!UUID_PATTERN.test(userId) || !UUID_PATTERN.test(appId)) return { error: "match_state_unavailable" };
  const { data, error } = await service.schema("atum").rpc("dismiss_app_match_candidate", {
    target_user_id: userId,
    target_app_id: appId,
  });
  return error ? { error: membershipError(error) } : { status: publicStatus(data) };
}

/** Validate a reviewed provider authorize URL from a resolved registration. */
export function registrationAuthorizeUrl(registration: Pick<AppRegistration, "connection"> | null | undefined) {
  const value = registration?.connection?.authorizeUrl;
  if (!value) return null;
  try {
    const url = new URL(value);
    if (url.protocol !== "https:" || url.username || url.password || url.search || url.hash) return null;
    return url.toString();
  } catch {
    return null;
  }
}

/** Resolve the DB-pin-selected provider authorize URL through `resolveAppRegistration` (Guardrail G7). */
export async function resolveAppConnectAuthorizeUrl(
  app: string,
  service: SupabaseClient,
  environment: MatchEnvironment = process.env,
): Promise<
  | { status: "ready"; authorizeUrl: string | null }
  | { status: "not_found" | "feature_unavailable" | "temporarily_unavailable" }
> {
  const resolved = await resolveAppRegistration(app, service, environment);
  if (resolved.status !== "ready") return { status: resolved.status };
  return { status: "ready", authorizeUrl: registrationAuthorizeUrl(resolved.registration) };
}

/** Resolve the DB-pin-selected Moon authorize URL through `resolveAppRegistration` (Guardrail G7). */
export async function resolveMoonConnectAuthorizeUrl(
  service: SupabaseClient,
  environment: MatchEnvironment = process.env,
) {
  return resolveAppConnectAuthorizeUrl("moon", service, environment);
}
