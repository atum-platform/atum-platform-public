import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import {
  companyAIExecutionController,
  companyAIFundingExecutionController,
  companyAIStopNative,
} from "./company-ai-execution.ts";

const controller = "75000000-0000-4000-8000-000000000001";
const company = "75000000-0000-4000-8000-000000000002";
const channel = "75000000-0000-4000-8000-000000000003";
const agent = "75000000-0000-4000-8000-000000000004";
const executor = "75000000-0000-4000-8000-000000000005";
const requester = "75000000-0000-4000-8000-000000000006";
const task = "75000000-0000-4000-8000-000000000007";
const invocation = "75000000-0000-4000-8000-000000000008";
const reservation = "75000000-0000-4000-8000-000000000009";
const admission = "75000000-0000-4000-8000-000000000010";
const requestId = "75000000-0000-4000-8000-000000000011";
const bearer = "b".repeat(43);
const leaseToken = "l".repeat(64);
const scopeDigest = "c".repeat(64);
const credentialDigest = createHash("sha256").update(bearer, "utf8").digest("hex");

function request(body: unknown, headers: Record<string, string> = {}) {
  return new Request("https://api.test/company-ai", {
    method: "POST",
    headers: { authorization: `Bearer ${bearer}`, "x-atum-controller": controller,
      "content-type": "application/json", ...headers },
    body: JSON.stringify(body),
  });
}

const verified = {
  schemaVersion: 1, companyId: company, channelId: channel,
  roomId: "!company:company-ai.test", eventId: "$mention:company-ai.test",
  threadRootEventId: "$root:company-ai.test", inReplyToEventId: null,
  senderPrincipal: requester, senderMemberRef: "A".repeat(43), senderUserId: "@member:company-ai.test",
  agentPrincipal: agent, agentUserId: "@cos:company-ai.test", relation: "thread",
  eventType: "m.room.message", messageType: "m.text", original: true, mentionedAgent: true,
  requesterMembershipEpoch: 3, channelAdmissionGeneration: 5,
  authorityGeneration: 8, channelGeneration: 4, observedStreamPosition: 100, factsStreamPosition: 100,
} as const;

test("intake re-fetches trusted event facts and never accepts them from the controller body", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const reads: unknown[] = [];
  const handle = companyAIExecutionController(async (name, args) => {
    calls.push({ name, args });
    return { schemaVersion: 1, state: "queued", taskId: task, seq: 41 };
  }, { readCompanyAIEvent: async input => { reads.push(input); return verified; } }, () => true);
  const input = { schemaVersion: 1, requestId, executorId: executor,
    roomId: verified.roomId, eventId: verified.eventId };
  const response = await handle(request(input), ["intake"]);
  assert.equal(response.status, 200);
  assert.deepEqual(reads, [{ executorId: executor, roomId: verified.roomId, eventId: verified.eventId,
    controller, credentialDigest }]);
  assert.deepEqual(calls[0], { name: "company_ai_intake", args: {
    p_controller: controller, p_credential_digest: credentialDigest,
    p_input: input, p_verified_event: verified,
  } });

  const forged = await handle(request({ ...input, verifiedEvent: verified }), ["intake"]);
  assert.equal(forged.status, 400);
  assert.equal(reads.length, 1);
});

test("take reports stale recovery identity and refuses an inconsistent pair", async () => {
  const stale = { schemaVersion: 1, item: null, stale: [41], staleItems: [
    { seq: 41, taskId: task, state: "claimed", dispatched: false, hold: true, invocationId: invocation },
  ] };
  let calls = 0;
  const handle = companyAIExecutionController(async (name, args) => {
    calls += 1;
    assert.equal(name, "company_ai_agent");
    assert.deepEqual(args.p_input, { schemaVersion: 1, operation: "take", leaseToken });
    return stale;
  }, { readCompanyAIEvent: async () => verified }, () => true);
  const response = await handle(request({ schemaVersion: 1, operation: "take", leaseToken }), [executor, "agent"]);
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), stale);

  const inconsistent = companyAIExecutionController(async () => ({ ...stale,
    staleItems: [{ ...stale.staleItems[0], seq: 42 }] }),
  { readCompanyAIEvent: async () => verified }, () => true);
  const rejected = await inconsistent(request({ schemaVersion: 1, operation: "take", leaseToken }), [executor, "agent"]);
  assert.equal(rejected.status, 503);
  assert.equal(calls, 1);
});

