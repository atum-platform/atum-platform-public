import assert from "node:assert/strict";
import test from "node:test";

import { CERT_URL, TOPIC_ARN, iso, makeCertificate, notification, sesEvent, sign, subscriptionConfirmation } from "./fixtures/sns-signer.ts";
import {
  BodyTooLargeError, MAX_CERT_BYTES, canonicalCertificateUrl, confirmationUrl, createCertificateFetcher, isPinnedSnsUrl,
  parseSnsEnvelope, readBodyLimited, stringToSign, topicRegion, verifySnsEnvelope, type SnsEnvelope,
} from "./sns-message-verifier.ts";

const cert = makeCertificate();
const now = new Date();
const HOUR = 3_600_000;
const certificateFetcher = (pem = cert.certPem) => {
  const calls: string[] = [];
  return { calls, fetchCertificate: async (url: string) => { calls.push(url); return pem; } };
};
const verify = (envelope: SnsEnvelope, pem = cert.certPem, at = now, topic = TOPIC_ARN) => {
  const f = certificateFetcher(pem);
  return verifySnsEnvelope(envelope, { expectedTopicArn: topic, fetchCertificate: f.fetchCertificate, now: at }).then((ok) => ({ ok, calls: f.calls }));
};
const good = () => notification(sesEvent("Bounce", "0100019000-aaaa"), cert.keyPem);

test("a correctly signed notification for the expected topic verifies, fetching only the pinned certificate", async () => {
  const { ok, calls } = await verify(good());
  assert.equal(ok, true);
  assert.deepEqual(calls, [CERT_URL]);
});

test("string to sign follows the documented field order and skips an absent Subject", () => {
  const envelope = good();
  assert.equal(stringToSign(envelope), `Message\n${envelope.Message}\nMessageId\n${envelope.MessageId}\nTimestamp\n${envelope.Timestamp}\nTopicArn\n${TOPIC_ARN}\nType\nNotification\n`);
  const withSubject = notification("{}", cert.keyPem, { Subject: "Amazon SES Email Event Notification" });
  assert.match(stringToSign(withSubject), /^Message\n\{\}\nMessageId\n[^\n]+\nSubject\nAmazon SES Email Event Notification\nTimestamp\n/u);
});

test("a subject-bearing notification and a subscription confirmation verify", async () => {
  assert.equal((await verify(notification("{}", cert.keyPem, { Subject: "Amazon SES Email Event Notification" }))).ok, true);
  assert.equal((await verify(subscriptionConfirmation(cert.keyPem))).ok, true);
});

for (const [name, mutate] of [
  ["a changed Message", (e: SnsEnvelope) => ({ ...e, Message: e.Message.replace("Permanent", "Transient") })],
  ["a changed MessageId", (e: SnsEnvelope) => ({ ...e, MessageId: "00000000-0000-4000-8000-000000000000" })],
  ["a changed Timestamp", (e: SnsEnvelope) => ({ ...e, Timestamp: "2026-11-06T10:04:00.000Z" })],
  ["an added Subject", (e: SnsEnvelope) => ({ ...e, Subject: "x" })],
  ["a changed Type", (e: SnsEnvelope) => ({ ...e, Type: "SubscriptionConfirmation" as const })],
] as const) {
  test(`a tampered message is refused: ${name}`, async () => {
    assert.equal((await verify(mutate(good()))).ok, false);
  });
}

test("a signature made by another key is refused", async () => {
  const other = makeCertificate();
  assert.equal((await verify(notification(sesEvent("Complaint", "m1"), other.keyPem))).ok, false);
});

test("a message for another topic is refused even though it is validly signed", async () => {
  const foreign = notification(sesEvent("Bounce", "m1"), cert.keyPem, { TopicArn: "arn:aws:sns:ap-southeast-1:123456789012:someone-elses" });
  assert.equal((await verify(foreign)).ok, false);
  assert.equal((await verify(good(), cert.certPem, now, "arn:aws:sns:ap-southeast-1:123456789012:other")).ok, false);
});

