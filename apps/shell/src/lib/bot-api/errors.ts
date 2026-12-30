import { PRIVATE_NO_STORE_HEADERS } from "@/lib/http-guards";
import { redactBotApiPath } from "./auth";

export class BotApiHttpError extends Error {
  constructor(
    readonly status: number,
    readonly description: string,
    readonly retryAfter?: number,
    readonly currentRevision?: number,
    readonly currentBindingRevision?: number,
    readonly currentRevisionSource?: "set" | "dismiss",
  ) {
    super(description);
  }
}

/**
 * A structured error returned by a Bot API SQL function. Postgres rolls the
 * function's transaction back before PostgREST exposes one of these errors, so
 * callers may safely undo work staged before the RPC.
 *
 * Transport errors and response-schema failures deliberately remain plain
 * BotApiHttpError instances: either can happen after the database committed.
 */
export class BotApiRpcRefusalError extends BotApiHttpError {}

const PRIVATE_HEADERS = {
  ...PRIVATE_NO_STORE_HEADERS,
  "content-type": "application/json; charset=utf-8",
} as const;

export function botApiJson(result: unknown, status = 200): Response {
  return new Response(JSON.stringify({ ok: true, result }), { status, headers: PRIVATE_HEADERS });
}

function safeUnexpectedErrorMessage(error: unknown): string {
  if (!(error instanceof Error)) return "non-Error value thrown";
  return redactBotApiPath(error.message)
    .replace(/https?:\/\/[^\s]+/gu, (value) => {
      try {
        const url = new URL(value);
        return `${url.protocol}//${url.host}${url.pathname}`;
      } catch { return "[redacted-url]"; }
    })
    .replace(/\batum_[A-Za-z0-9]{12}_[A-Za-z0-9_-]{43}\b/gu, "[redacted-bot-token]")
    .replace(/\?[^\s]*/gu, "?[redacted]")
    .replace(/[\r\n\t]/gu, " ")
    .slice(0, 512);
}

function unexpectedErrorClass(error: unknown): string {
  const candidate = error instanceof Error ? error.constructor.name : typeof error;
  return /^[A-Za-z][A-Za-z0-9_.-]{0,63}$/u.test(candidate) ? candidate : "Error";
}

export function botApiFailure(error: unknown): Response {
  if (!(error instanceof BotApiHttpError)) {
    console.error("bot_api_unexpected_error", {
      error_class: unexpectedErrorClass(error),
      message: safeUnexpectedErrorMessage(error),
    });
  }
  const failure = error instanceof BotApiHttpError ? error : new BotApiHttpError(500, "Internal Server Error");
  const parameters: Record<string, number | string> = {};
  if (failure.retryAfter && failure.retryAfter > 0) parameters.retry_after = failure.retryAfter;
  if (failure.currentRevision !== undefined && Number.isInteger(failure.currentRevision) && failure.currentRevision >= 0) {
    parameters.current_revision = failure.currentRevision;
  }
  if (
    failure.currentBindingRevision !== undefined
    && Number.isInteger(failure.currentBindingRevision)
    && failure.currentBindingRevision >= 0
  ) {
    parameters.current_binding_revision = failure.currentBindingRevision;
  }
  if (failure.currentRevisionSource) parameters.current_revision_source = failure.currentRevisionSource;
  const body = {
    ok: false as const,
    error_code: failure.status,
    description: failure.description,
    ...(Object.keys(parameters).length > 0 ? { parameters } : {}),
  };
  return new Response(JSON.stringify(body), { status: failure.status, headers: PRIVATE_HEADERS });
}

export function mapRpcError(error: unknown): BotApiHttpError {
  const record = typeof error === "object" && error !== null ? error as Record<string, unknown> : {};
  const text = [record.code, record.message, record.details, record.hint]
    .filter((value): value is string => typeof value === "string")
    .join(" ");
  // The 0629 ingress refusals make the host delete a verified upload, so they are matched only as
  // the exact SQLSTATE and message PostgREST returns for their `raise ... using errcode='42501'`,
  // never as a substring of details or hint (Sol R1 finding 4). Any other shape stays an ambiguous 503.
  const ingressRefusal = record.code === "42501"
    && (record.message === "bot_disabled" || record.message === "bot_api_sender_not_admitted") ? record.message : undefined;
  const code = ingressRefusal ?? /\b(bot_api_(?:unauthorized|unknown_app|invalid|webhook_url_denied|access_revoked|id_exhausted|stale_epoch|lease_lost|idempotency_conflict|not_reservable|file_forbidden|file_expired|rate_limited|not_found|revision_conflict))\b/u.exec(text)?.[1];
  const retryCandidates = [record.retry_after, record.retryAfter];
  const embeddedRetry = /\bretry_after\D+([0-9]{1,5})\b/u.exec(text)?.[1];
  const retry = Number(retryCandidates.find((value) => value !== undefined) ?? embeddedRetry);
  const known: Record<string, [number, string]> = {
    bot_api_unauthorized: [401, "Unauthorized"],
    bot_api_unknown_app: [401, "Unauthorized"],
    bot_api_invalid: [400, "Bad Request: invalid parameters"],
    bot_api_webhook_url_denied: [400, "Bad Request: webhook URL is not an approved app origin"],
    bot_api_access_revoked: [403, "Forbidden: bot cannot access this chat"],
    // 0629 ingress refusals: definitive, so the host deletes a verified upload (never 503).
    bot_disabled: [403, "Forbidden: bot is not available"],
    bot_api_sender_not_admitted: [403, "Forbidden: sender is not admitted"],
    bot_api_id_exhausted: [503, "Service Unavailable: bot API unavailable"],
    bot_api_stale_epoch: [409, "Conflict: webhook configuration changed"],
    bot_api_lease_lost: [409, "Conflict: lease lost"],
    bot_api_idempotency_conflict: [409, "Conflict: idempotency key reused"],
    bot_api_not_reservable: [503, "Service Unavailable: bot API unavailable"],
    bot_api_file_forbidden: [400, "Bad Request: file is no longer available"],
    bot_api_file_expired: [400, "Bad Request: file is no longer available"],
    bot_api_rate_limited: [429, "Too Many Requests"],
    bot_api_not_found: [400, "Bad Request: chat not found"],
    bot_api_revision_conflict: [409, "Conflict: revision_mismatch"],
  };
  const mapped = code ? known[code] : undefined;
  return mapped
    ? new BotApiRpcRefusalError(mapped[0], mapped[1], mapped[0] === 429 && Number.isInteger(retry) && retry > 0 ? retry : undefined)
    : new BotApiHttpError(503, "Service Unavailable: bot API unavailable");
}