test("stale recovery names only seq, task, lease and action before SQL", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = companyAIExecutionController(async (name, args) => {
    calls.push({ name, args });
    return { schemaVersion: 1, ok: true, action: "release", seq: 41, taskId: task,
      state: "cancelled", chargedMicroProtons: 0, releasedMicroProtons: 10317213000 };
  }, { readCompanyAIEvent: async () => verified }, () => true);
  const input = { schemaVersion: 1, operation: "recover", seq: 41, leaseToken, taskId: task, action: "release" };
  const response = await handle(request(input), [executor, "agent"]);
  assert.equal(response.status, 200);
  assert.deepEqual(calls[0], { name: "company_ai_agent", args: { p_controller: controller,
    p_credential_digest: credentialDigest, p_executor: executor, p_input: input } });
  const forged = await handle(request({ ...input, hold: true }), [executor, "agent"]);
  assert.equal(forged.status, 400);
  assert.equal(calls.length, 1);
});

test("funding exhaustion is an actionable 402 and does not become an empty dispatch", async () => {
  const handle = companyAIExecutionController(async name => {
    assert.equal(name, "company_ai_invocation");
    return { _error: "budget_exhausted" };
  }, { readCompanyAIEvent: async () => verified }, () => true);
  const response = await handle(request({ schemaVersion: 1, operation: "dispatch", taskId: task,
    leaseToken, invocationId: invocation }), [executor, "invocations"]);
  assert.equal(response.status, 402);
  assert.deepEqual(await response.json(), { schemaVersion: 1, error: { code: "budget_exhausted" } });
});

test("company agent envelopes reject Personal silent occurrence commits before SQL", async () => {
  let calls = 0;
  const handle = companyAIExecutionController(async () => { calls++; return null; },
    { readCompanyAIEvent: async () => verified }, () => true);
  const response = await handle(request({ schemaVersion: 1, operation: "commit", seq: 41, leaseToken,
    leaseGeneration: 3, taskId: task, occurrenceId: invocation, outcome: "answered",
    usage: { computeSeconds: 90 }, expectedGeneration: 1, delivery: "silent" }), [executor, "agent"]);
  assert.equal(response.status, 400);
  assert.equal(calls, 0);
});

test("native Stop closes over the MAS actor and path task", async () => {
  const actor = { issuer: "https://company-ai.test", subject: "OWNER", principal: requester };
  let seen: unknown;
  const handle = companyAIStopNative(async (name, args) => {
    seen = { name, args };
    return { schemaVersion: 1, taskId: task, state: "cancelled" };
  }, () => true);
  const response = await handle(actor, new Request("https://api.test/stop", {
    method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({ schemaVersion: 1, requestId }),
  }), company, task);
  assert.equal(response.status, 200);
  assert.deepEqual(seen, { name: "company_ai_stop", args: { p_actor: requester, p_company: company,
    p_task: task, p_input: { schemaVersion: 1, requestId } } });
});

function companyReservation(state: "reserved" | "revoked" | "closed" = "reserved") {
  return { schemaVersion: 2, reservationId: reservation, companyId: company,
    payer: { kind: "company", companyId: company }, policyRevision: 1,
    ceilingMicroProtons: 10317213000, modelCeilingMicroProtons: 10317213000,
    computeSeconds: 120, state, chargedMicroProtons: state === "closed" ? 3000000000 : null,
    scopeKind: "company_channel", requesterPrincipal: requester, requesterMembershipEpoch: 3,
    channelId: channel, channelAdmissionGeneration: 5, taskId: task, agentPrincipal: agent,
    authorityGeneration: 8, channelGeneration: 4, sourceGeneration: 2,
    publicationScopeDigest: scopeDigest, cloudAdmissionReservationId: admission } as const;
}

