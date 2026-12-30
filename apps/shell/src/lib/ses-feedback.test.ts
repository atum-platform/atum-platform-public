import assert from "node:assert/strict";
import test from "node:test";

import { TOPIC_ARN, iso, makeCertificate, notification, sesEvent, sign, subscriptionConfirmation } from "./fixtures/sns-signer.ts";
import {
  UNMATCHED_RETRY_WINDOW_MS, handleSesFeedback, readSesEvent, type FeedbackEvent, type FeedbackResponse,
} from "./ses-feedback.ts";

const cert = makeCertificate();
const MINUTE = 60_000;

/** An in-memory stand-in for company_email_invitation_feedback_record with the same precedence rules. */
function fakeStore(known: string[] = ["m-known"]) {
  const rows = new Map<string, FeedbackEvent["kind"] | null>(known.map((id) => [id, null]));
  const rank = { bounce_transient: 1, bounce_permanent: 2, complaint: 3 } as const;
  const calls: FeedbackEvent[] = [];
  return {
    rows, calls,
    record: async (event: FeedbackEvent) => {
      calls.push(event);
      if (!rows.has(event.messageId)) return "unmatched" as const;
      const current = rows.get(event.messageId) ?? null;
      if (current !== null && rank[event.kind] <= rank[current]) return "duplicate" as const;
      rows.set(event.messageId, event.kind);
      return "recorded" as const;
    },
  };
}
const run = (envelope: object, store: ReturnType<typeof fakeStore>, extra: Partial<Parameters<typeof handleSesFeedback>[2]> = {}, header?: string | null): Promise<FeedbackResponse> =>
  handleSesFeedback(JSON.stringify(envelope), header === undefined ? (envelope as { Type: string }).Type : header, {
    expectedTopicArn: TOPIC_ARN, record: store.record, fetchCertificate: async () => cert.certPem, ...extra,
  });
const note = (message: string) => notification(message, cert.keyPem);

test("a permanent bounce is recorded; the same notification delivered again is a duplicate", async () => {
  const store = fakeStore();
  const envelope = note(sesEvent("Bounce", "m-known"));
  const first = await run(envelope, store);
  assert.deepEqual([first.status, first.outcome], [200, "recorded"]);
  assert.equal(store.rows.get("m-known"), "bounce_permanent");
  const second = await run(envelope, store);
  assert.deepEqual([second.status, second.outcome], [200, "duplicate"]);
  assert.equal(store.calls.length, 2);
});

test("a transient bounce is weaker than a permanent one, and a complaint outranks both", async () => {
  const store = fakeStore();
  assert.equal((await run(note(sesEvent("Bounce", "m-known", { bounceType: "Transient" })), store)).outcome, "recorded");
  assert.equal((await run(note(sesEvent("Bounce", "m-known", { bounceType: "Undetermined" })), store)).outcome, "recorded");
  assert.equal(store.rows.get("m-known"), "bounce_permanent");
  assert.equal((await run(note(sesEvent("Complaint", "m-known")), store)).outcome, "recorded");
  assert.equal((await run(note(sesEvent("Bounce", "m-known")), store)).outcome, "duplicate");
  assert.equal(store.rows.get("m-known"), "complaint");
});

test("the event handed to the store carries only the id, the kind and the times: no address, no diagnostics", async () => {
  const store = fakeStore();
  await run(note(sesEvent("Bounce", "m-known")), store);
  assert.deepEqual(Object.keys(store.calls[0]!).sort(), ["at", "kind", "messageId", "sentAt"]);
  assert.doesNotMatch(JSON.stringify(store.calls[0]), /recipient@example\.com|smtp|diagnostic/u);
});

