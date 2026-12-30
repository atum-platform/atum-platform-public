import { AppBotError, botJson } from "./input";

const statuses: Record<string, number> = {
  app_bot_unauthenticated: 401, app_bot_unknown: 404, app_bot_invalid: 400,
  bot_disabled: 403, bot_api_sender_not_admitted: 403, bot_not_provisioned: 503, bot_account_locked: 403,
  lease_not_held: 409, lease_held_elsewhere: 409, device_generation_changed: 412,
  device_keys_conflict: 409, session_reconciling: 503, session_pending: 503,
  session_fence_conflict: 409, turn_conflict: 409, turn_in_progress: 409,
  turn_not_attemptable: 409, turn_reconciling: 409, attempt_limit: 409,
  publication_invalid: 400, turn_not_publishable: 409, disclosure_version_stale: 409,
  app_bot_start_request_conflict: 409, matrix_denied: 403, rate_limited: 429,
};
export function botRpcError(error: { message?: string | null; code?: string | null }): AppBotError {
  const name = error.message ?? "";
  const status = statuses[name] ?? 503;
  const code = name === "app_bot_unauthenticated" ? "unauthenticated"
    : name === "app_bot_unknown" ? "unknown_bot" : name === "app_bot_invalid" ? "invalid_request"
    : name === "session_pending" ? "session_reconciling" : statuses[name] ? name : "unavailable";
  return new AppBotError(status, code, ["session_pending", "session_reconciling"].includes(name) ? 30000
    : name === "lease_held_elsewhere" ? 30000 : name === "rate_limited" ? 60000 : undefined);
}
export function botFailure(error: unknown): Response {
  const failure = error instanceof AppBotError ? error : new AppBotError(503, "unavailable");
  const response = botJson({ error: failure.code,
    ...(failure.retryAfterMs === undefined ? {} : { retry_after_ms: failure.retryAfterMs }) }, failure.status);
  if (failure.retryAfterMs !== undefined) response.headers.set("Retry-After", String(Math.ceil(failure.retryAfterMs / 1000)));
  return response;
}