test("the certificate URL must be https on exactly sns.<topic region>.amazonaws.com with an SNS pem path", async () => {
  const bad = [
    "http://sns.ap-southeast-1.amazonaws.com/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem",
    "https://sns.us-east-1.amazonaws.com/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem",
    "https://sns.ap-southeast-1.amazonaws.com.evil.example/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem",
    "https://evil.example/sns.ap-southeast-1.amazonaws.com/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem",
    "https://sns.ap-southeast-1.amazonaws.com@evil.example/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem",
    "https://user:pw@sns.ap-southeast-1.amazonaws.com/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem",
    "https://sns.ap-southeast-1.amazonaws.com:8443/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem",
    "https://sns.ap-southeast-1.amazonaws.com/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem#x",
    "https://sns.ap-southeast-1.amazonaws.com/evil.pem",
    "https://sns.ap-southeast-1.amazonaws.com/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem/../x.pem",
    "https://sns.ap-southeast-1.amazonaws.com/SimpleNotificationService-zz.pem",
    "//sns.ap-southeast-1.amazonaws.com/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem",
    "not a url",
  ];
  for (const url of bad) {
    const { ok, calls } = await verify(notification(sesEvent("Bounce", "m1"), cert.keyPem, { SigningCertURL: url }));
    assert.equal(ok, false, url);
    assert.deepEqual(calls, [], `${url} must not be fetched`);
  }
  assert.equal(isPinnedSnsUrl(CERT_URL, "ap-southeast-1"), true);
});

test("only signature version 2 is accepted", async () => {
  const v1 = sign({ ...good(), SignatureVersion: "1" } as never, cert.keyPem, "1");
  assert.equal((await verify(v1)).ok, false);
  assert.equal((await verify({ ...good(), SignatureVersion: "3" })).ok, false);
});

test("an expired certificate is refused, and so is one not yet valid", async () => {
  const expiring = makeCertificate(1);
  const created = new Date(); // after the certificate exists (its validity starts at second granularity)
  const fresh = (offset: number) => notification(sesEvent("Bounce", "m1"), expiring.keyPem, {}, iso(offset));
  assert.equal((await verify(fresh(-60_000), expiring.certPem, created)).ok, true, "valid today");
  // Two days on the 1-day certificate has lapsed; the message is fresh at that clock, so only the certificate fails.
  const later = new Date(created.getTime() + 48 * HOUR);
  assert.equal((await verify(fresh(48 * HOUR - 60_000), expiring.certPem, later)).ok, false);
  // A clock before the certificate existed.
  const early = new Date(now.getTime() - 48 * HOUR);
  assert.equal((await verify(notification(sesEvent("Bounce", "m1"), cert.keyPem, {}, iso(-48 * HOUR - 60_000)), cert.certPem, early)).ok, false);
});

test("an expired message is refused, as is one from the future", async () => {
  assert.equal((await verify(notification("{}", cert.keyPem, {}, iso(-25 * HOUR)))).ok, false);
  assert.equal((await verify(notification("{}", cert.keyPem, {}, iso(-23 * HOUR)))).ok, true);
  assert.equal((await verify(notification("{}", cert.keyPem, {}, iso(HOUR)))).ok, false);
  assert.equal((await verify(notification("{}", cert.keyPem, {}, "not a date"))).ok, false);
});

test("a line break in a one-line signed field is refused", async () => {
  assert.equal((await verify(notification("{}", cert.keyPem, { MessageId: "a\nTopicArn\nx" }))).ok, false);
});

test("a failing certificate fetch is a refusal, never a throw", async () => {
  const ok = await verifySnsEnvelope(good(), { expectedTopicArn: TOPIC_ARN, now, fetchCertificate: async () => { throw new Error("boom"); } });
  assert.equal(ok, false);
  assert.equal((await verify(good(), "not a certificate")).ok, false);
});

test("parse accepts only the three SNS types with the required string fields and drops unknown fields", () => {
  const e = good();
  assert.deepEqual(Object.keys(parseSnsEnvelope(JSON.stringify({ ...e, UnsubscribeURL: "https://x", Extra: 1 }))!).sort(),
    ["Message", "MessageId", "Signature", "SignatureVersion", "SigningCertURL", "Timestamp", "TopicArn", "Type"]);
  for (const bad of ["", "[]", "null", "{}", JSON.stringify({ ...e, Type: "Other" }), JSON.stringify({ ...e, Message: 5 }),
    JSON.stringify({ ...e, Subject: 5 }), JSON.stringify({ ...e, Signature: undefined })]) assert.equal(parseSnsEnvelope(bad), null, bad);
  assert.equal(parseSnsEnvelope(JSON.stringify({ ...e, Message: "x".repeat(300 * 1024) })), null, "oversized");
});

test("topicRegion reads a topic ARN's region and refuses anything else", () => {
  assert.equal(topicRegion(TOPIC_ARN), "ap-southeast-1");
  for (const bad of ["", "arn:aws:sns:ap-southeast-1:123:topic", "arn:aws:sqs:ap-southeast-1:123456789012:q", "x"]) assert.equal(topicRegion(bad), null);
});

