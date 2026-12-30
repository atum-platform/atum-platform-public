import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";

import {
  buildOwnerDmWelcomeMessage,
  companyOnboardingController,
  companyOwnerDmOnboardingController,
  companyOwnerDmOnboardingNative,
  parseClaimResponse,
  parseOnboardingStatusView,
  runCompanyOwnerDmOnboardingPass,
  sha256Utf8,
  type CompanyOwnerDmOnboardingClaimItem,
  type CompanyOwnerDmOnboardingMatrixPort,
  type MatrixOnboardingEvent,
} from "./company-onboarding.ts";

const CONTROLLER = "77000000-0000-4000-8000-000000000001";
const INTENT_ID = "77000000-0000-4000-8000-000000000002";
const LEASE_ID = "77000000-0000-4000-8000-000000000003";
const COMPANY_ID = "77000000-0000-4000-8000-000000000004";
const CHANNEL_ID = "77000000-0000-4000-8000-000000000005";
const AGENT_ID = "77000000-0000-4000-8000-000000000006";
const EXECUTOR_ID = "77000000-0000-4000-8000-000000000007";
const OWNER_ID = "77000000-0000-4000-8000-000000000008";
const INCARNATION_ID = "77000000-0000-4000-8000-000000000009";
const ROOM_KEY = "77000000-0000-4000-8000-000000000010";
const REQUEST_ID = "77000000-0000-4000-8000-000000000011";
const ROOM_ID = "!owner-dm:s4.test";
const AGENT_USER = "@cos_acme:s4.test";
const OWNER_USER = "@alice:s4.test";
const OTHER_USER = "@bob:s4.test";
const TXN_ID = `atum-cos-welcome-${INTENT_ID.replace(/-/gu, "")}`;
const BEARER = "c".repeat(43);
const DIGEST = createHash("sha256").update(BEARER, "utf8").digest("hex");

function claimItem(overrides: Partial<CompanyOwnerDmOnboardingClaimItem> = {}): CompanyOwnerDmOnboardingClaimItem {
  return {
    schemaVersion: 1,
    intentId: INTENT_ID,
    leaseId: LEASE_ID,
    leaseExpiresAt: "2026-12-23T01:00:00.000000Z",
    action: "send_welcome",
    state: "claimed",
    attemptCount: 1,
    companyId: COMPANY_ID,
    companyDisplayName: "Acme Labs",
    defaultChannelId: CHANNEL_ID,
    agentPrincipal: AGENT_ID,
    executorId: EXECUTOR_ID,
    agentUserId: AGENT_USER,
    botDisplayName: "Evelyn",
    createdByPrincipal: OWNER_ID,
    targetOwnerPrincipal: OWNER_ID,
    ownerUserId: OWNER_USER,
    targetAdmissionEpoch: 1,
    targetMembershipIncarnation: INCARNATION_ID,
    adoptionState: "adopted",
    multiRoomEligible: true,
    dmRoomStatus: "open",
    dmOperationId: null,
    roomKey: ROOM_KEY,
    roomId: ROOM_ID,
    locale: "en",
    transactionId: TXN_ID,
    payloadBody: null,
    payloadSha256: null,
    sendStartedAt: null,
    hasEarlyUserTurn: false,
    setupStatus: {
      memberCount: 1,
      needsInvites: true,
      baseMacReady: false,
      walletBalanceMicroProtons: 0,
      funded: false,
    },
    ...overrides,
  };
}

test("deterministic bilingual welcome copy supports zero-balance companies with trusted setup guidance", () => {
  const en = buildOwnerDmWelcomeMessage({
    locale: "en",
    botDisplayName: "Evelyn",
    companyDisplayName: "Acme Labs",
    setupStatus: { needsInvites: true, baseMacReady: false, funded: false },
  });
  assert.match(en.body, /Evelyn/u);
  assert.match(en.body, /Acme Labs/u);
  assert.match(en.body, /focused on right now\?/u);
  assert.match(en.body, /invite your teammates/u);
  assert.match(en.body, /Base Mac/u);
  assert.match(en.body, /no balance yet/u);
  assert.equal(en.sha256, sha256Utf8(en.body));

  const vi = buildOwnerDmWelcomeMessage({
    locale: "vi",
    botDisplayName: "Evelyn",
    companyDisplayName: "Acme Labs",
    setupStatus: { needsInvites: false, baseMacReady: true, funded: true },
  });
  assert.match(vi.body, /Chào bạn, mình là Evelyn của Acme Labs/u);
  assert.match(vi.body, /tập trung vào việc gì/u);
  assert.doesNotMatch(vi.body, /mời thêm đồng đội/u);
  assert.doesNotMatch(vi.body, /Base Mac/u);
  assert.doesNotMatch(vi.body, /chưa có số dư/u);
  assert.equal(vi.sha256, sha256Utf8(vi.body));
});

