/**
 * Verification of Amazon SNS HTTP(S) messages (signature version 2, SHA-256).
 *
 * The rules are AWS's own: https://docs.aws.amazon.com/sns/latest/dg/sns-verify-signature-of-message.html
 * (always fetch the signing certificate over HTTPS, check it comes from SNS, reject an unexpected TopicArn)
 * and the string to sign / field order of the AWS reference validator
 * (https://github.com/aws/aws-js-sns-message-validator). Deliberate differences from that validator:
 *   - the certificate host is pinned to exactly `sns.<region>.amazonaws.com` for the region of the one
 *     expected topic (not any region), the path to `/SimpleNotificationService-<hex>.pem`, no port, no
 *     credentials, no redirects;
 *   - only SignatureVersion 2 is accepted (SHA-1 is not);
 *   - the topic is pinned: a validly signed message for any other topic is refused;
 *   - a certificate outside its validity period, and a message older than MAX_MESSAGE_AGE_MS, are refused;
 *   - the certificate URL has no query, is fetched and cached only in its canonical form, and the small cache is
 *     bounded (LRU + TTL) with concurrent fetches of one certificate shared;
 *   - the request body and the certificate response are read with a byte counter that aborts at the cap.
 *
 * Nothing here logs. Every failure is the single closed reason `rejected`; callers never learn which check
 * failed (and a log line could not leak a field).
 */
import { createVerify, X509Certificate } from "node:crypto";
import { HttpBodyTooLargeError, readBoundedStream } from "./http-body.ts";

export const MAX_BODY_BYTES = 256 * 1024; // SNS's own message size limit
export const MAX_MESSAGE_AGE_MS = 24 * 60 * 60 * 1000;
const MAX_FUTURE_SKEW_MS = 5 * 60 * 1000;
const CERT_TIMEOUT_MS = 5_000;
export const MAX_CERT_BYTES = 16 * 1024;

export type SnsMessageType = "Notification" | "SubscriptionConfirmation" | "UnsubscribeConfirmation";

export interface SnsEnvelope {
  Type: SnsMessageType;
  MessageId: string;
  TopicArn: string;
  Message: string;
  Timestamp: string;
  Subject?: string;
  SubscribeURL?: string;
  Token?: string;
  SignatureVersion: string;
  Signature: string;
  SigningCertURL: string;
}

/** Field order is part of the signature. Subject is optional for notifications. */
const SIGNABLE: Record<SnsMessageType, readonly string[]> = {
  Notification: ["Message", "MessageId", "Subject", "Timestamp", "TopicArn", "Type"],
  SubscriptionConfirmation: ["Message", "MessageId", "SubscribeURL", "Timestamp", "Token", "TopicArn", "Type"],
  UnsubscribeConfirmation: ["Message", "MessageId", "SubscribeURL", "Timestamp", "Token", "TopicArn", "Type"],
};
const REQUIRED = ["Type", "MessageId", "TopicArn", "Message", "Timestamp", "SignatureVersion", "Signature", "SigningCertURL"] as const;
const TOPIC_ARN = /^arn:aws:sns:([a-z]{2}(?:-[a-z]+)+-\d):(\d{12}):[A-Za-z0-9_-]{1,256}$/u;
const CERT_PATH = /^\/SimpleNotificationService-[0-9a-f]{16,128}\.pem$/u;

/** The region of a well-formed SNS topic ARN, else null. */
export function topicRegion(topicArn: string): string | null {
  return TOPIC_ARN.exec(topicArn)?.[1] ?? null;
}

/** Parses the JSON body into the envelope shape, or null. Unknown fields are dropped. */
export function parseSnsEnvelope(raw: string): SnsEnvelope | null {
  if (Buffer.byteLength(raw, "utf8") > MAX_BODY_BYTES) return null;
  let value: unknown;
  try { value = JSON.parse(raw); } catch { return null; }
  if (typeof value !== "object" || value === null || Array.isArray(value)) return null;
  const record = value as Record<string, unknown>;
  const type = record.Type;
  if (type !== "Notification" && type !== "SubscriptionConfirmation" && type !== "UnsubscribeConfirmation") return null;
  for (const key of REQUIRED) if (typeof record[key] !== "string") return null;
  for (const key of SIGNABLE[type]) {
    if (key === "Subject") { if (key in record && typeof record[key] !== "string") return null; continue; }
    if (typeof record[key] !== "string") return null;
  }
  const out: Record<string, string> = {};
  for (const key of new Set([...REQUIRED, ...SIGNABLE[type]])) if (typeof record[key] === "string") out[key] = record[key] as string;
  return out as unknown as SnsEnvelope;
}