test("reserve names only task and bounds; payer and scope remain server-derived", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handle = companyAIFundingExecutionController(async (name, args) => {
    calls.push({ name, args }); return companyReservation();
  }, () => true);
  const input = { schemaVersion: 2, taskId: task, modelCeilingMicroProtons: 10317213000, computeSeconds: 120 };
  const response = await handle(request(input), ["funding", "reserve"]);
  assert.equal(response.status, 200);
  assert.deepEqual(calls[0], { name: "company_funding_reserve_v2", args: {
    p_controller: controller, p_credential_digest: credentialDigest,
    p_task: task, p_model_ceiling: 10317213000, p_compute_seconds: 120,
  } });
  const forged = await handle(request({ ...input, companyId: company }), ["funding", "reserve"]);
  assert.equal(forged.status, 400);
});

test("reserve and check preserve the full model-plus-compute hold", async () => {
  for (const state of ["reserved", "revoked", "closed"] as const) {
    const value = { ...companyReservation(state), modelCeilingMicroProtons: 20_000_000_000,
      ceilingMicroProtons: 21_158_978_082, computeSeconds: 1800 };
    const handle = companyAIFundingExecutionController(async () => value, () => true);
    for (const [operation, input] of [
      ["reserve", { schemaVersion: 2, taskId: task, modelCeilingMicroProtons: value.modelCeilingMicroProtons,
        computeSeconds: value.computeSeconds }],
      ["check", { schemaVersion: 2, reservationId: reservation }],
    ] as const) {
      const response = await handle(request(input), ["funding", operation]);
      assert.equal(response.status, 200);
      assert.deepEqual(await response.json(), value);
    }
  }
});

test("check exposes revoked authority and settlement preserves exact accounting", async () => {
  const handle = companyAIFundingExecutionController(async (name, args) => {
    if (name === "company_funding_check_v2") {
      assert.deepEqual(args, { p_controller: controller, p_credential_digest: credentialDigest, p_reservation: reservation });
      return companyReservation("revoked");
    }
    assert.equal(name, "company_funding_settle_v2");
    assert.deepEqual(args, { p_controller: controller, p_credential_digest: credentialDigest, p_reservation: reservation,
      p_receipts: [{ requestKey: "model-1", alias: "default", state: "known", chargedMicroProtons: 3000000000 }],
      p_compute_seconds: 90, p_key: "settle-1" });
    return { schemaVersion: 2, reservationId: reservation, state: "closed",
      chargedMicroProtons: 3000000000, releasedMicroProtons: 7317213000 };
  }, () => true);
  const checked = await handle(request({ schemaVersion: 2, reservationId: reservation }), ["funding", "check"]);
  assert.equal(checked.status, 200);
  assert.equal((await checked.json() as { state: string }).state, "revoked");
  const settled = await handle(request({ schemaVersion: 2, reservationId: reservation,
    receipts: [{ requestKey: "model-1", alias: "default", state: "known", chargedMicroProtons: 3000000000 }],
    computeSeconds: 90, idempotencyKey: "settle-1" }), ["funding", "settle"]);
  assert.equal(settled.status, 200);
  assert.deepEqual(await settled.json(), { schemaVersion: 2, reservationId: reservation, state: "closed",
    chargedMicroProtons: 3000000000, releasedMicroProtons: 7317213000 });
});

test("mixed browser authority and client payer selectors fail before effect RPCs", async () => {
  let calls = 0;
  const handle = companyAIFundingExecutionController(async () => { calls++; return null; }, () => true);
  const response = await handle(request({ schemaVersion: 2, taskId: task,
    modelCeilingMicroProtons: 10317213000, computeSeconds: 120 }, { "x-atum-payer": company }),
  ["funding", "reserve"]);
  assert.equal(response.status, 400);
  assert.equal(calls, 0);
});

test("all funding operations forward controller identity and preserve SQL denial", async () => {
  const handle = companyAIFundingExecutionController(async (_name, args) => {
    assert.equal(args.p_controller, controller);
    assert.equal(args.p_credential_digest, credentialDigest);
    throw { _error: "denied" };
  }, () => true);
  for (const [operation, input] of [
    ["reserve", { schemaVersion: 2, taskId: task, modelCeilingMicroProtons: 10317213000, computeSeconds: 120 }],
    ["check", { schemaVersion: 2, reservationId: reservation }],
    ["settle", { schemaVersion: 2, reservationId: reservation, receipts: [], computeSeconds: 0, idempotencyKey: "denied" }],
  ] as const) {
    assert.equal((await handle(request(input), ["funding", operation])).status, 403);
  }
});
