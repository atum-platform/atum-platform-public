/**
 * Team Space invitation mail: configuration, message text (en/vi) and the SES v2 send.
 *
 * Reuses the Shell's existing hand-rolled SigV4 signer (`signedHeaders`, also used by the
 * private-CoS erasure worker) over SES's HTTPS API, so there is no new mail stack or dependency.
 * Nothing here logs: the message body carries a bearer join link, and the provider response is
 * reduced to a closed outcome before it leaves this module.
 */
import { signedHeaders, type AwsCredentials } from "./company-private-cos-erasure-worker.ts";

type Env = Record<string, string | undefined>;

export interface InviteMailConfiguration {
  /** SES `FromEmailAddress`, optionally `Name <address>`; must be a verified SES identity. */
  from: string;
  region: string;
  credentials: AwsCredentials;
  /**
   * REQUIRED. The set carries the bounce/complaint feedback destination, suppression and the per-set
   * sending switch. SES treats ConfigurationSetName as optional and no IAM condition key can require it
   * (SendEmail's resource types list the configuration set as optional), so the application is the
   * enforcement point: without a set the sender is simply not configured and nothing is claimed or sent.
   */
  configurationSet: string;
}

export interface InviteMessage {
  to: string;
  subject: string;
  text: string;
  html: string;
}

/** The only shapes the sender reports back to the database. */
export type SendOutcome =
  | { result: "sent"; messageId: string }
  | { result: "retry" }
  | { result: "rejected" }
  | { result: "unconfirmed" }
  /** The sealed values could not be opened (operator-side key/config problem). Nothing was sent. */
  | { result: "defer" };