function ownerStatus() {
  return {
    schemaVersion: 1,
    companyId: COMPANY_ID,
    eligible: true,
    held: false,
    isOwner: true,
    convergenceState: "ready",
    intentState: "published",
    adoptionState: "adopted",
    dmState: "open",
    roomId: ROOM_ID,
    agentUserId: AGENT_USER,
    agentDisplayName: "Evelyn",
    greetingState: "published",
    firstRunCompleted: true,
    canRetry: false,
    setupHints: { memberCount: 1, needsInvites: true, baseMacReady: false, funded: false },
  };
}

test("the owner needs reply setup only without either a funded wallet or a ready Mac", () => {
  for (const locale of ["en", "vi"] as const) {
    for (const baseMacReady of [false, true]) for (const funded of [false, true]) {
      const input = { locale, botDisplayName: "Evelyn", companyDisplayName: "Acme Labs",
        setupStatus: { needsInvites: true, baseMacReady, funded } };
      const { body, sha256 } = buildOwnerDmWelcomeMessage(input);
      assert.equal(sha256, sha256Utf8(body));
      assert.match(body, /invite your teammates|mời thêm đồng đội/u);
      assert.equal((body.match(/Base Mac/gu) ?? []).length, !baseMacReady && !funded ? 1 : 0);
      assert.equal(/no balance yet|chưa có số dư/u.test(body), !baseMacReady && !funded);
      if (!baseMacReady && !funded) {
        const walletOnly = buildOwnerDmWelcomeMessage({ ...input, offerBaseMac: false });
        assert.doesNotMatch(walletOnly.body, /Base Mac/u);
        assert.match(walletOnly.body, /no balance yet|chưa có số dư/u);
      }
    }
  }
});

test("claim and status both stop reporting a linked Mac during a rollout pause", t => {
  const previous = process.env;
  t.after(() => { process.env = previous; });
  const item = claimItem();
  item.setupStatus.baseMacReady = true;
  const status = ownerStatus();
  status.setupHints.baseMacReady = true;
  for (const runtime of [false, true]) for (const enabled of [false, true]) {
    process.env = { ...previous, ATUM_COMPANY_S2_RUNTIME_ENABLED: String(runtime),
      ATUM_COMPANY_BASE_MAC_ENABLED: String(enabled) };
    const claim = parseClaimResponse({ schemaVersion: 1, items: [item] }).items[0]!;
    assert.equal(claim.setupStatus.baseMacReady, runtime && enabled);
    assert.equal(parseOnboardingStatusView(status, COMPANY_ID).setupHints?.baseMacReady, runtime && enabled);
  }
});

test("worker resumes S2 adoption and S1 DM bootstrap before sending welcome", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  let adoptionResumed = 0;
  let dmBootstrapped = 0;

  const matrix: CompanyOwnerDmOnboardingMatrixPort = {
    async roomJoinedMembers() { throw new Error("must not query Matrix before room is open"); },
    async findByTransactionId() { throw new Error("must not search before send"); },
    async sendText() { throw new Error("must not send before room is open"); },
    async readEvent() { throw new Error("must not readback before send"); },
  };

  // Pass 1: adopt_s2
  const outcomes1 = await runCompanyOwnerDmOnboardingPass({
    workerId: "worker-s4-1",
    rpc: async (name, args) => {
      calls.push({ name, args });
      if (name === "company_owner_dm_onboarding_claim") {
        return { schemaVersion: 1, items: [claimItem({ action: "adopt_s2", multiRoomEligible: false, roomId: null, roomKey: null })] };
      }
      return { schemaVersion: 1, intentId: INTENT_ID, state: "pending", suppressionReason: null, lastError: null };
    },
    matrix,
    resumeAdoption: async () => { adoptionResumed += 1; return { adopted: true, detail: "adopted" }; },
    bootstrapOwnerDm: async () => { dmBootstrapped += 1; return { roomReady: false }; },
  });
  assert.equal(adoptionResumed, 1);
  assert.equal(dmBootstrapped, 0);
  assert.equal(outcomes1[0]?.result, "deferred_adoption");

  // Pass 2: bootstrap_owner_dm
  const outcomes2 = await runCompanyOwnerDmOnboardingPass({
    workerId: "worker-s4-1",
    rpc: async (name, args) => {
      calls.push({ name, args });
      if (name === "company_owner_dm_onboarding_claim") {
        return { schemaVersion: 1, items: [claimItem({ action: "bootstrap_owner_dm", dmRoomStatus: "pending" })] };
      }
      return { schemaVersion: 1, intentId: INTENT_ID, state: "pending", suppressionReason: null, lastError: null };
    },
    matrix,
    resumeAdoption: async () => { adoptionResumed += 1; return { adopted: true }; },
    bootstrapOwnerDm: async () => { dmBootstrapped += 1; return { roomReady: true, detail: "opened" }; },
  });
  assert.equal(adoptionResumed, 1);
  assert.equal(dmBootstrapped, 1);
  assert.equal(outcomes2[0]?.result, "deferred_dm_bootstrap");
});