test("responses and every outcome string stay free of the message content", async () => {
  const store = fakeStore();
  const results = [
    await run(note(sesEvent("Bounce", "m-known")), store),
    await run(note(sesEvent("Bounce", "m-unknown", { sentAt: iso(-60 * MINUTE) })), store),
    await run({ ...note(sesEvent("Bounce", "m-known")), Message: "tampered recipient@example.com" }, store),
  ];
  for (const result of results) assert.doesNotMatch(JSON.stringify(result), /recipient@example\.com|example\.com|m-known|m-unknown/u);
});

test("an unmatched id that is still young asks SNS to redeliver (the finish race); an old one is acknowledged", async () => {
  const store = fakeStore();
  const young = await run(note(sesEvent("Bounce", "m-late", { sentAt: iso(-2 * MINUTE) })), store);
  assert.deepEqual([young.status, young.outcome], [503, "unmatched_retry"]);
  const old = await run(note(sesEvent("Bounce", "m-late", { sentAt: iso(-(UNMATCHED_RETRY_WINDOW_MS + MINUTE)) })), store);
  assert.deepEqual([old.status, old.outcome], [200, "unmatched_dropped"]);
  const noTime = await run(note(sesEvent("Bounce", "m-late", { sentAt: "garbage" })), store);
  assert.deepEqual([noTime.status, noTime.outcome], [200, "unmatched_dropped"]);
  // Once the row exists the retried delivery is recorded.
  store.rows.set("m-late", null);
  assert.equal((await run(note(sesEvent("Bounce", "m-late", { sentAt: iso(-2 * MINUTE) })), store)).outcome, "recorded");
});

test("a store outage is a 503 so SNS redelivers", async () => {
  const store = fakeStore();
  const result = await run(note(sesEvent("Bounce", "m-known")), store, { record: async () => { throw new Error("db down"); } });
  assert.deepEqual([result.status, result.outcome], [503, "store_unavailable"]);
});

test("other SES event types and malformed events are acknowledged and ignored", async () => {
  const store = fakeStore();
  for (const message of [JSON.stringify({ eventType: "Delivery", mail: { messageId: "m-known", timestamp: iso() } }),
    JSON.stringify({ eventType: "Send", mail: { messageId: "m-known" } }), "not json", "{}", JSON.stringify({ eventType: "Bounce", mail: { messageId: "bad id!" } }),
    JSON.stringify({ eventType: "Bounce" })]) {
    const result = await run(note(message), store);
    assert.deepEqual([result.status, result.outcome], [200, "ignored"], message);
  }
  assert.equal(store.calls.length, 0);
});

test("readSesEvent accepts the notificationType spelling and maps bounce types", () => {
  const event = JSON.parse(sesEvent("Bounce", "abc"));
  const legacy = JSON.stringify({ notificationType: event.eventType, mail: event.mail, bounce: event.bounce });
  assert.equal(readSesEvent(legacy)?.kind, "bounce_permanent");
  assert.equal(readSesEvent(sesEvent("Bounce", "abc", { bounceType: "Transient" }))?.kind, "bounce_transient");
  assert.equal(readSesEvent(sesEvent("Complaint", "abc"))?.kind, "complaint");
});

test("an unsigned, tampered, foreign-topic or wrong-host message is refused with 403 and never reaches the store", async () => {
  const store = fakeStore();
  const good = note(sesEvent("Bounce", "m-known"));
  const cases: object[] = [
    { ...good, Signature: Buffer.from("x".repeat(256)).toString("base64") },
    { ...good, Message: good.Message.replace("m-known", "m-other") },
    notification(sesEvent("Bounce", "m-known"), cert.keyPem, { TopicArn: "arn:aws:sns:ap-southeast-1:123456789012:other" }),
    notification(sesEvent("Bounce", "m-known"), cert.keyPem, { SigningCertURL: "https://sns.ap-southeast-1.amazonaws.com.evil.example/SimpleNotificationService-0123456789abcdef0123456789abcdef.pem" }),
    notification(sesEvent("Bounce", "m-known"), cert.keyPem, {}, iso(-48 * 60 * MINUTE)),
  ];
  for (const envelope of cases) {
    const result = await run(envelope, store);
    assert.deepEqual([result.status, result.outcome], [403, "rejected"]);
  }
  assert.equal(store.calls.length, 0);
});