const FROM = /^(?:[^\r\n<>"]{1,64} )?<?[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,253}\.[A-Za-z]{2,}>?$/u;
const REGION = /^[a-z]{2}(?:-[a-z]+)+-\d$/u;
const CONFIGURATION_SET = /^[A-Za-z0-9_-]{1,64}$/u;
const DEFAULT_REGION = "ap-southeast-1";

/**
 * Null when any required setting is missing or malformed: delivery is then simply not configured (fail
 * closed: the cron claims nothing, queued rows stay queued, readiness reports delivery unavailable).
 * That includes a missing or malformed configuration set.
 */
export function inviteMailConfiguration(env: Env = process.env): InviteMailConfiguration | null {
  const from = env.ATUM_COMPANY_INVITE_MAIL_FROM?.trim() ?? "";
  const region = env.ATUM_COMPANY_INVITE_MAIL_REGION?.trim() || DEFAULT_REGION;
  const accessKeyId = env.ATUM_COMPANY_INVITE_MAIL_ACCESS_KEY_ID?.trim() ?? "";
  const secretAccessKey = env.ATUM_COMPANY_INVITE_MAIL_SECRET_ACCESS_KEY?.trim() ?? "";
  const configurationSet = env.ATUM_COMPANY_INVITE_MAIL_CONFIGURATION_SET?.trim() ?? "";
  if (!FROM.test(from) || !REGION.test(region) || !accessKeyId || !secretAccessKey) return null;
  if (!CONFIGURATION_SET.test(configurationSet)) return null;
  return { from, region, credentials: { accessKeyId, secretAccessKey }, configurationSet };
}

const escapeHtml = (value: string) => value.replaceAll("&", "&amp;").replaceAll("<", "&lt;")
  .replaceAll(">", "&gt;").replaceAll('"', "&quot;").replaceAll("'", "&#39;");
/** Header-safe: no controls, no line breaks, bounded. */
const plain = (value: string) => value.replace(/[\u0000-\u001f\u007f\u2028\u2029]+/gu, " ").replace(/\s+/gu, " ").trim().slice(0, 120);

export interface InviteMailInput {
  /** `contact`: a person's "join Atum" invitation (0558); `companyName` then holds the inviter's @name. */
  kind: "invite" | "notice" | "contact";
  locale: "vi" | "en";
  companyName: string;
  /** Required for `invite`: the first-party `/j#<token>` link (token in the fragment, so it never reaches a server log). Never logged. */
  joinUrl: string | null;
  /** First-party download page, used by the token-free notice. */
  downloadUrl: string;
  /** Whole days the invite stays valid; null for a notice. */
  validDays: number | null;
}

const COPY = {
  en: {
    subject: (company: string) => `${company} invited you to join on Atum`,
    greeting: (company: string) => `You've been invited to join ${company} on Atum.`,
    invite: (url: string) => `Open Atum and sign in with this email address, or create an account with it. New to Atum? Start here:\n${url}`,
    notice: (url: string) => `Open Atum to accept the invitation. New to Atum? Get it here:\n${url}`,
    validity: (days: number) => `This invite is valid for ${days} ${days === 1 ? "day" : "days"}.`,
    ignore: "If you weren't expecting this, you can ignore this email.",
    contactSubject: (inviter: string) => `${inviter} invited you to Atum`,
    contactGreeting: (inviter: string) => `${inviter} wants to chat with you on Atum.`,
    contact: (url: string) => `Create your Atum account, then open this link to start chatting:\n${url}`,
  },
  vi: {
    subject: (company: string) => `${company} mời bạn tham gia trên Atum`,
    greeting: (company: string) => `Bạn được mời tham gia ${company} trên Atum.`,
    invite: (url: string) => `Mở Atum và đăng nhập bằng chính địa chỉ email này, hoặc tạo tài khoản bằng email này. Chưa có Atum? Bắt đầu tại đây:\n${url}`,
    notice: (url: string) => `Mở Atum để chấp nhận lời mời. Chưa có Atum? Tải tại đây:\n${url}`,
    validity: (days: number) => `Lời mời có hiệu lực trong ${days} ngày.`,
    ignore: "Nếu bạn không mong đợi email này, hãy bỏ qua nó.",
    contactSubject: (inviter: string) => `${inviter} mời bạn dùng Atum`,
    contactGreeting: (inviter: string) => `${inviter} muốn trò chuyện với bạn trên Atum.`,
    contact: (url: string) => `Tạo tài khoản Atum, rồi mở liên kết này để bắt đầu trò chuyện:\n${url}`,
  },
} as const;

export function buildInviteMail(input: InviteMailInput): Omit<InviteMessage, "to"> {
  const copy = COPY[input.locale];
  const contact = input.kind === "contact";
  const company = plain(input.companyName) || (contact ? (input.locale === "vi" ? "Một người bạn" : "A friend") : "Atum");
  const url = input.kind === "notice" ? input.downloadUrl : input.joinUrl;
  if (url === null) throw new Error("invite_mail_link_missing");
  const lines = [
    contact ? copy.contactGreeting(company) : copy.greeting(company),
    contact ? copy.contact(url) : input.kind === "invite" ? copy.invite(url) : copy.notice(url),
    ...(input.kind !== "notice" && input.validDays !== null ? [copy.validity(input.validDays)] : []),
    copy.ignore,
  ];
  const html = lines.map((line) => {
    const safe = escapeHtml(line);
    const linked = safe.split("\n").map((part) => part === escapeHtml(url)
      ? `<a href="${escapeHtml(url)}">${escapeHtml(url)}</a>` : part).join("<br>");
    return `<p>${linked}</p>`;
  }).join("");
  return { subject: contact ? copy.contactSubject(company) : copy.subject(company), text: lines.join("\n\n"), html };
}

/**
 * One SES v2 SendEmail. A response is a definite outcome; no response (network error or timeout)
 * is unknowable, so the caller records `unconfirmed` and the database never resends that attempt.
 */
export async function sendInviteMail(
  configuration: InviteMailConfiguration,
  message: InviteMessage,
  options: { fetchImpl?: typeof fetch; now?: Date; timeoutMs?: number } = {},
): Promise<SendOutcome> {
  const url = new URL(`https://email.${configuration.region}.amazonaws.com/v2/email/outbound-emails`);
  const body = JSON.stringify({
    FromEmailAddress: configuration.from,
    Destination: { ToAddresses: [message.to] },
    Content: { Simple: {
      Subject: { Data: message.subject, Charset: "UTF-8" },
      Body: { Text: { Data: message.text, Charset: "UTF-8" }, Html: { Data: message.html, Charset: "UTF-8" } },
    } },
    ConfigurationSetName: configuration.configurationSet,
  });
  const headers = signedHeaders({
    method: "POST", url, body, region: configuration.region, service: "ses",
    credentials: configuration.credentials, headers: { "content-type": "application/json" },
    ...(options.now ? { now: options.now } : {}),
  });
  let response: Response;
  try {
    response = await (options.fetchImpl ?? fetch)(url, {
      method: "POST", headers, body, redirect: "error",
      signal: AbortSignal.timeout(options.timeoutMs ?? 10_000),
    });
  } catch { return { result: "unconfirmed" }; }
  let parsed: Record<string, unknown> = {};
  try { parsed = (await response.json()) as Record<string, unknown>; } catch { /* body is optional on errors */ }
  if (response.ok) {
    const id = typeof parsed.MessageId === "string" ? parsed.MessageId : "";
    return /^[A-Za-z0-9._=+-]{1,128}$/u.test(id) ? { result: "sent", messageId: id } : { result: "unconfirmed" };
  }
  const code = String(parsed.__type ?? response.headers.get("x-amzn-errortype") ?? "").split("#").at(-1)!.split(":")[0]!;
  // Retry ONLY a named error that SES documents as a refusal before any message was accepted
  // (SendEmail "Errors": https://docs.aws.amazon.com/ses/latest/APIReference-V2/API_SendEmail.html,
  // and the common request-level errors). The same documentation warns that "a SendEmail request
  // might time out or return a server error after the email was accepted for delivery", and a retry
  // then sends a second copy under a new message id. So a 5xx, an intermediary page, an unparseable
  // body or any unnamed status is ambiguous: it is recorded as `unconfirmed` and never resent.
  if (response.status >= 500) return { result: "unconfirmed" };
  if (RETRYABLE_REFUSALS.has(code)) return { result: "retry" };
  return KNOWN_REFUSALS.has(code) ? { result: "rejected" } : { result: "unconfirmed" };
}

/** Named refusals that leave the message unaccepted and are fixed by waiting or by an operator. */
const RETRYABLE_REFUSALS = new Set([
  "TooManyRequestsException", "ThrottlingException", "LimitExceededException", "SendingPausedException",
  "AccountSuspendedException", "MailFromDomainNotVerifiedException",
  "AccessDeniedException", "UnrecognizedClientException", "InvalidClientTokenId", "SignatureDoesNotMatch",
  "IncompleteSignature", "ExpiredToken", "ExpiredTokenException",
]);
/** Named refusals of this very message or request: terminal. */
const KNOWN_REFUSALS = new Set(["MessageRejected", "BadRequestException", "NotFoundException"]);