test("worker verifies exact joined audience, freezes immutable payload, sends with stable txnId, verifies readback, and preserves early user turn", async () => {
  const rpcCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const sentMessages: Array<{ roomId: string; transactionId: string; body: string }> = [];
  let storedEvent: MatrixOnboardingEvent | null = null;

  const matrix: CompanyOwnerDmOnboardingMatrixPort = {
    async roomJoinedMembers() { return [OWNER_USER, AGENT_USER]; },
    async findByTransactionId() { return null; },
    async sendText(params) {
      sentMessages.push({ roomId: params.roomId, transactionId: params.transactionId, body: params.body });
      storedEvent = {
        eventId: "$welcome-s4-001:s4.test",
        roomId: params.roomId,
        sender: params.agentUserId,
        type: "m.room.message",
        body: params.body,
        transactionId: params.transactionId,
      };
      return { eventId: storedEvent.eventId };
    },
    async readEvent(_roomId, eventId) {
      return storedEvent && storedEvent.eventId === eventId ? storedEvent : null;
    },
    async hasInboundHumanTurn() { return true; },
  };

  const outcomes = await runCompanyOwnerDmOnboardingPass({
    workerId: "worker-s4-1",
    rpc: async (name, args) => {
      rpcCalls.push({ name, args });
      if (name === "company_owner_dm_onboarding_claim") {
        return { schemaVersion: 1, items: [claimItem({ hasEarlyUserTurn: true })] };
      }
      if (name === "company_owner_dm_onboarding_mark_publishing") {
        return { schemaVersion: 1, intentId: INTENT_ID, state: "publishing",
          roomId: ROOM_ID, roomKey: ROOM_KEY, transactionId: TXN_ID, agentUserId: AGENT_USER,
          ownerUserId: OWNER_USER, membershipIncarnation: INCARNATION_ID, payloadSha256: args.p_payload_sha256 };
      }
      if (name === "company_owner_dm_onboarding_complete") {
        assert.equal(args.p_readback_verified, true);
        assert.equal(args.p_transaction_id, TXN_ID);
        assert.equal(args.p_event_id, "$welcome-s4-001:s4.test");
        return { schemaVersion: 1, intentId: INTENT_ID, state: "published", duplicate: false };
      }
      throw new Error(`unexpected rpc ${name}`);
    },
    matrix,
    resumeAdoption: async () => ({ adopted: true }),
    bootstrapOwnerDm: async () => ({ roomReady: true }),
  });

  assert.equal(outcomes.length, 1);
  assert.equal(outcomes[0]?.result, "published");
  assert.equal(outcomes[0]?.eventId, "$welcome-s4-001:s4.test");
  assert.equal(outcomes[0]?.earlyUserTurnObserved, true);
  assert.equal(sentMessages.length, 1);
  assert.equal(sentMessages[0]?.transactionId, TXN_ID);
  assert.deepEqual(rpcCalls.map(c => c.name), [
    "company_owner_dm_onboarding_claim",
    "company_owner_dm_onboarding_mark_publishing",
    "company_owner_dm_onboarding_complete",
  ]);
});