test("malformed bodies and a type header that disagrees with the body are 400", async () => {
  const store = fakeStore();
  const deps = { expectedTopicArn: TOPIC_ARN, record: store.record, fetchCertificate: async () => cert.certPem };
  assert.equal((await handleSesFeedback("not json", "Notification", deps)).status, 400);
  assert.equal((await handleSesFeedback("{}", "Notification", deps)).status, 400);
  assert.equal((await run(note(sesEvent("Bounce", "m-known")), store, {}, null)).status, 400);
  assert.equal((await run(note(sesEvent("Bounce", "m-known")), store, {}, "SubscriptionConfirmation")).status, 400);
  assert.equal(store.calls.length, 0);
});

test("without a configured topic the endpoint is dark and does nothing", async () => {
  const store = fakeStore();
  for (const expectedTopicArn of [undefined, "", "not-an-arn"]) {
    const result = await run(note(sesEvent("Bounce", "m-known")), store, { expectedTopicArn });
    assert.deepEqual([result.status, result.outcome], [503, "not_configured"]);
  }
  assert.equal(store.calls.length, 0);
});

test("a verified subscription confirmation is confirmed with one GET to the pinned SNS URL", async () => {
  const store = fakeStore();
  const envelope = subscriptionConfirmation(cert.keyPem);
  const seen: Array<{ url: string; init: RequestInit | undefined }> = [];
  const fetchImpl = (async (url: string, init?: RequestInit) => { seen.push({ url, init }); return new Response("<ConfirmSubscriptionResponse/>", { status: 200 }); }) as typeof fetch;
  const result = await run(envelope, store, { fetchImpl });
  assert.deepEqual([result.status, result.outcome], [200, "confirmed"]);
  assert.equal(seen.length, 1);
  assert.equal(seen[0]!.url, envelope.SubscribeURL);
  assert.equal(seen[0]!.init?.method, "GET");
  assert.equal(seen[0]!.init?.redirect, "error");
  assert.equal(store.calls.length, 0);
});

test("a confirmation that fails verification, names another host, or whose GET fails confirms nothing", async () => {
  const store = fakeStore();
  let fetches = 0;
  const fetchImpl = (async () => { fetches += 1; return new Response("", { status: 500 }); }) as typeof fetch;
  const forged = { ...subscriptionConfirmation(cert.keyPem), Token: "forged" };
  assert.equal((await run(forged, store, { fetchImpl })).status, 403);
  const evilUrl = subscriptionConfirmation(cert.keyPem, { SubscribeURL: "https://evil.example/?Action=ConfirmSubscription" });
  assert.equal((await run(evilUrl, store, { fetchImpl })).status, 403);
  assert.equal(fetches, 0, "nothing was fetched for a forged or mis-hosted confirmation");
  const failing = await run(subscriptionConfirmation(cert.keyPem), store, { fetchImpl });
  assert.deepEqual([failing.status, failing.outcome], [502, "confirm_failed"]);
  const throwing = await run(subscriptionConfirmation(cert.keyPem), store, { fetchImpl: (async () => { throw new Error("net"); }) as typeof fetch });
  assert.deepEqual([throwing.status, throwing.outcome], [502, "confirm_failed"]);
});

test("an unsubscribe confirmation is acknowledged and never acted on", async () => {
  const store = fakeStore();
  let fetches = 0;
  const { Signature: _signature, ...unsigned } = { ...subscriptionConfirmation(cert.keyPem), Type: "UnsubscribeConfirmation" as const };
  const result = await run(sign(unsigned, cert.keyPem), store, { fetchImpl: (async () => { fetches += 1; return new Response(""); }) as typeof fetch });
  assert.deepEqual([result.status, result.outcome], [200, "unsubscribed"]);
  assert.equal(fetches, 0);
});
