import { UUID_V18_RE as UUID_PATTERN, isPlainObject } from "../http-guards";

const CSRF_PATTERN = /^[A-Za-z0-9_-]{43}$/u;

export const CLAIM_RESUME_STORAGE_KEY = "atum.claim.resume.v1";

export type ClaimResume = {
  claim_id: string;
  app_display_name: string;
  expires_at: string;
  csrf: string;
  saved_at_ms: number;
  redeemed_at_ms: number | null;
};

const RESUME_MAX_AGE_MS = 16 * 60_000;

function parseClaimResumeValue(value: unknown): ClaimResume | null {
  if (!isPlainObject(value)) return null;
  const keys = Object.keys(value);
  if (
    keys.length !== 6
    || !keys.every((key) => [
      "claim_id", "app_display_name", "expires_at", "csrf", "saved_at_ms", "redeemed_at_ms",
    ].includes(key))
  ) return null;
  const claimId = value.claim_id;
  const appDisplayName = value.app_display_name;
  const expiresAt = value.expires_at;
  const csrf = value.csrf;
  const savedAtMs = value.saved_at_ms;
  const redeemedAtMs = value.redeemed_at_ms;
  if (typeof claimId !== "string" || !UUID_PATTERN.test(claimId)) return null;
  if (typeof appDisplayName !== "string" || appDisplayName.length < 1 || appDisplayName.length > 200) return null;
  if (typeof expiresAt !== "string") return null;
  const expiry = Date.parse(expiresAt);
  if (!Number.isFinite(expiry)) return null;
  if (typeof csrf !== "string" || !CSRF_PATTERN.test(csrf)) return null;
  if (!Number.isSafeInteger(savedAtMs) || (savedAtMs as number) < 0) return null;
  if (redeemedAtMs !== null && (!Number.isSafeInteger(redeemedAtMs) || (redeemedAtMs as number) < 0)) return null;
  return {
    claim_id: claimId,
    app_display_name: appDisplayName,
    expires_at: expiresAt,
    csrf,
    saved_at_ms: savedAtMs as number,
    redeemed_at_ms: redeemedAtMs as number | null,
  };
}

export function claimResumeFromInspection(
  value: { claim_id?: unknown; app_display_name?: unknown; expires_at?: unknown; csrf?: unknown },
  savedAtMs = Date.now(),
) {
  return parseClaimResumeValue({ ...value, saved_at_ms: savedAtMs, redeemed_at_ms: null });
}

export function parseClaimResume(raw: string | null, now = Date.now()): ClaimResume | null {
  if (!raw) return null;
  try {
    const resume = parseClaimResumeValue(JSON.parse(raw));
    if (!resume) return null;
    // Claim expiry is server authority. A client/server wall-clock difference
    // must never reject a freshly inspected claim, so this local cleanup bound
    // uses only elapsed time measured by the same browser clock.
    if (now - resume.saved_at_ms > RESUME_MAX_AGE_MS) return null;
    return resume;
  } catch {
    return null;
  }
}

export function saveClaimResume(storage: Storage, resume: ClaimResume) {
  try {
    storage.setItem(CLAIM_RESUME_STORAGE_KEY, JSON.stringify(resume));
    return true;
  } catch {
    return false;
  }
}

export function loadClaimResume(storage: Storage, now = Date.now()) {
  let raw: string | null;
  try {
    raw = storage.getItem(CLAIM_RESUME_STORAGE_KEY);
  } catch {
    return null;
  }
  const resume = parseClaimResume(raw, now);
  if (!resume) clearClaimResume(storage);
  return resume;
}

export function clearClaimResume(storage: Storage) {
  try {
    storage.removeItem(CLAIM_RESUME_STORAGE_KEY);
  } catch {
    // A blocked storage backend is equivalent to there being no resumable state.
  }
}

/**
 * Record only the browser UX fact that this tab received a successful redeem
 * response. This marker grants no completion or app authority; it prevents an
 * expired return cookie from making an already-redeemed claim look pending.
 */
export function markClaimResumeRedeemed(storage: Storage, claimId: string, redeemedAtMs = Date.now()) {
  const resume = loadClaimResume(storage, redeemedAtMs);
  if (!resume || resume.claim_id !== claimId) return false;
  return saveClaimResume(storage, {
    ...resume,
    saved_at_ms: redeemedAtMs,
    redeemed_at_ms: redeemedAtMs,
  });
}

export type ClaimCompletion = {
  claim_id: string;
  status: "redeemed";
  return_uri: string;
  auto: boolean;
};

export function parseClaimCompletion(value: unknown): ClaimCompletion | null {
  if (!isPlainObject(value)) return null;
  const keys = Object.keys(value);
  if (keys.length !== 4 || !keys.every((key) => ["claim_id", "status", "return_uri", "auto"].includes(key))) {
    return null;
  }
  if (typeof value.claim_id !== "string" || !UUID_PATTERN.test(value.claim_id)) return null;
  if (value.status !== "redeemed" || typeof value.auto !== "boolean" || typeof value.return_uri !== "string") {
    return null;
  }
  try {
    const url = new URL(value.return_uri);
    if (
      url.protocol !== "https:"
      || url.username
      || url.password
      || url.hash
      || url.toString() !== value.return_uri
    ) return null;
  } catch {
    return null;
  }
  return {
    claim_id: value.claim_id,
    status: "redeemed",
    return_uri: value.return_uri,
    auto: value.auto,
  };
}

/** Replace prevents the bounded automatic hop from becoming a back-button trap. */
export function navigateToClaimReturn(location: Pick<Location, "replace">, returnUri: string) {
  location.replace(returnUri);
}

/** A full navigation lets middleware observe the server-cleared auth session. */
export function navigateToClaimLogin(location: Pick<Location, "assign">) {
  location.assign("/login?next=%2Flink%2Fclaim");
}
