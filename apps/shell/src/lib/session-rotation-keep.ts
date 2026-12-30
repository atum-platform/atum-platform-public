import type { UnavailableReason } from "./matrix-503-log.ts";

// A routine rotation is MAS `personal-sessions/{id}/regenerate`: the session ID
// is unchanged and only its access token is replaced. An unreturned token never
// leaves Shell memory, so a rotation that does not finish neither leaks nor
// replaces the session. Like an OAuth refresh failure, the current session stays
// the executor's session and the next cycle rotates again before it expires.
// Only create can produce a new session, so only create revokes on failure.

const UUID = /^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/u;

/** Why a session create/rotate did not finish. Closed vocabulary; never a provider body or identifier. */
export type SessionOutcomeCode =
  | `provider_${UnavailableReason}` | "provider_response_invalid" | "authority_changed"
  | "commit_refused" | "response_invalid";

export type SessionRotationSurface = "company-ai" | "company-channel-manager" | "company-project-reader";

/** `[company-ai] session_rotation_kept code=provider_mas_unavailable retain=retained operation=<uuid>` */
export function sessionRotationKeptLine(surface: SessionRotationSurface, code: SessionOutcomeCode,
  retain: "retained" | "retain_failed", operationId: string): string {
  return `[${surface}] session_rotation_kept code=${code} retain=${retain}`
    + ` operation=${UUID.test(operationId) ? operationId : "invalid"}`;
}

export const isRetained = (value: unknown): boolean =>
  value !== null && typeof value === "object" && !Array.isArray(value)
    && (value as { retained?: unknown }).retained === true;

/** Close the unfinished rotate in SQL, keeping the current session, then report one closed line. */
export async function keepSessionAfterRotation(surface: SessionRotationSurface, code: SessionOutcomeCode,
  operationId: string, retain: () => Promise<unknown>,
  report: (line: string) => void = line => console.warn(line)): Promise<void> {
  let outcome: "retained" | "retain_failed" = "retain_failed";
  // On failure the operation stays pending; the next cycle's stale takeover closes it.
  try { if (isRetained(await retain())) outcome = "retained"; } catch { /* reported below */ }
  try { report(sessionRotationKeptLine(surface, code, outcome, operationId)); } catch { /* never changes the outcome */ }
}