test("the confirmation URL must be the pinned host, ConfirmSubscription, the expected topic and the message's own token", () => {
  const ok = subscriptionConfirmation(cert.keyPem);
  assert.equal(confirmationUrl(ok, TOPIC_ARN), ok.SubscribeURL);
  const evil = (SubscribeURL: string) => confirmationUrl({ ...ok, SubscribeURL }, TOPIC_ARN);
  assert.equal(evil("https://evil.example/?Action=ConfirmSubscription&TopicArn=" + encodeURIComponent(TOPIC_ARN) + "&Token=" + ok.Token), null);
  assert.equal(evil(`http://sns.ap-southeast-1.amazonaws.com/?Action=ConfirmSubscription&TopicArn=${encodeURIComponent(TOPIC_ARN)}&Token=${ok.Token}`), null);
  assert.equal(evil(`https://sns.ap-southeast-1.amazonaws.com/?Action=Unsubscribe&TopicArn=${encodeURIComponent(TOPIC_ARN)}&Token=${ok.Token}`), null);
  assert.equal(evil(`https://sns.ap-southeast-1.amazonaws.com/?Action=ConfirmSubscription&TopicArn=${encodeURIComponent("arn:aws:sns:ap-southeast-1:123456789012:other")}&Token=${ok.Token}`), null);
  assert.equal(evil(`https://sns.ap-southeast-1.amazonaws.com/?Action=ConfirmSubscription&TopicArn=${encodeURIComponent(TOPIC_ARN)}&Token=other`), null);
  assert.equal(evil(`https://sns.ap-southeast-1.amazonaws.com/other?Action=ConfirmSubscription&TopicArn=${encodeURIComponent(TOPIC_ARN)}&Token=${ok.Token}`), null);
});

// ---- independent pins of the signed bytes (written out by hand from the AWS reference validator, not built by the serializer) ----

test("string to sign for a notification and a subscription confirmation is pinned byte for byte", () => {
  const notificationEnvelope = {
    Type: "Notification", MessageId: "m-1", TopicArn: TOPIC_ARN, Message: "{\"a\":1}", Timestamp: "2026-11-06T10:00:00.000Z",
    Subject: "subj", SignatureVersion: "2", Signature: "x", SigningCertURL: CERT_URL,
  } as SnsEnvelope;
  assert.equal(stringToSign(notificationEnvelope),
    "Message\n{\"a\":1}\nMessageId\nm-1\nSubject\nsubj\nTimestamp\n2026-11-06T10:00:00.000Z\n"
    + "TopicArn\narn:aws:sns:ap-southeast-1:123456789012:atum-prod-ses-invite-feedback\nType\nNotification\n");
  const confirmation = {
    Type: "SubscriptionConfirmation", MessageId: "m-2", TopicArn: TOPIC_ARN, Message: "hello", Timestamp: "2026-11-06T10:00:00.000Z",
    SubscribeURL: "https://sns.ap-southeast-1.amazonaws.com/?Action=ConfirmSubscription&Token=t", Token: "t",
    SignatureVersion: "2", Signature: "x", SigningCertURL: CERT_URL,
  } as SnsEnvelope;
  assert.equal(stringToSign(confirmation),
    "Message\nhello\nMessageId\nm-2\nSubscribeURL\nhttps://sns.ap-southeast-1.amazonaws.com/?Action=ConfirmSubscription&Token=t\n"
    + "Timestamp\n2026-11-06T10:00:00.000Z\nToken\nt\n"
    + "TopicArn\narn:aws:sns:ap-southeast-1:123456789012:atum-prod-ses-invite-feedback\nType\nSubscriptionConfirmation\n");
});

// ---- certificate URL canonicalization ----

test("a certificate URL with a query or fragment is refused before any fetch; the canonical form is what is fetched", async () => {
  for (const url of [`${CERT_URL}?x=1`, `${CERT_URL}?`, `${CERT_URL}#f`]) {
    const { ok, calls } = await verify(notification(sesEvent("Bounce", "m1"), cert.keyPem, { SigningCertURL: url }));
    assert.equal(ok, false, url);
    assert.deepEqual(calls, [], url);
  }
  assert.equal(canonicalCertificateUrl(CERT_URL.replace("https://sns.", "https://SNS.").replace(".com/", ".com:443/"), "ap-southeast-1"), CERT_URL);
  assert.equal(canonicalCertificateUrl(`${CERT_URL}?a=1`, "ap-southeast-1"), null);
  // A signed message that names the variant spelling still verifies and fetches only the canonical URL.
  const variant = notification(sesEvent("Bounce", "m1"), cert.keyPem, { SigningCertURL: CERT_URL.replace(".com/", ".com:443/") });
  const { ok, calls } = await verify(variant);
  assert.equal(ok, true);
  assert.deepEqual(calls, [CERT_URL]);
});

// ---- the default fetcher: cache normalization, bounds, in-flight sharing, streaming cap ----

