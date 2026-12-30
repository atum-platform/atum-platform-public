import "server-only";
import { z } from "zod";
import { ATUM_PROTOCOL_VERSION } from "@atum/protocol/adapter";
import {
  appOnboardingFirstValueContent,
  AppOnboardingFirstValueEventContentSchema,
} from "@atum/protocol/app-onboarding";
import { providerEndpoint, providerFetch } from "./provider-http";
import { getSpecialistServiceConfig } from "./specialists/server";
import type { Rpc } from "./matrix-authority";
import { HttpBodyTooLargeError, readBoundedText } from "./http-body.ts";

export const FIRST_VALUE_PROFILES = ["teaser_v1", "welcome_v1"] as const;
export type FirstValueProfile = (typeof FIRST_VALUE_PROFILES)[number];

const EXPECTED_FIRST_VALUE_PROFILE: Readonly<Record<"moon" | "andy", FirstValueProfile>> = Object.freeze({
  moon: "teaser_v1",
  andy: "welcome_v1",
});

const leaseSchema = z.object({
  delivery_id: z.string().uuid(), lease_token: z.string().uuid(),
  app_slug: z.enum(["moon", "andy"]), app_version_id: z.string().uuid(),
  pairwise_subject: z.string().regex(/^ps_[A-Za-z0-9_-]{43}$/u),
  room_id: z.string(), bot_user_id: z.string(), person_user_id: z.string(),
  content: z.unknown(),
  first_value_profile: z.unknown().optional(),
}).passthrough();

type FirstValueLease = z.infer<typeof leaseSchema>;
type LeaseIdentity = Pick<FirstValueLease, "delivery_id" | "lease_token">;

export interface FirstValueOptions {
  rpc: Rpc;
  resolve?: typeof getSpecialistServiceConfig;
  fetchPlan?: typeof providerFetch | undefined;
}

/**
 * Resolve the separate `first_value_profile` projected on the internal SQL lease.
 * The lease envelope's existing `profile` key (`atum.app-onboarding-first-value/1`)
 * is never reused here. When `first_value_profile` is absent (pre-0650 SQL or after
 * rollback), derive the frozen v1.2 mapping; when present (including null, non-string,
 * unknown string, or wrong profile for the slug), require exact agreement.
 */
export function resolveFirstValueProfile(
  appSlug: "moon" | "andy",
  rawProfile: unknown,
): { ok: true; profile: FirstValueProfile } | { ok: false; error: "profile_mismatch" } {
  const expected = EXPECTED_FIRST_VALUE_PROFILE[appSlug];
  if (rawProfile === undefined) {
    return { ok: true, profile: expected };
  }
  if (typeof rawProfile === "string" && rawProfile === expected) {
    return { ok: true, profile: expected };
  }
  return { ok: false, error: "profile_mismatch" };
}

export function isProfileMismatchError(error: unknown): boolean {
  const message = error instanceof Error ? error.message
    : typeof error === "object" && error !== null && "message" in error
      && typeof (error as { message: unknown }).message === "string"
      ? (error as { message: string }).message
      : null;
  return message === "profile_mismatch" || message === "app_onboarding_first_value_profile_mismatch";
}

async function settleFirstValueFailure(
  rpc: Rpc,
  lease: LeaseIdentity,
  failureErrorCode: "provider_plan_unavailable" | "profile_mismatch",
): Promise<void> {
  await rpc("settle_app_onboarding_first_value_delivery", {
    target_delivery_id: lease.delivery_id,
    target_lease_token: lease.lease_token,
    delivered: false,
    response_event_id: null,
    response_marker: null,
    response_digest: null,
    failure_error_code: failureErrorCode,
    retry_after_seconds: 30,
  });
}

async function boundedText(response: Response, maximumBytes = 128 * 1024): Promise<string> {
  try {
    return await readBoundedText(response, maximumBytes, {
      checkContentLength: "numeric",
      fatalUtf8: true,
    });
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) throw new Error("first_value_receipt_too_large");
    throw error;
  }
}


