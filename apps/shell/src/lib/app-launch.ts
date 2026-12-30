import "server-only";

import { createHash, randomBytes } from "node:crypto";

import type { SupabaseClient } from "@supabase/supabase-js";

import {
  APP_LAUNCH_PROFILE,
  AppLaunchEnvelopeWireSchema,
  AppLaunchIssueErrorCodeSchema,
  AppLaunchRedeemErrorCodeSchema,
  isCanonicalAppLaunchOrigin,
} from "@atum/protocol";

export type AppLaunchIssueError = ReturnType<typeof AppLaunchIssueErrorCodeSchema.parse>;
export type AppLaunchRedeemError = ReturnType<typeof AppLaunchRedeemErrorCodeSchema.parse>;
export type AppLaunchWire = ReturnType<typeof AppLaunchEnvelopeWireSchema.parse>;

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

export const LAUNCH_RESPONSE_HEADERS = Object.freeze({
  "cache-control": "private, no-store",
  "referrer-policy": "no-referrer",
});

/**
 * Issuance is dark unless the global flag is on and the member is in the
 * rollout cohort (`*` widens to everyone). Mirrors `appMatchEnabled` so the
 * two rollout gates read the same way.
 */
export function appLaunchEnabled(
  environment: Readonly<Record<string, string | undefined>> = process.env,
  userId?: string | null,
): boolean {
  if (environment.ATUM_APP_LAUNCH_ENABLED !== "true" || !userId || !UUID_PATTERN.test(userId)) {
    return false;
  }
  const cohort = (environment.ATUM_APP_LAUNCH_COHORT_USER_IDS ?? "")
    .split(",")
    .map((entry) => entry.trim().toLowerCase())
    .filter(Boolean);
  return cohort.includes("*") || cohort.includes(userId.toLowerCase());
}

/** 256 bits, unpadded base64url. Exists only in the issuing request and the launch URL. */
export function mintLaunchCode() {
  const code = randomBytes(32).toString("base64url");
  return { code, codeHash: launchCodeHash(code) };
}

export function launchCodeHash(code: string) {
  return createHash("sha256").update(code, "utf8").digest("hex");
}

/** Same canonical form as the claims digest so replay semantics match. */
export function launchRequestDigest(operation: string, fields: Readonly<Record<string, string | number>>) {
  const canonical = Object.keys(fields)
    .sort()
    .map((key) => `${key} ${String(fields[key])}`)
    .join("");
  return createHash("sha256").update(`${APP_LAUNCH_PROFILE} ${operation} ${canonical}`, "utf8").digest("hex");
}

/**
 * The signed issuer is deployment configuration, never derived from the
 * request: a forwarded Host header must not become a signed trust identity.
 */
export function launchIssuerOrigin(
  environment: Readonly<Record<string, string | undefined>> = process.env,
): string | null {
  const configured = environment.ATUM_APP_LAUNCH_ISSUER_ORIGIN?.trim();
  return configured && isCanonicalAppLaunchOrigin(configured) ? configured : null;
}

export function launchIssueErrorFromDatabase(message: string): AppLaunchIssueError | "invalid_request" | "rate_limited" {
  // The person's Matrix ID is not recorded yet (0411): a dependency state that says nothing about the app link, so it is
  // retryable and must never read as "not linked". The Shell records the person before asking; a failed record lands here.
  if (message.includes("bot_api_person_unrecorded")) return "temporarily_unavailable";
  if (message.includes("app_launch_not_linked")) return "not_linked";
  if (message.includes("app_launch_unlinked")) return "unlinked";
  if (message.includes("account_membership_inactive")) return "membership_inactive";
  if (message.includes("app_launch_route_unknown")) return "route_unknown";
  if (message.includes("app_launch_app_unavailable") || message.includes("app_launch_policy_unsupported")
    || message.includes("app_launch_app_ineligible") || message.includes("app_launch_not_in_cohort")) {
    // Ineligibility and cohort refusals are indistinguishable from an
    // unavailable app on the wire: neither tells a member the cohort exists.
    return "app_unavailable";
  }
  if (message.includes("app_launch_invalid_request")) return "invalid_request";
  return "temporarily_unavailable";
}

export type AppLaunchRedeemOutcome =
  | { status: "redeemed"; replay: boolean; wire: AppLaunchWire }
  | { status: "invalid" }
  | { status: "pending" }
  | { status: "unavailable" };

/** Parse the redemption RPC result into a typed outcome; anything malformed is unavailable, never a wire. */
export function launchRedeemOutcome(data: unknown, error: { message?: string } | null): AppLaunchRedeemOutcome {
  if (error) {
    const message = error.message ?? "";
    if (message.includes("app_launch_signature_pending")) return { status: "pending" };
    if (message.includes("app_launch_invalid_request")) return { status: "invalid" };
    return { status: "unavailable" };
  }
  if (!data || typeof data !== "object" || Array.isArray(data)) return { status: "unavailable" };
  const record = data as Record<string, unknown>;
  if (record.outcome === "invalid") return { status: "invalid" };
  if (record.outcome !== "redeemed") return { status: "unavailable" };
  const wire = AppLaunchEnvelopeWireSchema.safeParse(record.wire);
  if (!wire.success) return { status: "unavailable" };
  return { status: "redeemed", replay: record.replay === true, wire: wire.data };
}

export type AppLaunchSweepMetrics = { expired: number };

/**
 * Server-owned pending state: true only while a prepared, unexpired code for
 * this app is waiting for its signature. Any failure reads as "not pending"
 * so the general budgets apply.
 */
export async function launchCodePending(service: SupabaseClient, appId: string, codeHash: string): Promise<boolean> {
  const { data, error } = await service.schema("atum").rpc("app_launch_code_pending", {
    target_app_id: appId,
    candidate_code_hash: codeHash,
  });
  return !error && data === true;
}

/** Retention: purge terminal launch rows past the operational age (30 days). */
export async function purgeTerminalAppLaunchRows(service: SupabaseClient, boundedLimit = 500): Promise<{ purged: number }> {
  const { data, error } = await service.schema("atum").rpc("purge_terminal_app_launch_rows", {
    older_than: "30 days",
    bounded_limit: boundedLimit,
  });
  if (error || !Number.isInteger(data) || Number(data) < 0) throw new Error("app_launch_purge_unavailable");
  return { purged: Number(data) };
}

export async function expireAppLaunchCodes(service: SupabaseClient, boundedLimit = 200): Promise<AppLaunchSweepMetrics> {
  const { data, error } = await service.schema("atum").rpc("expire_app_launch_codes", {
    bounded_limit: boundedLimit,
  });
  if (error || !Number.isInteger(data) || Number(data) < 0) throw new Error("app_launch_expiry_unavailable");
  return { expired: Number(data) };
}