/** `Name\nValue\n` for each present signable field, in the documented order. */
export function stringToSign(envelope: SnsEnvelope): string {
  const record = envelope as unknown as Record<string, string | undefined>;
  return SIGNABLE[envelope.Type].filter((key) => typeof record[key] === "string")
    .map((key) => `${key}\n${record[key]}\n`).join("");
}

/**
 * https, exact host `sns.<region>.amazonaws.com`, no port or credentials, no fragment, a matching path.
 * (An explicit `:443` normalizes to no port and is accepted; any other port is refused.) A certificate URL
 * must also have an empty query (`allowQuery = false`); the confirmation URL needs its query.
 */
export function isPinnedSnsUrl(value: string, region: string, pathPattern: RegExp = CERT_PATH, allowQuery = true): boolean {
  let url: URL;
  try { url = new URL(value); } catch { return false; }
  return url.protocol === "https:" && url.hostname === `sns.${region}.amazonaws.com` && url.port === ""
    && url.username === "" && url.password === "" && pathPattern.test(url.pathname) && url.hash === ""
    && (allowQuery || url.search === "");
}

export type FetchCertificate = (url: string) => Promise<string>;

export class BodyTooLargeError extends Error {
  constructor() { super("body_too_large"); }
}

/**
 * Reads a body stream to text with a running byte count: a declared Content-Length over the cap is refused
 * before reading, and the reader is cancelled the moment the count passes the cap (a missing or false
 * Content-Length, or a chunked body, cannot make this buffer more than `maxBytes` plus one chunk).
 */
export async function readBodyLimited(
  body: ReadableStream<Uint8Array> | null,
  contentLength: string | null,
  maxBytes: number,
): Promise<string> {
  const declared = contentLength === null ? NaN : Number(contentLength);
  if (Number.isFinite(declared) && declared > maxBytes) {
    await body?.cancel().catch(() => {});
    throw new BodyTooLargeError();
  }
  try {
    return new TextDecoder().decode(await readBoundedStream(body, maxBytes));
  } catch (error) {
    if (error instanceof HttpBodyTooLargeError) throw new BodyTooLargeError();
    throw error;
  }
}

