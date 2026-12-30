import "server-only";

import type { SupabaseClient, User } from "@supabase/supabase-js";

import {
  accountMembershipEnabled,
  ensureAccountMembership,
  membershipErrorStatus,
  type AccountMembershipError,
} from "@/lib/account-membership";
import { ensureIdentity } from "@/lib/identity";

import type { DesktopErrorCode } from "./desktop-http";

export function membershipDesktopErrorCode(error: AccountMembershipError): DesktopErrorCode {
  const status = membershipErrorStatus(error);
  if (status >= 500) return "auth_unavailable";
  if (error === "membership_suspended" || error === "membership_deleted") return "forbidden";
  if (error === "identifier_conflict" || error === "identifier_unverified" || error === "identifier_invalid") {
    return error;
  }
  return "invalid_request";
}

export async function bootstrapDesktopAccount(
  user: User,
  service: SupabaseClient,
  options: { ensureMembership: boolean },
): Promise<{ ok: true } | { ok: false; code: DesktopErrorCode }> {
  if (options.ensureMembership && accountMembershipEnabled()) {
    const membership = await ensureAccountMembership(user, service);
    if ("error" in membership) {
      return { ok: false, code: membershipDesktopErrorCode(membership.error) };
    }
  }

  const identity = await ensureIdentity(user, service);
  return "error" in identity
    ? { ok: false, code: "auth_unavailable" }
    : { ok: true };
}