test("ambiguous-send recovery completes from verified readback across session rotation with ZERO duplicate sends", async () => {
  const frozen = buildOwnerDmWelcomeMessage({
    locale: "en",
    botDisplayName: "Evelyn",
    companyDisplayName: "Acme Labs",
    setupStatus: { needsInvites: true, baseMacReady: false, funded: false },
  });
  let sendCount = 0;
  let completedEventId: string | null = null;

  const matrix: CompanyOwnerDmOnboardingMatrixPort = {
    async roomJoinedMembers() { return [OWNER_USER, AGENT_USER]; },
    async findByTransactionId(roomId, senderUserId, transactionId, payloadSha256) {
      assert.equal(roomId, ROOM_ID);
      assert.equal(senderUserId, AGENT_USER);
      assert.equal(transactionId, TXN_ID);
      assert.equal(payloadSha256, frozen.sha256);
      return {
        eventId: "$prior-session-event:s4.test",
        roomId,
        sender: senderUserId,
        type: "m.room.message",
        body: frozen.body,
        intentId: INTENT_ID,
        transactionId: null, // simulated stripped unsigned txnId after Matrix session rotation
      };
    },
    async sendText() {
      sendCount += 1;
      return { eventId: "$must-not-send" };
    },
    async readEvent(_roomId, eventId) {
      assert.equal(eventId, "$prior-session-event:s4.test");
      return {
        eventId,
        roomId: ROOM_ID,
        sender: AGENT_USER,
        type: "m.room.message",
        body: frozen.body,
        intentId: INTENT_ID,
      };
    },
  };

  const outcomes = await runCompanyOwnerDmOnboardingPass({
    workerId: "worker-s4-recovery",
    rpc: async (name, args) => {
      if (name === "company_owner_dm_onboarding_claim") {
        return {
          schemaVersion: 1,
          items: [claimItem({
            action: "recover_send",
            state: "publishing",
            attemptCount: 2,
            payloadBody: frozen.body,
            payloadSha256: frozen.sha256,
            sendStartedAt: "2026-12-23T00:58:00.000000Z",
          })],
        };
      }
      if (name === "company_owner_dm_onboarding_complete") {
        completedEventId = String(args.p_event_id);
        return { schemaVersion: 1, intentId: INTENT_ID, state: "published", duplicate: false };
      }
      throw new Error(`unexpected rpc ${name}`);
    },
    matrix,
    resumeAdoption: async () => ({ adopted: true }),
    bootstrapOwnerDm: async () => ({ roomReady: true }),
  });

  assert.equal(sendCount, 0);
  assert.equal(completedEventId, "$prior-session-event:s4.test");
  assert.equal(outcomes[0]?.result, "recovered_published");
});

test("a recovery candidate with inconclusive or mismatched readback never permits another send", async () => {
  const body = "Frozen welcome";
  const prior = { eventId: "$prior", roomId: ROOM_ID, sender: AGENT_USER, type: "m.room.message", body,
    intentId: INTENT_ID };
  for (const readback of [null, { ...prior, eventId: "$other" }, { ...prior, intentId: REQUEST_ID },
    { ...prior, transactionId: "other" }, { ...prior, intentId: null }]) {
    const calls: string[] = [];
    const [outcome] = await runCompanyOwnerDmOnboardingPass({
      workerId: "recovery",
      rpc: async (name) => {
        calls.push(name);
        return { schemaVersion: 1, items: [claimItem({ action: "recover_send", state: "publishing",
          payloadBody: body, payloadSha256: sha256Utf8(body) })] };
      },
      matrix: {
        async findByTransactionId() { return prior; },
        async readEvent() { return readback; },
        async roomJoinedMembers() { calls.push("audience"); return [OWNER_USER, AGENT_USER]; },
        async sendText() { calls.push("send"); return { eventId: "$duplicate" }; },
      },
      resumeAdoption: async () => ({ adopted: true }),
      bootstrapOwnerDm: async () => ({ roomReady: true }),
    });
    assert.equal(outcome?.result, "deferred_retry");
    assert.deepEqual(calls, ["company_owner_dm_onboarding_claim", "company_owner_dm_onboarding_release"]);
  }
});

