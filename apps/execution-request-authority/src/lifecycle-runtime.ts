export type LifecycleQueueAuthority = {
  signNextEnvelope(): Promise<unknown | null>;
};

export type LifecycleLoopControl = {
  isStopping(): boolean;
  idle(milliseconds: number): Promise<void>;
  beginCycle?(): void;
  now?(): number;
  report?(
    event: "envelope_quarantined" | "transient_failure",
    metadata?: { errorCode?: string; outboxId?: string },
  ): void;
};

export type LifecycleLoopResult =
  | { status: "stopped" }
  | { status: "failed"; errorCode: string };

const safeAuthorityErrorCodes = new Set([
  "app_lifecycle_delivery_profile_missing",
  "app_lifecycle_envelope_not_signable",
  "app_lifecycle_payload_mismatch",
  "app_lifecycle_payload_too_large",
  "app_lifecycle_signature_conflict",
  "invalid_app_lifecycle_outbox_payload",
  "invalid_signing_key",
  "invalid_lifecycle_signing_key_id",
  "invalid_lifecycle_database_url",
  "lifecycle_authority_role_not_assumed",
  "lifecycle_payload_schema_invalid",
  "lifecycle_signature_self_check_failed",
  "lifecycle_signing_authority_mismatch",
  "unsupported_lifecycle_wire_profile",
  "unknown_app_lifecycle_signing_key",
  // Launch authority (atum.app-launch/1); same runtime, separate authority.
  "app_launch_envelope_not_signable",
  "app_launch_payload_mismatch",
  "invalid_app_launch_signature",
  "unknown_app_launch_signing_key",
  "invalid_launch_signing_key_id",
  "invalid_launch_database_url",
  "launch_authority_role_not_assumed",
  "launch_payload_schema_invalid",
  "launch_signature_self_check_failed",
  "launch_signing_authority_mismatch",
]);
const retryableSqlStates = new Set(["40001", "40P01"]);
const retryableNetworkCodes = new Set([
  "CONNECT_TIMEOUT",
  "CONNECTION_CLOSED",
  "CONNECTION_DESTROYED",
  "CONNECTION_ENDED",
  "EAI_AGAIN",
  "ECONNREFUSED",
  "ECONNRESET",
  "EHOSTUNREACH",
  "ENETUNREACH",
  "ENOTFOUND",
  "EPIPE",
  "ETIMEDOUT",
]);
const sqlStatePattern = /^[0-9A-Z]{5}$/;
const maxConsecutiveTransientFailures = 3;
const healthyPollsToResetTransientWindow = 3;
const minimumTransientWindowMilliseconds = 30_000;
const transientWindowPollMultiplier = 30;
const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function errorCode(error: unknown): string | null {
  if (!error || typeof error !== "object" || !("code" in error)) return null;
  return String(error.code).toUpperCase();
}

export function isRetryableLifecycleWorkerError(error: unknown): boolean {
  const code = errorCode(error);
  return code !== null && (retryableSqlStates.has(code) || retryableNetworkCodes.has(code));
}

export function lifecycleWorkerErrorCode(error: unknown): string {
  if (error instanceof Error && safeAuthorityErrorCodes.has(error.message)) return error.message;
  if (error && typeof error === "object" && "name" in error && error.name === "ZodError") {
    return "lifecycle_payload_schema_invalid";
  }
  const code = errorCode(error);
  if (code && retryableNetworkCodes.has(code)) return "database_connection_failed";
  if (code && sqlStatePattern.test(code)) return `database_${code}`;
  return "signing_failed";
}

function quarantinedOutboxId(result: unknown): string | null {
  if (!result || typeof result !== "object" || !("quarantined" in result) || result.quarantined !== true) return null;
  // Lifecycle rows are addressed by outbox id, launch rows by launch id.
  for (const field of ["outbox_id", "launch_id"] as const) {
    if (field in result) {
      const value = (result as Record<string, unknown>)[field];
      if (typeof value === "string" && uuidPattern.test(value)) return value;
    }
  }
  return null;
}

export async function runLifecycleWorker(
  authority: LifecycleQueueAuthority,
  pollMilliseconds: number,
  control: LifecycleLoopControl,
): Promise<LifecycleLoopResult> {
  let consecutiveTransientFailures = 0;
  let consecutiveHealthyPolls = 0;
  let transientWindowStartedAt: number | null = null;
  const transientWindowMilliseconds = Math.max(
    minimumTransientWindowMilliseconds,
    pollMilliseconds * transientWindowPollMultiplier,
  );
  const now = control.now ?? Date.now;
  while (!control.isStopping()) {
    control.beginCycle?.();
    try {
      const result = await authority.signNextEnvelope();
      consecutiveTransientFailures = 0;
      consecutiveHealthyPolls += 1;
      if (consecutiveHealthyPolls >= healthyPollsToResetTransientWindow) {
        transientWindowStartedAt = null;
      }
      const outboxId = quarantinedOutboxId(result);
      if (outboxId) control.report?.("envelope_quarantined", { outboxId });
      if (result) continue;
    } catch (error) {
      consecutiveHealthyPolls = 0;
      const observedAt = now();
      transientWindowStartedAt ??= observedAt;
      const withinTransientWindow = observedAt - transientWindowStartedAt < transientWindowMilliseconds;
      if (isRetryableLifecycleWorkerError(error) && withinTransientWindow
        && consecutiveTransientFailures < maxConsecutiveTransientFailures) {
        consecutiveTransientFailures += 1;
        control.report?.("transient_failure", { errorCode: lifecycleWorkerErrorCode(error) });
        if (control.isStopping()) break;
        await control.idle(pollMilliseconds);
        continue;
      }
      return { status: "failed", errorCode: lifecycleWorkerErrorCode(error) };
    }
    if (control.isStopping()) break;
    await control.idle(pollMilliseconds);
  }
  return { status: "stopped" };
}
