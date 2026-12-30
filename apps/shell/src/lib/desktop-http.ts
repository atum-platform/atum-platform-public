import "server-only";

import { createHash } from "node:crypto";
import { createClient } from "@supabase/supabase-js";
import { NextResponse } from "next/server";

import { accountMembershipAccess } from "@/lib/account-membership-access";
import { accountMembershipEnabled } from "@/lib/account-membership";
import { betaAccess, closedBetaEnabled } from "@/lib/beta-access";
import { getSupabaseConfig } from "@/lib/supabase/config";
import { createServiceRoleClient } from "@/lib/supabase/service";

import { bootstrapDesktopAccount } from "./desktop-account";

export const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;

export function sharedDeviceCredential(request: Request): string {
  const raw = request.headers.get("x-atum-device-credential");
  if (!raw || !/^[A-Za-z0-9_-]{43}$/.test(raw)) throw new Error("unauthorized");
  return raw;
}
/** Empty creation titles request a server-owned participant-name default. */
export function groupCreateTitle(value: unknown): string | null {
  if (value == null) return "";
  if (typeof value !== "string" || [...value.trim()].length > 80) return null;
  return value.trim();
}

const requestIdPattern = /^[A-Za-z0-9._:-]{1,128}$/;

export type DesktopErrorCode =
  | "invalid_request" | "invalid_credentials" | "unauthorized" | "token_expired" | "auth_unavailable"
  | "identifier_conflict" | "identifier_unverified" | "identifier_invalid"
  | "account_epoch_mismatch"
  | "forbidden" | "not_found" | "feature_unavailable" | "idempotency_conflict"
  | "version_conflict" | "revision_conflict" | "checkout_unavailable" | "order_pending" | "rate_limited" | "sync_cursor_expired" | "sync_backfill_required" | "upload_invalid"
  | "handle_invalid" | "handle_reserved" | "handle_taken" | "handle_cooldown"
  | "insufficient_protons" | "offer_unavailable" | "entitlement_required" | "catalog_owned"
  | "payload_too_large" | "temporarily_unavailable" | "internal_error";

const statusByCode: Record<DesktopErrorCode, number> = {
  invalid_request: 400,
  invalid_credentials: 401,
  unauthorized: 401,
  token_expired: 401,
  auth_unavailable: 503,
  identifier_conflict: 409,
  identifier_unverified: 403,
  identifier_invalid: 422,
  account_epoch_mismatch: 409,
  forbidden: 403,
  not_found: 404,
  feature_unavailable: 409,
  idempotency_conflict: 409,
  version_conflict: 409,
  revision_conflict: 409,
  checkout_unavailable: 409,
  order_pending: 409,
  rate_limited: 429,
  sync_cursor_expired: 409,
  sync_backfill_required: 409,
  upload_invalid: 400,
  handle_invalid: 422,
  handle_reserved: 422,
  handle_taken: 409,
  handle_cooldown: 409,
  insufficient_protons: 402,
  offer_unavailable: 409,
  entitlement_required: 403,
  catalog_owned: 409,
  payload_too_large: 413,
  temporarily_unavailable: 503,
  internal_error: 500,
};

export const desktopNoStoreHeaders = {
  "cache-control": "no-store, max-age=0",
  "content-type": "application/json; charset=utf-8",
};

export function requestId(request: Request): string {
  const supplied = request.headers.get("x-request-id");
  return supplied && requestIdPattern.test(supplied) ? supplied : `req_${crypto.randomUUID()}`;
}

/**
 * The error envelope on its own. Exported so a handler that must add a sibling
 * key the client already reads (the intake surface's top-level `field`) can do
 * so without re-deriving the envelope and drifting from it.
 */
