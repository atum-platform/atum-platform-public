import "server-only";

import type { SupabaseClient, User } from "@supabase/supabase-js";
import type { AccountMembershipError } from "./identity-ensure-errors";
import { identifierFingerprint } from "./identifier-fingerprint";
import { normalizeAuthPhoneIdentifier } from "./phone";

const FINGERPRINT_VERSION = 1;

export type AccountMembership = {
  membership_id: string;
  membership_status: "active" | "suspended" | "deleted";
  has_verified_email: boolean;
  has_verified_phone: boolean;
};

export type { AccountMembershipError } from "./identity-ensure-errors";

type MembershipIdentifiers = {
  email?: string | null | undefined;
  email_confirmed_at?: string | null | undefined;
  phone?: string | null | undefined;
  phone_confirmed_at?: string | null | undefined;
};

type MembershipFingerprintResult =
  | {
      emailFingerprint: string | null;
      phoneFingerprint: string | null;
      fingerprintVersion: number;
    }
  | { error: "identifier_invalid" | "identifier_unverified" | "membership_configuration_missing" };

export function accountMembershipEnabled(environment: Readonly<Record<string, string | undefined>> = process.env) {
  return environment.ATUM_ACCOUNT_MEMBERSHIP_ENABLED === "true";
}

export function membershipFingerprints(
  user: MembershipIdentifiers,
  rawKey = process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY,
): MembershipFingerprintResult {
  if (!identifierFingerprint("email", "configuration-check", rawKey))
    return { error: "membership_configuration_missing" as const };

  const emailVerified = Boolean(user.email && user.email_confirmed_at);
  const phoneVerified = Boolean(user.phone && user.phone_confirmed_at);
  if (!emailVerified && !phoneVerified) return { error: "identifier_unverified" as const };

  const email = emailVerified ? user.email!.trim().normalize("NFKC").toLowerCase() : null;
  const phone = phoneVerified ? normalizeAuthPhoneIdentifier(user.phone!) : null;
  if ((emailVerified && !email) || (phoneVerified && !phone)) {
    return { error: "identifier_invalid" as const };
  }

  return {
    emailFingerprint: email ? identifierFingerprint("email", email, rawKey) : null,
    phoneFingerprint: phone ? identifierFingerprint("phone", phone, rawKey) : null,
    fingerprintVersion: FINGERPRINT_VERSION,
  };
}

function membershipError(message: string | undefined): AccountMembershipError {
  if (message?.includes("account_membership_identifier_conflict")) return "identifier_conflict";
  if (message?.includes("account_membership_identifier_unverified")) return "identifier_unverified";
  if (message?.includes("account_membership_suspended")) return "membership_suspended";
  if (message?.includes("account_membership_deleted")) return "membership_deleted";
  return "membership_sync_failed";
}

export function membershipErrorStatus(error: AccountMembershipError) {
  if (error === "identifier_conflict") return 409;
  if (error === "identifier_invalid") return 422;
  if (error === "identifier_unverified" || error === "membership_deleted" || error === "membership_suspended") return 403;
  return 503;
}

export async function ensureAccountMembership(
  user: Pick<User, "id" | "email" | "email_confirmed_at" | "phone" | "phone_confirmed_at">,
  service: SupabaseClient,
  rawKey = process.env.ATUM_IDENTIFIER_FINGERPRINT_KEY,
): Promise<{ membership: AccountMembership } | { error: AccountMembershipError }> {
  const fingerprints = membershipFingerprints(user, rawKey);
  if ("error" in fingerprints) return fingerprints;

  const { data, error } = await service.schema("atum").rpc("ensure_account_membership", {
    target_user_id: user.id,
    target_email_fingerprint: fingerprints.emailFingerprint,
    target_phone_fingerprint: fingerprints.phoneFingerprint,
    target_fingerprint_version: fingerprints.fingerprintVersion,
  }).single();
  if (error) return { error: membershipError(error.message) };

  const membership = data as AccountMembership | null;
  if (!membership || membership.membership_status !== "active"
    || typeof membership.membership_id !== "string"
    || typeof membership.has_verified_email !== "boolean"
    || typeof membership.has_verified_phone !== "boolean") {
    return { error: "membership_sync_failed" };
  }
  return { membership };
}