test("worker refuses send on joined audience mismatch or unverified readback without completing", async () => {
  let sent = 0;
  let completed = 0;
  let releasedReason: string | null = null;

  // Case 1: extra user joined room -> must defer without sending!
  const outcomesAudience = await runCompanyOwnerDmOnboardingPass({
    workerId: "worker-s4-1",
    rpc: async (name, args) => {
      if (name === "company_owner_dm_onboarding_claim") {
        return { schemaVersion: 1, items: [claimItem()] };
      }
      if (name === "company_owner_dm_onboarding_release") {
        releasedReason = String(args.p_reason);
        return { schemaVersion: 1, intentId: INTENT_ID, state: "pending" };
      }
      completed += 1;
      return {};
    },
    matrix: {
      async roomJoinedMembers() { return [OWNER_USER, AGENT_USER, OTHER_USER]; },
      async findByTransactionId() { return null; },
      async sendText() { sent += 1; return { eventId: "$bad" }; },
      async readEvent() { return null; },
    },
    resumeAdoption: async () => ({ adopted: true }),
    bootstrapOwnerDm: async () => ({ roomReady: true }),
  });
  assert.equal(sent, 0);
  assert.equal(completed, 0);
  assert.equal(releasedReason, "audience_mismatch");
  assert.equal(outcomesAudience[0]?.result, "deferred_audience_mismatch");

  // Case 2: readback returns mismatched body -> must NOT complete, releases for recovery!
  releasedReason = null;
  const outcomesReadback = await runCompanyOwnerDmOnboardingPass({
    workerId: "worker-s4-1",
    rpc: async (name, args) => {
      if (name === "company_owner_dm_onboarding_claim") return { schemaVersion: 1, items: [claimItem()] };
      if (name === "company_owner_dm_onboarding_mark_publishing") return { schemaVersion: 1, intentId: INTENT_ID, state: "publishing",
          roomId: ROOM_ID, roomKey: ROOM_KEY, transactionId: TXN_ID, agentUserId: AGENT_USER,
          ownerUserId: OWNER_USER, membershipIncarnation: INCARNATION_ID, payloadSha256: args.p_payload_sha256 };
      if (name === "company_owner_dm_onboarding_release") {
        releasedReason = String(args.p_reason);
        return { schemaVersion: 1, intentId: INTENT_ID, state: "publishing" };
      }
      completed += 1;
      return {};
    },
    matrix: {
      async roomJoinedMembers() { return [OWNER_USER, AGENT_USER]; },
      async findByTransactionId() { return null; },
      async sendText() { return { eventId: "$evt-tampered:s4.test" }; },
      async readEvent() {
        return {
          eventId: "$evt-tampered:s4.test",
          roomId: ROOM_ID,
          sender: AGENT_USER,
          type: "m.room.message",
          body: "tampered body",
        };
      },
    },
    resumeAdoption: async () => ({ adopted: true }),
    bootstrapOwnerDm: async () => ({ roomReady: true }),
  });
  assert.equal(completed, 0);
  assert.equal(releasedReason, "readback_unverified");
  assert.equal(outcomesReadback[0]?.result, "deferred_retry");
});