export function desktopErrorBody(
  request: Request,
  code: DesktopErrorCode,
  options: { retryAfterMs?: number; details?: Record<string, unknown> } = {},
) {
  const retryable = code === "token_expired" || code === "rate_limited"
    || code === "temporarily_unavailable" || code === "auth_unavailable";
  return {
    error: {
      code,
      message_key: `messaging.error.${code}`,
      retryable,
      request_id: requestId(request),
      ...(options.retryAfterMs === undefined ? {} : { retry_after_ms: options.retryAfterMs }),
      ...(options.details === undefined ? {} : { details: options.details }),
    },
  };
}

export function desktopError(
  request: Request,
  code: DesktopErrorCode,
  options: { status?: number; retryAfterMs?: number; details?: Record<string, unknown> } = {},
) {
  return NextResponse.json(desktopErrorBody(request, code, options), {
    status: options.status ?? statusByCode[code],
    headers: desktopNoStoreHeaders,
  });
}

export function desktopJson(value: unknown, status = 200) {
  return NextResponse.json(value, { status, headers: desktopNoStoreHeaders });
}

/**
 * The verified-identifier facts an app-linking probe needs, and nothing more.
 * Carried out of `authorizeDesktop` because the bearer validation already read
 * them; re-reading the user for a second time would be a second round trip to
 * hosted GoTrue on every call.
 */
export type DesktopIdentity = {
  email: string | null;
  email_confirmed_at: string | null;
  phone: string | null;
  phone_confirmed_at: string | null;
};

export async function authorizeDesktop(
  request: Request,
  options: { bootstrap?: boolean } = {},
): Promise<
  { userId: string; token: string; identity: DesktopIdentity; response?: never }
  | { userId?: never; token?: never; identity?: never; response: NextResponse }
> {
  const authorization = request.headers.get("authorization") ?? "";
  const match = /^Bearer ([^\s]+)$/.exec(authorization);
  if (!match) return { response: desktopError(request, "unauthorized") };
  const config = getSupabaseConfig();
  if (!config) return { response: desktopError(request, "auth_unavailable") };
  const token = match[1]!;
  // Do not combine a global Authorization header with getUser(token). The
  // installed supabase-js client sends that combination differently from the
  // token-only call and hosted GoTrue rejects it. Validate first with the
  // explicit token, then create a bearer-bound data client only when the
  // membership RPC is enabled.
  const validator = createClient(config.url, config.anonKey, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  });
  const { data: { user }, error } = await validator.auth.getUser(token);
  if (error || !user) {
    const expired = error?.code === "bad_jwt" && /expir/i.test(error.message);
    return { response: desktopError(request, expired ? "token_expired" : "unauthorized") };
  }
  const membershipEnabled = accountMembershipEnabled();
  const betaEnabled = closedBetaEnabled();
  const needsBearer = membershipEnabled || betaEnabled;
  const bearer = needsBearer
    ? createClient(config.url, config.anonKey, {
        auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
        global: { headers: { Authorization: `Bearer ${token}` } },
      })
    : null;

  if (betaEnabled) {
    const access = await betaAccess(bearer!);
    if (access === "denied") {
      console.warn("desktop-auth: beta access denied", {
        event: "desktop_beta_denied",
        user_id: user.id,
        request_id: requestId(request),
      });
      return {
        response: desktopError(request, "forbidden", {
          details: { reason: "beta_access_required" },
        }),
      };
    }
    if (access === "unavailable") return { response: desktopError(request, "auth_unavailable") };
  }

  let membershipAccess: "active" | "inactive" | "unavailable" = "active";
  if (membershipEnabled) {
    membershipAccess = await accountMembershipAccess(bearer!);
    if (membershipAccess === "unavailable") return { response: desktopError(request, "auth_unavailable") };
    if (membershipAccess === "inactive" && !options.bootstrap) {
      console.warn("desktop-auth: membership blocked", {
        event: "desktop_membership_blocked",
        user_id: user.id,
        outcome: "inactive",
        request_id: requestId(request),
      });
      return { response: desktopError(request, "unauthorized") };
    }
  }

  if (options.bootstrap) {
    const service = createServiceRoleClient();
    if (!service) return { response: desktopError(request, "auth_unavailable") };
    const bootstrap = await bootstrapDesktopAccount(user, service, {
      ensureMembership: membershipAccess === "inactive",
    });
    console.info("desktop-auth: session bootstrap", {
      event: "desktop_session_bootstrap",
      user_id: user.id,
      outcome: bootstrap.ok ? "ready" : bootstrap.code,
      request_id: requestId(request),
    });
    if (!bootstrap.ok) return { response: desktopError(request, bootstrap.code) };
  }
  return {
    userId: user.id,
    token,
    identity: {
      email: user.email ?? null,
      email_confirmed_at: user.email_confirmed_at ?? null,
      phone: user.phone ?? null,
      phone_confirmed_at: user.phone_confirmed_at ?? null,
    },
  };
}

