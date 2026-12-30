import "server-only";

import type { SupabaseClient } from "@supabase/supabase-js";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/iu;

export type AppLinkBrowserStep = "idle" | "in_progress" | "incomplete";
export type AppLinkAttemptStateResult =
  | { browserStep: AppLinkBrowserStep }
  | { error: "membership_inactive" | "attempt_state_unavailable" };

export type AppLinkExpiryMetrics = {
  expired_total: number;
  ticket_unopened_desktop: number;
  ticket_unopened_browser: number;
  browser_incomplete_desktop: number;
  browser_incomplete_browser: number;
  oldest_age_seconds: number;
};

function record(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? value as Record<string, unknown>
    : null;
}

function membershipError(error: { message?: string } | null) {
  return error?.message?.includes("account_membership_inactive")
    ? "membership_inactive" as const
    : "attempt_state_unavailable" as const;
}

export async function readAppLinkAttemptState(
  userId: string,
  service: SupabaseClient,
  appId: string,
): Promise<AppLinkAttemptStateResult> {
  if (!UUID_PATTERN.test(userId) || !UUID_PATTERN.test(appId)) {
    return { error: "attempt_state_unavailable" };
  }
  try {
    const { data, error } = await service.schema("atum").rpc("app_link_initiation_status", {
      target_user_id: userId,
      target_app_id: appId,
    });
    if (error) return { error: membershipError(error) };
    const body = record(data);
    if (body?.browser_step === "idle" || body?.browser_step === "in_progress"
      || body?.browser_step === "incomplete") {
      return { browserStep: body.browser_step };
    }
  } catch {
    // The caller keeps transport/configuration failure distinct from absence.
  }
  return { error: "attempt_state_unavailable" };
}

export async function expireAppLinkInitiations(
  service: SupabaseClient,
  boundedLimit = 200,
): Promise<AppLinkExpiryMetrics> {
  const { data, error } = await service.schema("atum").rpc("expire_app_link_initiations_v2", {
    bounded_limit: boundedLimit,
  });
  if (error) throw new Error("app_link_initiation_expiry_unavailable");
  const body = record(data);
  const keys = [
    "expired_total",
    "ticket_unopened_desktop",
    "ticket_unopened_browser",
    "browser_incomplete_desktop",
    "browser_incomplete_browser",
    "oldest_age_seconds",
  ] as const;
  if (!body || keys.some((key) => !Number.isInteger(body[key]) || Number(body[key]) < 0)) {
    throw new Error("app_link_initiation_expiry_invalid_response");
  }
  return Object.fromEntries(keys.map((key) => [key, Number(body[key])])) as AppLinkExpiryMetrics;
}