const pemResponse = (pem = cert.certPem, headers: Record<string, string> = {}) => new Response(pem, { status: 200, headers });
const urlFor = (n: number) => `https://sns.ap-southeast-1.amazonaws.com/SimpleNotificationService-${n.toString(16).padStart(32, "0")}.pem`;

test("the cache is keyed by the canonical URL: variants cost no extra request and add no entry", async () => {
  let fetches = 0;
  const fetcher = createCertificateFetcher({ fetchImpl: (async () => { fetches += 1; return pemResponse(); }) as typeof fetch });
  await fetcher(CERT_URL);
  await fetcher(CERT_URL.replace("https://sns.", "https://SNS.").replace(".com/", ".com:443/"));
  await fetcher(CERT_URL);
  assert.equal(fetches, 1);
  await assert.rejects(fetcher(`${CERT_URL}?v=2`));
  await assert.rejects(fetcher(`${CERT_URL}#x`));
  assert.equal(fetches, 1, "a query or fragment never reaches the network");
});

test("the cache is bounded (LRU) and entries expire (TTL)", async () => {
  let clock = 1_000;
  const seen: string[] = [];
  const fetcher = createCertificateFetcher({
    maxEntries: 3, ttlMs: 10_000, now: () => clock,
    fetchImpl: (async (url: string) => { seen.push(url); return pemResponse(); }) as typeof fetch,
  });
  for (let n = 1; n <= 5; n += 1) await fetcher(urlFor(n)); // 5 distinct certificates, room for 3
  assert.equal(seen.length, 5);
  await fetcher(urlFor(5)); await fetcher(urlFor(4)); await fetcher(urlFor(3));
  assert.equal(seen.length, 5, "the three most recent are still cached");
  await fetcher(urlFor(1));
  assert.equal(seen.length, 6, "the oldest was evicted");
  await fetcher(urlFor(3)); // touch: now the most recent
  await fetcher(urlFor(9));
  await fetcher(urlFor(10));
  await fetcher(urlFor(3));
  assert.equal(seen.length, 8, "a recently used entry survives eviction (LRU), 9 and 10 were fetched");
  clock += 10_001;
  await fetcher(urlFor(3));
  assert.equal(seen.length, 9, "an expired entry is fetched again");
});

test("concurrent fetches of one certificate share one request, and a failure is not cached", async () => {
  let fetches = 0;
  let release!: () => void;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const fetcher = createCertificateFetcher({ fetchImpl: (async () => { fetches += 1; await gate; return pemResponse(); }) as typeof fetch });
  const all = Promise.all([fetcher(CERT_URL), fetcher(CERT_URL), fetcher(CERT_URL)]);
  release();
  await all;
  assert.equal(fetches, 1);
  let calls = 0;
  const flaky = createCertificateFetcher({ fetchImpl: (async () => { calls += 1; return calls === 1 ? new Response("no", { status: 404 }) : pemResponse(); }) as typeof fetch });
  await assert.rejects(flaky(CERT_URL));
  assert.equal(await flaky(CERT_URL), cert.certPem);
  assert.equal(calls, 2);
});

test("certificate bytes are counted while streaming and the read aborts at the cap", async () => {
  let pulled = 0;
  let cancelled = false;
  const chunk = new Uint8Array(4096).fill(65);
  const body = new ReadableStream<Uint8Array>({
    pull(controller) { pulled += 1; controller.enqueue(chunk); }, // never ends: an unbounded chunked body
    cancel() { cancelled = true; },
  });
  const fetcher = createCertificateFetcher({ fetchImpl: (async () => new Response(body, { status: 200 })) as typeof fetch });
  await assert.rejects(fetcher(CERT_URL), BodyTooLargeError);
  assert.equal(cancelled, true);
  assert.ok(pulled * chunk.byteLength <= MAX_CERT_BYTES + 3 * chunk.byteLength, `read ${pulled * chunk.byteLength} bytes`);
});

test("a declared over-limit certificate length is refused before reading, and multibyte text is counted in bytes", async () => {
  let read = false;
  const lying = new ReadableStream<Uint8Array>({ pull(controller) { read = true; controller.close(); } });
  await assert.rejects(readBodyLimited(lying, String(MAX_CERT_BYTES + 1), MAX_CERT_BYTES), BodyTooLargeError);
  assert.equal(read, false);
  const multibyte = "é".repeat(MAX_CERT_BYTES / 2 + 1); // fewer characters than the cap, more bytes
  assert.ok(multibyte.length < MAX_CERT_BYTES);
  await assert.rejects(readBodyLimited(new Response(multibyte).body, null, MAX_CERT_BYTES), BodyTooLargeError);
  assert.equal(await readBodyLimited(new Response("ok").body, "2", 16), "ok");
  assert.equal(await readBodyLimited(null, null, 16), "");
});