function canonical(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonical).join(",")}]`;
  if (value && typeof value === "object") {
    const record = value as Record<string, unknown>;
    return `{${Object.keys(record).sort().map((key) => `${JSON.stringify(key)}:${canonical(record[key])}`).join(",")}}`;
  }
  return JSON.stringify(value);
}

export function requestFingerprint(value: unknown): string {
  return createHash("sha256").update(canonical(value)).digest("hex");
}

export function plainObject(value: unknown): value is Record<string, unknown> {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

export async function parseDesktopJson(
  request: Request,
  allowedFields: readonly string[],
  maximumBytes = 64 * 1024,
): Promise<Record<string, unknown> | null> {
  const declaredLength = request.headers.get("content-length");
  if (declaredLength && /^\d+$/.test(declaredLength) && Number(declaredLength) > maximumBytes) return null;
  const source = await request.text().catch(() => null);
  if (source === null || Buffer.byteLength(source, "utf8") > maximumBytes) return null;
  const value = (() => {
    try { return JSON.parse(source) as unknown; } catch { return null; }
  })();
  if (!plainObject(value)) return null;
  const allowed = new Set(allowedFields);
  return Object.keys(value).some((key) => !allowed.has(key)) ? null : value;
}

export function boundedLimit(value: string | null, fallback: number, maximum: number): number | null {
  if (value === null) return fallback;
  if (!/^[1-9][0-9]*$/.test(value)) return null;
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed <= maximum ? parsed : null;
}

export function encodeOpaqueCursor(token: string | null): string | null {
  return token ? Buffer.from(token, "utf8").toString("base64url") : null;
}

export function decodeOpaqueCursor(cursor: string | null): string | null | undefined {
  if (cursor === null) return null;
  try {
    const decoded = Buffer.from(cursor, "base64url").toString("utf8");
    return uuidPattern.test(decoded) ? decoded : undefined;
  } catch {
    return undefined;
  }
}

export function groupsNegotiated(request: Request): boolean {
  return request.headers.get("x-atum-group-conversations") === "1";
}

/**
 * Addressing is an additive group capability.  Require the parent group
 * negotiation as well so a stray future header cannot change an otherwise
 * legacy desktop response.
 */
export function groupAddressingNegotiated(request: Request): boolean {
  return groupsNegotiated(request) && request.headers.get("x-atum-group-addressing") === "1";
}

/** Private advisory is separately negotiated so legacy/group-only clients do not discover it. */
export function privateAdvisoryNegotiated(request: Request): boolean {
  return groupsNegotiated(request) && request.headers.get("x-atum-private-advisory") === "1";
}

/** Shared agent authority is additive and never inferred from older headers. */
export function sharedGroupsNegotiated(request: Request): boolean {
  return groupsNegotiated(request) && request.headers.get("x-atum-group-shared-agents") === "1";
}

/** Complete-roster create-or-open behavior; never inferred for older clients. */
export function groupCreateNegotiated(request: Request): boolean {
  return groupsNegotiated(request) && request.headers.get("x-atum-group-create") === "1";
}