/** The authenticated host claims; providers only compute deterministic content.
 * Freeze the exact content before handing publication to the existing bot host. */
export async function prepareAppOnboardingFirstValue(
  common: Record<string, unknown>, options: FirstValueOptions,
) {
  const raw = await options.rpc("app_bot_onboarding_first_value", { ...common, p_operation: "claim" });
  if (raw === null) return null;
  const lease = leaseSchema.parse(raw);
  const profileResult = resolveFirstValueProfile(lease.app_slug, lease.first_value_profile);
  if (!profileResult.ok) {
    await settleFirstValueFailure(options.rpc, lease, profileResult.error);
    return null;
  }
  // Check policy before parsing persisted content so a bad projection always settles.
  if (lease.content === null) {
    let content: z.infer<typeof AppOnboardingFirstValueEventContentSchema>;
    try {
      const config = await (options.resolve ?? getSpecialistServiceConfig)(lease.app_slug, undefined, lease.app_version_id);
      if (!config || config.kind !== "remote") throw new Error("provider_unavailable");
      const endpoint = providerEndpoint(config.baseUrl, "/api/atum/onboarding/first-value");
      endpoint.searchParams.set("user_id", lease.pairwise_subject);
      const response = await (options.fetchPlan ?? providerFetch)(endpoint, {
        method: "GET", headers: { authorization: `Bearer ${config.token}`, "atum-protocol-version": ATUM_PROTOCOL_VERSION },
        signal: AbortSignal.timeout(8_000),
      });
      if (!response.ok) { await response.body?.cancel(); throw new Error("provider_unavailable"); }
      content = appOnboardingFirstValueContent(
        lease.app_slug,
        lease.delivery_id,
        JSON.parse(await boundedText(response)),
      );
    } catch {
      await settleFirstValueFailure(options.rpc, lease, "provider_plan_unavailable");
      return null;
    }
    try {
      await options.rpc("prepare_app_onboarding_first_value_delivery", {
        target_delivery_id: lease.delivery_id, target_lease_token: lease.lease_token, event_content: content,
      });
    } catch (error) {
      await settleFirstValueFailure(
        options.rpc,
        lease,
        isProfileMismatchError(error) ? "profile_mismatch" : "provider_plan_unavailable",
      );
      return null;
    }
  } else if (AppOnboardingFirstValueEventContentSchema.parse(lease.content)["com.atum.app_onboarding"].app_slug !== lease.app_slug) {
    await settleFirstValueFailure(options.rpc, lease, "profile_mismatch");
    return null;
  }
  // Provider latency cannot preserve stale host/link authority.
  return authorizeAppOnboardingFirstValue(options.rpc, common, lease);
}

// Both the initial claim and the host pre-send check must keep the private
// SQL projection out of the frozen v1.2 host.work response.
export async function authorizeAppOnboardingFirstValue(
  rpc: Rpc, common: Record<string, unknown>, lease: LeaseIdentity & { app_slug: string },
) {
  let authorized;
  try {
    authorized = await rpc("app_bot_onboarding_first_value", { ...common, p_operation: "authorize",
      p_delivery: lease.delivery_id, p_lease: lease.lease_token });
  } catch (error) {
    if (!isProfileMismatchError(error)) throw error;
    await settleFirstValueFailure(rpc, lease, "profile_mismatch");
    return null;
  }
  if (authorized === null) return null;
  const { first_value_profile, ...work } = authorized;
  const slug = leaseSchema.shape.app_slug.parse(work.app_slug);
  if (slug !== lease.app_slug || !resolveFirstValueProfile(slug, first_value_profile).ok
    || AppOnboardingFirstValueEventContentSchema.parse(work.content)["com.atum.app_onboarding"].app_slug !== slug) {
    await settleFirstValueFailure(rpc, lease, "profile_mismatch");
    return null;
  }
  return work;
}

// Matrix onboarding uses the same request-scoped lifecycle sweep as link withdrawal.
export { lifecycleDeliveryAfterResponse as appOnboardingDeliveryAfterResponse } from "./lifecycle-delivery";