/** The only form a certificate is fetched or cached under: scheme, pinned host and path, nothing else. */
export function canonicalCertificateUrl(value: string, region: string): string | null {
  // `?` and `#` are refused on the raw text too: an empty query ("...pem?") parses to no query at all.
  if (/[?#]/u.test(value) || !isPinnedSnsUrl(value, region, CERT_PATH, false)) return null;
  const url = new URL(value);
  return `https://${url.hostname}${url.pathname}`;
}

export interface CertificateFetcherOptions {
  fetchImpl?: typeof fetch;
  now?: () => number;
  maxEntries?: number;
  ttlMs?: number;
}

/**
 * Certificate fetch with a small LRU + TTL cache keyed by the canonical URL, one shared in-flight request per
 * URL, no redirects, a short timeout and a streaming size cap. Failures are never cached.
 */
export function createCertificateFetcher(options: CertificateFetcherOptions = {}): FetchCertificate {
  const fetchImpl = options.fetchImpl ?? fetch;
  const now = options.now ?? Date.now;
  const maxEntries = options.maxEntries ?? 8;
  const ttlMs = options.ttlMs ?? 60 * 60 * 1000;
  const cache = new Map<string, { pem: string; at: number }>(); // insertion order = recency
  const inFlight = new Map<string, Promise<string>>();
  return async (rawUrl) => {
    // Callers pass a URL they have already pinned; re-derive the canonical form so a variant can never
    // become a second cache key or a different request.
    const parsed = new URL(rawUrl);
    const url = `https://${parsed.hostname}${parsed.pathname}`;
    if (parsed.search !== "" || parsed.hash !== "") throw new Error("certificate_unavailable");
    const hit = cache.get(url);
    if (hit && now() - hit.at < ttlMs) {
      cache.delete(url);
      cache.set(url, hit);
      return hit.pem;
    }
    if (hit) cache.delete(url);
    const pending = inFlight.get(url);
    if (pending) return pending;
    const request = (async () => {
      const response = await fetchImpl(url, { redirect: "error", signal: AbortSignal.timeout(CERT_TIMEOUT_MS), headers: { accept: "application/x-pem-file, */*" } });
      if (!response.ok) { await response.body?.cancel().catch(() => {}); throw new Error("certificate_unavailable"); }
      const pem = await readBodyLimited(response.body, response.headers.get("content-length"), MAX_CERT_BYTES);
      if (!pem.includes("BEGIN CERTIFICATE")) throw new Error("certificate_unavailable");
      cache.set(url, { pem, at: now() });
      while (cache.size > maxEntries) cache.delete(cache.keys().next().value as string);
      return pem;
    })().finally(() => { inFlight.delete(url); });
    inFlight.set(url, request);
    return request;
  };
}

export const fetchSnsCertificate: FetchCertificate = createCertificateFetcher();

export interface VerifyOptions {
  /** The one topic this endpoint serves. Anything else is refused, however well signed. */
  expectedTopicArn: string;
  fetchCertificate?: FetchCertificate;
  now?: Date;
}

/**
 * True only when the envelope is for the expected topic, carries a version-2 signature made by a
 * certificate fetched from the pinned SNS host that is inside its validity period, and is fresh.
 * Never throws.
 */
export async function verifySnsEnvelope(envelope: SnsEnvelope, options: VerifyOptions): Promise<boolean> {
  try {
    const region = topicRegion(options.expectedTopicArn);
    if (region === null || envelope.TopicArn !== options.expectedTopicArn) return false;
    if (envelope.SignatureVersion !== "2") return false;
    const record = envelope as unknown as Record<string, string | undefined>;
    // A line break inside a one-line signed value would let two different messages share a string to sign.
    for (const key of SIGNABLE[envelope.Type]) {
      if (key !== "Message" && key !== "Subject" && typeof record[key] === "string" && /[\r\n]/u.test(record[key]!)) return false;
    }
    const now = (options.now ?? new Date()).getTime();
    const sent = Date.parse(envelope.Timestamp);
    if (!Number.isFinite(sent) || sent > now + MAX_FUTURE_SKEW_MS || now - sent > MAX_MESSAGE_AGE_MS) return false;
    const certificateUrl = canonicalCertificateUrl(envelope.SigningCertURL, region);
    if (certificateUrl === null) return false;
    if (!/^[A-Za-z0-9+/]+={0,2}$/u.test(envelope.Signature)) return false;
    const certificate = new X509Certificate(await (options.fetchCertificate ?? fetchSnsCertificate)(certificateUrl));
    const from = Date.parse(certificate.validFrom);
    const to = Date.parse(certificate.validTo);
    if (!Number.isFinite(from) || !Number.isFinite(to) || now < from || now > to) return false;
    return createVerify("RSA-SHA256").update(stringToSign(envelope), "utf8").verify(certificate.publicKey, envelope.Signature, "base64");
  } catch {
    return false;
  }
}

/**
 * The URL SNS gives to confirm a subscription: the same pinned SNS host, `Action=ConfirmSubscription`,
 * the expected topic and this message's own token. Returns the URL to GET, or null.
 */
export function confirmationUrl(envelope: SnsEnvelope, expectedTopicArn: string): string | null {
  const region = topicRegion(expectedTopicArn);
  if (region === null || typeof envelope.SubscribeURL !== "string" || typeof envelope.Token !== "string") return null;
  if (!isPinnedSnsUrl(envelope.SubscribeURL, region, /^\/$/u)) return null;
  const url = new URL(envelope.SubscribeURL);
  const params = url.searchParams;
  if (params.get("Action") !== "ConfirmSubscription" || params.get("TopicArn") !== expectedTopicArn
    || params.get("Token") !== envelope.Token) return null;
  return url.toString();
}
