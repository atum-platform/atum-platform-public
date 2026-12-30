/**
 * Amazon SES bounce / complaint feedback, delivered by SNS to `POST /api/mail-feedback/ses`.
 *
 * SES itself suppresses (account-level suppression list, BOUNCE + COMPLAINT) and publishes the account's
 * reputation metrics; this is only the bridge that tells the 0408 outbox (migration 0410) which message
 * bounced or drew a complaint, idempotently, so an operator can account for every `sent` row.
 *
 * Privacy: the SES event carries the recipient address, bounce diagnostics and headers. None of it is
 * stored or logged. Only the message id, the closed kind and the provider's event time leave this module.
 * Callers log the closed `outcome` values below and nothing else.
 */
import {
  confirmationUrl, parseSnsEnvelope, topicRegion, verifySnsEnvelope,
  type FetchCertificate, type SnsEnvelope,
} from "./sns-message-verifier.ts";

export type FeedbackKind = "bounce_transient" | "bounce_permanent" | "complaint";

export interface FeedbackEvent {
  messageId: string;
  kind: FeedbackKind;
  /** The provider's event time, ISO-8601, or null. */
  at: string | null;
  /** The provider's send time (epoch ms), or null. Drives the "too young to be unmatched" decision. */
  sentAt: number | null;
}

/** Closed outcomes; the only values a caller may log. */
export type FeedbackOutcome =
  | "not_configured" | "bad_request" | "rejected" | "confirmed" | "confirm_failed" | "unsubscribed"
  | "recorded" | "duplicate" | "ignored" | "unmatched_retry" | "unmatched_dropped" | "store_unavailable";

export interface FeedbackResponse { status: number; body: Record<string, unknown>; outcome: FeedbackOutcome }

export type RecordFeedback = (event: FeedbackEvent) => Promise<"recorded" | "duplicate" | "unmatched">;

export interface FeedbackDeps {
  expectedTopicArn: string | undefined;
  record: RecordFeedback;
  fetchCertificate?: FetchCertificate;
  fetchImpl?: typeof fetch;
  now?: Date;
}

/** An unmatched id this young is most likely the race with `finish`: ask SNS to redeliver. */
export const UNMATCHED_RETRY_WINDOW_MS = 10 * 60 * 1000;
const MESSAGE_ID = /^[A-Za-z0-9._=+-]{1,128}$/u;

const reply = (status: number, outcome: FeedbackOutcome, body: Record<string, unknown> = {}): FeedbackResponse =>
  ({ status, outcome, body: { ...body } });

function isoOrNull(value: unknown): string | null {
  return typeof value === "string" && Number.isFinite(Date.parse(value)) ? new Date(value).toISOString() : null;
}

/**
 * Reads one SES event (the Notification's `Message`) into a feedback event, or null when it is not a
 * bounce/complaint this table records. SES publishes `eventType` for event destinations and
 * `notificationType` for identity notifications; both spellings are accepted.
 * https://docs.aws.amazon.com/ses/latest/dg/event-publishing-retrieving-sns-contents.html
 */
export function readSesEvent(message: string): FeedbackEvent | null {
  let value: unknown;
  try { value = JSON.parse(message); } catch { return null; }
  if (typeof value !== "object" || value === null) return null;
  const event = value as Record<string, unknown>;
  const type = event.eventType ?? event.notificationType;
  const mail = event.mail as Record<string, unknown> | undefined;
  const messageId = typeof mail?.messageId === "string" ? mail.messageId : "";
  if (!MESSAGE_ID.test(messageId)) return null;
  const sentAt = typeof mail?.timestamp === "string" && Number.isFinite(Date.parse(mail.timestamp)) ? Date.parse(mail.timestamp) : null;
  if (type === "Complaint") {
    const complaint = event.complaint as Record<string, unknown> | undefined;
    return { messageId, kind: "complaint", at: isoOrNull(complaint?.timestamp), sentAt };
  }
  if (type === "Bounce") {
    const bounce = event.bounce as Record<string, unknown> | undefined;
    // Transient = a soft bounce SES gave up on; Permanent and Undetermined are treated as permanent
    // (SES: remove the address). Suppressed / OnAccountSuppressionList arrive as Permanent.
    const kind: FeedbackKind = bounce?.bounceType === "Transient" ? "bounce_transient" : "bounce_permanent";
    return { messageId, kind, at: isoOrNull(bounce?.timestamp), sentAt };
  }
  return null;
}

export async function handleSesFeedback(raw: string, messageTypeHeader: string | null, deps: FeedbackDeps): Promise<FeedbackResponse> {
  if (!deps.expectedTopicArn || topicRegion(deps.expectedTopicArn) === null) return reply(503, "not_configured", { error: "unavailable" });
  const envelope: SnsEnvelope | null = parseSnsEnvelope(raw);
  if (envelope === null || messageTypeHeader !== envelope.Type) return reply(400, "bad_request", { error: "invalid" });
  const verified = await verifySnsEnvelope(envelope, {
    expectedTopicArn: deps.expectedTopicArn,
    ...(deps.fetchCertificate ? { fetchCertificate: deps.fetchCertificate } : {}),
    ...(deps.now ? { now: deps.now } : {}),
  });
  if (!verified) return reply(403, "rejected", { error: "forbidden" });

  if (envelope.Type === "SubscriptionConfirmation") {
    const url = confirmationUrl(envelope, deps.expectedTopicArn);
    if (url === null) return reply(403, "rejected", { error: "forbidden" });
    try {
      const response = await (deps.fetchImpl ?? fetch)(url, { method: "GET", redirect: "error", signal: AbortSignal.timeout(5_000) });
      // The body (the subscription ARN) is not needed and not read.
      return response.ok ? reply(200, "confirmed", { confirmed: true }) : reply(502, "confirm_failed", { error: "confirm_failed" });
    } catch {
      return reply(502, "confirm_failed", { error: "confirm_failed" });
    }
  }
  // An unsubscribe notice is acknowledged, never acted on: re-subscribing is an operator decision.
  if (envelope.Type === "UnsubscribeConfirmation") return reply(200, "unsubscribed");

  const event = readSesEvent(envelope.Message);
  if (event === null) return reply(200, "ignored", { ignored: true });
  let result: "recorded" | "duplicate" | "unmatched";
  try { result = await deps.record(event); } catch { return reply(503, "store_unavailable", { error: "unavailable" }); }
  if (result !== "unmatched") return reply(200, result, { result });
  const now = (deps.now ?? new Date()).getTime();
  const young = event.sentAt !== null && now - event.sentAt < UNMATCHED_RETRY_WINDOW_MS && event.sentAt <= now + 60_000;
  // 503 makes SNS retry per the subscription's delivery policy; once the message is old, no row will ever
  // match (a send whose outcome was lost has no id), so it is acknowledged instead of retried forever.
  return young ? reply(503, "unmatched_retry", { error: "not_recorded_yet" }) : reply(200, "unmatched_dropped", { result: "unmatched" });
}