test("controller handler enforces strict auth, closed keys, payload digest binding, and delegates from companyOnboardingController", async () => {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const welcome = buildOwnerDmWelcomeMessage({
    locale: "en",
    botDisplayName: "Evelyn",
    companyDisplayName: "Acme Labs",
    setupStatus: { needsInvites: true, baseMacReady: false, funded: false },
  });
  const rpc = async (name: string, args: Record<string, unknown>) => {
    calls.push({ name, args });
    if (args.p_operation === "claim") return { schemaVersion: 1, items: [claimItem()] };
    return { schemaVersion: 1, ok: true };
  };
  const handler = companyOnboardingController(rpc, () => true);

  const req = (op: string, body: unknown, headers: Record<string, string> = {}) =>
    new Request(`https://api.test/company-ai/onboarding-owner-dm/${op}`, {
      method: "POST",
      headers: {
        authorization: `Bearer ${BEARER}`,
        "x-atum-controller": CONTROLLER,
        "content-type": "application/json",
        ...headers,
      },
      body: JSON.stringify(body),
    });

  // Valid claim via companyOnboardingController dispatch
  const claimRes = await handler(req("claim", { schemaVersion: 1, limit: 10 }), ["onboarding-owner-dm", "claim"]);
  assert.equal(claimRes.status, 200);
  assert.equal(calls[0]?.name, "company_owner_dm_onboarding_controller");
  assert.equal(calls[0]?.args.p_credential_digest, DIGEST);

  // Valid mark-publishing & complete
  const mpRes = await handler(req("mark-publishing", {
    schemaVersion: 1,
    intentId: INTENT_ID,
    leaseId: LEASE_ID,
    roomKey: ROOM_KEY,
    roomId: ROOM_ID,
    payloadBody: welcome.body,
    payloadSha256: welcome.sha256,
    joinedUserIds: [OWNER_USER, AGENT_USER],
  }), ["onboarding-owner-dm", "mark-publishing"]);
  assert.equal(mpRes.status, 200);

  // Negative: forged header, extra key, mismatched payload sha256, readbackVerified=false, disabled
  const s4Only = companyOwnerDmOnboardingController(rpc, () => true);
  assert.equal((await s4Only(req("claim", { schemaVersion: 1 }, { "x-atum-owner": OWNER_ID }), ["onboarding-owner-dm", "claim"])).status, 403);
  assert.equal((await s4Only(req("claim", { schemaVersion: 1, extra: true }), ["onboarding-owner-dm", "claim"])).status, 400);
  assert.equal((await s4Only(req("mark-publishing", {
    schemaVersion: 1, intentId: INTENT_ID, leaseId: LEASE_ID, roomKey: ROOM_KEY, roomId: ROOM_ID,
    payloadBody: welcome.body, payloadSha256: "0".repeat(64), joinedUserIds: [OWNER_USER, AGENT_USER],
  }), ["onboarding-owner-dm", "mark-publishing"])).status, 400);
  assert.equal((await s4Only(req("complete", {
    schemaVersion: 1, intentId: INTENT_ID, leaseId: LEASE_ID, transactionId: TXN_ID, roomId: ROOM_ID,
    eventId: "$e:s4.test", senderUserId: AGENT_USER, payloadSha256: welcome.sha256, readbackVerified: false,
  }), ["onboarding-owner-dm", "complete"])).status, 400);
  const disabled = companyOwnerDmOnboardingController(rpc, () => false);
  assert.equal((await disabled(req("claim", { schemaVersion: 1 }), ["onboarding-owner-dm", "claim"])).status, 503);
});

test("native owner status & retry handler projects convergence read-only and rejects invalid retry payloads", async () => {
  const statusPayload = ownerStatus();
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const handler = companyOwnerDmOnboardingNative(async (name, args) => {
    calls.push({ name, args });
    return statusPayload;
  }, () => true);
  const actor = {
    principal: OWNER_ID,
    issuer: "https://auth.s4.test/",
    subject: "mas-owner-1",
    matrixUser: OWNER_USER,
  };

  const getRes = await handler(
    actor,
    new Request(`https://api.test/api/matrix/v1/companies/${COMPANY_ID}/onboarding`, { method: "GET" }),
    COMPANY_ID,
    "onboarding-status",
  );
  assert.equal(getRes.status, 200);
  assert.deepEqual(await getRes.json(), statusPayload);
  assert.deepEqual(calls[0], {
    name: "company_owner_dm_onboarding_status",
    args: { p_actor: OWNER_ID, p_company: COMPANY_ID },
  });

  const retryRes = await handler(
    actor,
    new Request(`https://api.test/api/matrix/v1/companies/${COMPANY_ID}/onboarding`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ schemaVersion: 1, requestId: REQUEST_ID, action: "retry" }),
    }),
    COMPANY_ID,
    "onboarding-retry",
  );
  assert.equal(retryRes.status, 200);
  assert.deepEqual(calls[1], {
    name: "company_owner_dm_onboarding_retry",
    args: { p_actor: OWNER_ID, p_company: COMPANY_ID, p_request_id: REQUEST_ID },
  });

  // Negative: extra key, wrong action, query string, wrong companyId
  const badRetry = await handler(
    actor,
    new Request(`https://api.test/api/matrix/v1/companies/${COMPANY_ID}/onboarding`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ schemaVersion: 1, requestId: REQUEST_ID, action: "retry", companyId: COMPANY_ID }),
    }),
    COMPANY_ID,
    "onboarding-retry",
  );
  assert.equal(badRetry.status, 400);

  const badQuery = await handler(
    actor,
    new Request(`https://api.test/api/matrix/v1/companies/${COMPANY_ID}/onboarding?extra=1`, { method: "GET" }),
    COMPANY_ID,
    "onboarding-status",
  );
  assert.equal(badQuery.status, 400);
});
