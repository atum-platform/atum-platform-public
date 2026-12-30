export type AccountMembershipError =
  | "identifier_conflict"
  | "identifier_invalid"
  | "identifier_unverified"
  | "membership_configuration_missing"
  | "membership_deleted"
  | "membership_suspended"
  | "membership_sync_failed";

export type IdentityEnsureError = AccountMembershipError | "unauthorized";

const KNOWN_ERRORS = new Set<IdentityEnsureError>([
  "identifier_conflict",
  "identifier_invalid",
  "identifier_unverified",
  "membership_configuration_missing",
  "membership_deleted",
  "membership_suspended",
  "membership_sync_failed",
  "unauthorized",
]);

export function parseIdentityEnsureError(value: unknown): IdentityEnsureError {
  if (typeof value === "string" && KNOWN_ERRORS.has(value as IdentityEnsureError)) {
    return value as IdentityEnsureError;
  }
  return "membership_sync_failed";
}

export async function identityEnsureErrorFromResponse(response: Response): Promise<IdentityEnsureError> {
  try {
    const body = await response.json() as { error?: unknown };
    return parseIdentityEnsureError(body.error);
  } catch {
    return "membership_sync_failed";
  }
}

export type IdentityEnsureErrorCopy = {
  identifierConflict: string;
  identifierInvalid: string;
  identifierUnverified: string;
  membershipSuspended: string;
  membershipDeleted: string;
  membershipUnavailable: string;
  sessionExpired: string;
};

export function identityEnsureErrorMessage(error: IdentityEnsureError, copy: IdentityEnsureErrorCopy) {
  if (error === "identifier_conflict") return copy.identifierConflict;
  if (error === "identifier_invalid") return copy.identifierInvalid;
  if (error === "identifier_unverified") return copy.identifierUnverified;
  if (error === "membership_suspended") return copy.membershipSuspended;
  if (error === "membership_deleted") return copy.membershipDeleted;
  if (error === "unauthorized") return copy.sessionExpired;
  return copy.membershipUnavailable;
}
