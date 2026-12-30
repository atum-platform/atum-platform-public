import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";

export type RateLimitVerdict = {
  allowed: boolean;
  remaining: number;
  retryAfterSeconds: number;
};

type RateLimitRow = {
  allowed: boolean;
  remaining: number;
  retry_after_seconds: number;
};

async function consumeRateLimit(
  service: SupabaseClient,
  bucketKey: string,
  limitCount: number,
  windowSeconds: number,
): Promise<RateLimitVerdict> {
  const { data, error } = await service.schema("atum").rpc("check_rate_limit", {
    bucket_key: bucketKey,
    limit_count: limitCount,
    window_seconds: windowSeconds,
  });
  if (error) throw new Error(`rate_limit_unavailable:${error.code ?? "unknown"}`);

  const row = (Array.isArray(data) ? data[0] : data) as RateLimitRow | null;
  if (!row || typeof row.allowed !== "boolean") throw new Error("rate_limit_unavailable:invalid_response");
  return {
    allowed: row.allowed,
    remaining: Number(row.remaining) || 0,
    retryAfterSeconds: Math.max(1, Number(row.retry_after_seconds) || windowSeconds),
  };
}

export function consumeUserSearch(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `user-search:${userId}`, 20, 60 * 60);
}

export function consumeHandleAvailability(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `handle-availability:${userId}`, 60, 60 * 60);
}

export function consumeHandleRename(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `handle-rename:${userId}`, 10, 24 * 60 * 60);
}

export function consumeAvatarUpload(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `avatar-upload:${userId}`, 10, 60 * 60);
}

export function consumeMention(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `mention:${userId}`, 30, 60 * 60);
}

export function consumeInviteCreate(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `invite-create:${userId}`, 20, 24 * 60 * 60);
}

/**
 * The public /j join lookup (no session). Per source first, so one noisy source cannot spend the
 * shared allowance, then an aggregate cap that bounds total database work. Keys carry a hashed
 * source and never a token.
 */
export async function consumeInviteLanding(service: SupabaseClient, sourceKey: string) {
  const perSource = await consumeRateLimit(service, `invite-landing:src:${sourceKey}`, 60, 10 * 60);
  if (!perSource.allowed) return perSource;
  return consumeRateLimit(service, "invite-landing:all", 3_000, 10 * 60);
}

/** Limit receipt polling by source before allocating a bucket for the request ID. */
export async function consumeAccountDeletionStatus(service: SupabaseClient, requestId: string, sourceKey: string) {
  const perSource = await consumeRateLimit(service, `account-deletion-status:src:${sourceKey}`, 60, 10 * 60);
  if (!perSource.allowed) return perSource;
  return consumeRateLimit(service, `account-deletion-status:req:${requestId}`, 30, 10 * 60);
}

export function consumeContactMutation(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `contact-mutation:${userId}`, 60, 60 * 60);
}

export function consumeConversationCreate(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `conversation-create:${userId}`, 30, 60 * 60);
}

export function consumeManagedReservation(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `managed-reservation:${userId}`, 120, 60 * 60);
}

export function consumeAppSurface(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `app-surface:${userId}`, 120, 60 * 60);
}

/** Agent-home 2.5 keeps polling reads, owner mutations and Mac catalog heartbeats in
 * separate owner-scoped buckets so progress polling cannot starve a Move or catalog refresh. */
export function consumeAgentHomeAuthority(
  service: SupabaseClient,
  ownerPrincipal: string,
  kind: "read" | "mutation" | "catalog",
) {
  const limits = {
    // The phone's active Move sheet polls at 1 Hz. Leave a full second client
    // worth of headroom without coupling read availability to mutations.
    read: { count: 7_200, seconds: 60 * 60 },
    mutation: { count: 60, seconds: 60 * 60 },
    // The frozen contract is per-agent/per-Mac, not one catalog per device.
    // Six agent catalogs refreshing at 1 Hz consume 21,600 writes/hour.
    catalog: { count: 24_000, seconds: 60 * 60 },
  } as const;
  const limit = limits[kind];
  return consumeRateLimit(service, `agent-home-${kind}:${ownerPrincipal}`, limit.count, limit.seconds);
}

/**
 * The subscription edge. The SQL per-token counter bounds one turn grant; this bounds the account,
 * so a leaked or replayed token cannot turn the edge into an unbounded provider-call proxy. One
 * owner's agents share it; a normal turn spends a handful of calls.
 */
export function consumeProviderConnectionEdge(service: SupabaseClient, ownerPrincipal: string) {
  return consumeRateLimit(service, `provider-connection-edge:${ownerPrincipal}`, 1_200, 60 * 60);
}

/** Manifest reads keep their own bucket so a client polling them cannot starve catalog, status or launch. */
export function consumeAppManifest(service: SupabaseClient, userId: string) {
  return consumeRateLimit(service, `app-manifest:${userId}`, 120, 60 * 60);
}

export function consumeSpecialistMessage(service: SupabaseClient, specialist: string) {
  return consumeRateLimit(service, `platform-message:${specialist}`, 120, 60);
}

/** Launch issuance: per member per app, and per member across apps. */
export async function consumeAppLaunchIssue(service: SupabaseClient, userId: string, appId: string) {
  const perApp = await consumeRateLimit(service, `app-launch-issue:${userId}:${appId}`, 30, 10 * 60);
  if (!perApp.allowed) return perApp;
  return consumeRateLimit(service, `app-launch-issue:${userId}`, 60, 10 * 60);
}

/**
 * Launch redemption. A presentation draws on the general per-credential and
 * per-app budgets unless the database says the code is pending its signature
 * (`pendingRetry`). Pending traffic then draws on three ceilings of its own:
 * a small per-code budget, a credential-wide pending aggregate (so a slow
 * signer cannot exhaust the credential's general allowance, yet many distinct
 * pending codes are still bounded), and the same per-app budget as every
 * other presentation. Invalid, expired, foreign, malformed, and consumed codes
 * are never pending and always draw on the general budgets.
 */
export async function consumeAppLaunchRedeem(
  service: SupabaseClient,
  credentialId: string,
  appId: string,
  pendingRetry: { codeHash: string } | null = null,
) {
  if (pendingRetry) {
    const perCode = await consumeRateLimit(service, `app-launch-redeem-retry:${credentialId}:${pendingRetry.codeHash}`, 6, 120);
    if (!perCode.allowed) return perCode;
    const pendingAggregate = await consumeRateLimit(service, `app-launch-redeem-pending:${credentialId}`, 120, 60);
    if (!pendingAggregate.allowed) return pendingAggregate;
    return consumeRateLimit(service, `app-launch-redeem-app:${appId}`, 600, 60);
  }
  const perCredential = await consumeRateLimit(service, `app-launch-redeem:${credentialId}`, 120, 60);
  if (!perCredential.allowed) return perCredential;
  return consumeRateLimit(service, `app-launch-redeem-app:${appId}`, 600, 60);
}
