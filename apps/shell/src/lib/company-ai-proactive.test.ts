import assert from "node:assert/strict";
import { test } from "node:test";
import { companyAIProactiveController } from "./company-ai-proactive.ts";

const controller = "75000000-0000-4000-8000-000000000003";
const executor = "75000000-0000-4000-8000-000000000005";
const company = "75000000-0000-4000-8000-000000000001";
const channel = "75000000-0000-4000-8000-000000000010";
const agent = "75000000-0000-4000-8000-000000000002";
const sender = "75000000-0000-4000-8000-000000000009";
const claimId = "75000000-0000-4000-8000-000000000020";
const roomId = "!company:company-ai.test";
const leaseToken = "l".repeat(64);

const request = (body: unknown, headers: Record<string, string> = {}) => new Request(
  `https://api.test/company-ai/${executor}/proactive`, {
    method: "POST",
    headers: { authorization: `Bearer ${"a".repeat(43)}`, "x-atum-controller": controller,
      "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  },
);

const verified = {
  schemaVersion: 1, companyId: company, channelId: channel, roomId, eventId: "$candidate:company-ai.test",
  threadRootEventId: "$candidate:company-ai.test", inReplyToEventId: null,
  senderPrincipal: sender, senderMemberRef: "A".repeat(43), senderUserId: "@member:company-ai.test",
  agentPrincipal: agent, agentUserId: "@cos:company-ai.test", relation: "top_level",
  eventType: "m.room.message", messageType: "m.text", original: true, mentionedAgent: false,
  requesterMembershipEpoch: 1, channelAdmissionGeneration: 1, authorityGeneration: 1,
  channelGeneration: 1, observedStreamPosition: 4, factsStreamPosition: 4,
};

test("proactive claim stays on the fixed executor route and returns bounded channel work", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = companyAIProactiveController(async (name, args) => {
    calls.push({ name, args });
    return { profile: "atum.company-ai/1.1", decision: "claimed", claimId, companyId: company,
      channelId: channel, roomId, afterEventId: null, maxEvents: 20, maxCharacters: 8000,
      settingRevision: 1, expiresAtMs: Date.now() + 120_000 };
  }, { readCompanyAIEvent: async () => assert.fail("claim must not fetch an event") }, () => true);
  const body = { profile: "atum.company-ai/1.1", operation: "claim", requestId: crypto.randomUUID(), leaseToken };
  const response = await handle(request(body), [executor, "proactive"]);
  assert.equal(response.status, 200);
  assert.equal((await response.json() as { maxEvents: number }).maxEvents, 20);
  assert.equal(calls[0]!.name, "company_ai_proactive");
  assert.deepEqual(calls[0]!.args.p_input, body);
  assert.equal(calls[0]!.args.p_verified_event, null);
});

test("an offer re-fetches an unmentioned event and sends only verified facts to SQL", async () => {
  const reads: unknown[] = [], calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = companyAIProactiveController(async (name, args) => {
    calls.push({ name, args });
    return { profile: "atum.company-ai/1.1", state: "queued", claimId,
      taskId: "75000000-0000-4000-8000-000000000022", seq: 3 };
  }, { readCompanyAIEvent: async input => { reads.push(input); return verified; } }, () => true);
  const body = { profile: "atum.company-ai/1.1", operation: "settle", requestId: crypto.randomUUID(),
    leaseToken, claimId, roomId, checkpoint: { eventId: verified.eventId, atMs: 1_700_000_000_000 },
    disposition: "offer", offer: { eventId: verified.eventId, findingHash: "f".repeat(64) } };
  const response = await handle(request(body), [executor, "proactive"]);
  assert.equal(response.status, 200);
  assert.deepEqual(reads, [{ executorId: executor, roomId, eventId: verified.eventId,
    controller, credentialDigest: "66d34fba71f8f450f7e45598853e53bfc23bbd129027cbb131a2f4ffd7878cd0",
    mode: "proactive" }]);
  assert.deepEqual(calls[0]!.args.p_verified_event, verified);
});

test("a silent settlement never re-fetches Matrix and near-miss routes or forged scope headers are refused", async () => {
  let reads = 0;
  const handle = companyAIProactiveController(async () => ({
    profile: "atum.company-ai/1.1", state: "none", claimId,
  }), { readCompanyAIEvent: async () => { reads++; return verified; } }, () => true);
  const body = { profile: "atum.company-ai/1.1", operation: "settle", requestId: crypto.randomUUID(),
    leaseToken, claimId, roomId, checkpoint: { eventId: null, atMs: null }, disposition: "none" };
  assert.equal((await handle(request(body), [executor, "proactive"])).status, 200);
  assert.equal(reads, 0);
  assert.equal((await handle(request(body), [executor, "proactive-extra"])).status, 400);
  assert.equal((await handle(request(body, { "x-atum-room": roomId }), [executor, "proactive"])).status, 400);
});

test("a mentioned or malformed proactive candidate fails closed before SQL", async () => {
  let called = false;
  const handle = companyAIProactiveController(async () => { called = true; return {}; }, {
    readCompanyAIEvent: async () => ({ ...verified, mentionedAgent: true }),
  }, () => true);
  const body = { profile: "atum.company-ai/1.1", operation: "settle", requestId: crypto.randomUUID(),
    leaseToken, claimId, roomId, checkpoint: { eventId: verified.eventId, atMs: 1 }, disposition: "offer",
    offer: { eventId: verified.eventId, findingHash: "f".repeat(64) } };
  const response = await handle(request(body), [executor, "proactive"]);
  assert.equal(response.status, 503);
  assert.equal(called, false);
});
