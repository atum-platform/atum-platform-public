import assert from "node:assert/strict";
import test from "node:test";
import { CompanyAIHandlerError } from "./company-ai-identity.ts";
import { companyPrivateCosController } from "./company-private-cos-controller.ts";
import { companyPrivateCosEventReader } from "./company-private-cos-event.ts";
import { MatrixAuthorityError, unavailable, type MatrixDiagnostics } from "./matrix-authority.ts";

const controller = "37700000-0000-4000-8000-000000000010";
const executor = "37700000-0000-4000-8000-000000000011";
const token = "A".repeat(43);
const events = { room: async () => ({}), read: async () => ({}), welcome: async () => ({}) };
function request(path: string, method = "GET", body?: unknown, extra: Record<string, string> = {}) {
  return new Request(`https://atum.invalid/api/matrix/v1/cloud/controller/company-private-cos/${path}`, {
    method, headers: { authorization: `Bearer ${token}`, "x-atum-controller": controller,
      ...(body === undefined ? {} : { "content-type": "application/json" }), ...extra },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
}

test("capability endpoint is public when enabled and 404 when disabled", async () => {
  const enabled = companyPrivateCosController(async () => assert.fail("RPC must not run"), events, () => true);
  const live = await enabled(new Request("https://atum.invalid/api/matrix/v1/cloud/controller/company-private-cos"), []);
  assert.equal(live.status, 200);
  assert.equal((await live.json()).profile, "atum.company-private-cos/1.3");
  const disabled = companyPrivateCosController(async () => assert.fail("RPC must not run"), events, () => false);
  assert.equal((await disabled(new Request("https://atum.invalid/api/matrix/v1/cloud/controller/company-private-cos"), [])).status, 404);
});

test("work derives the controller and exposes only bounded contract rows", async () => {
  const handle = companyPrivateCosController(async (name, args) => {
    assert.equal(name, "company_private_cos_work");
    assert.equal(args.p_controller, controller);
    assert.equal(typeof args.p_credential_digest, "string");
    return { schemaVersion: 1, items: [], purge: [], nextCursor: null };
  }, events, () => true);
  assert.equal((await handle(request("work"), ["work"])).status, 200);
});

test("controller exact paths reject owner selectors and near misses before RPC", async () => {
  let calls = 0;
  const handle = companyPrivateCosController(async () => { calls += 1; return {}; }, events, () => true);
  const body = { requestId: "37700000-0000-4000-8000-000000000012", operation: "ready",
    memberPrincipal: "37700000-0000-4000-8000-000000000013" };
  assert.equal((await handle(request(`executors/${executor}/custody`, "POST", body),
    ["executors", executor, "custody"])).status, 400);
  assert.equal((await handle(request(`executors/${executor}/unknown`, "POST", {}),
    ["executors", executor, "unknown"])).status, 400);
  assert.equal(calls, 0);
});

test("controller operation never accepts browser or native identity headers", async () => {
  const handle = companyPrivateCosController(async () => assert.fail("RPC must not run"), events, () => true);
  const response = await handle(request(`executors/${executor}/stop`, "POST",
    { requestId: "37700000-0000-4000-8000-000000000014" }, { "x-atum-member": executor }),
  ["executors", executor, "stop"]);
  assert.equal(response.status, 400);
});

test("erasure forwards only the scoped home request to platform authority",async()=>{
  const incarnation="37700000-0000-4000-8000-000000000015",home="37700000-0000-4000-8000-000000000016";
  const requestId="37700000-0000-4000-8000-000000000017",erasureId="37700000-0000-4000-8000-000000000018";
  const handle=companyPrivateCosController(async(name,args)=>{
    assert.equal(name,"company_private_cos_controller");assert.equal(args.p_resource,"erasure");
    assert.deepEqual(args.p_input,{schemaVersion:1,requestId,operation:"observe",membershipIncarnation:incarnation,homeId:home});
    return {schemaVersion:1,requestId,executorId:executor,resource:"erasure",accepted:true,
      membershipIncarnation:incarnation,homeId:home,erasureId,state:"authorized",localCleanup:"required",
      writeFence:"required",localCleanupAt:null,backupExpectedAt:null,backupHealth:null,pendingSnapshots:null,
      nextCheckAt:"2026-11-03T00:00:00.000Z",eraseEpoch:null};
  },events,()=>true);
  const response=await handle(request(`executors/${executor}/erasure`,"POST",
    {schemaVersion:1,requestId,operation:"observe",membershipIncarnation:incarnation,homeId:home}),
  ["executors",executor,"erasure"]);
  assert.equal(response.status,200);assert.equal((await response.json()).erasureId,erasureId);
});

test('private CoS binding tolerates unavailable profile read-back and paused null handle',async()=>{
 let profileReads=0;let bound=false;
 const handle=companyPrivateCosController(async(name,args)=>{
  assert.equal(name,'company_private_cos_identity_bound_named');
  assert.equal(args.p_display_name,'Chief of Staff');bound=true;
  return {schemaVersion:1,state:'preparing',_handle:null};
 },events,()=>true,{issuer:'https://mas.test',agentUser:async()=>({id:'MAS',matrixUser:'@cos:test'}),
 session:async()=>null,userProfile:async()=>{profileReads++;throw Error('offline')}});
 const response=await handle(request(`executors/${executor}/room`,'POST',{schemaVersion:1,matrixUser:'@cos:test'}),['executors',executor,'room']);
 assert.equal(response.status,200);assert.equal(bound,true);assert.equal(profileReads,0);
});

test("greeting emits closed-enum phase diagnostics on 503 failures and preserves response shape verbatim", async () => {
  const secretRoom = "!secret-room:atum.test";
  const secretUser = "@alice-secret:atum.test";
  const requestId = "37700000-0000-4000-8000-000000000099";
  const greetingBody = { schemaVersion: 1, requestId };
  const validFacts = {
    schemaVersion: 1,
    companyId: "37700000-0000-4000-8000-000000000020",
    memberPrincipal: "37700000-0000-4000-8000-000000000021",
    membershipIncarnation: "37700000-0000-4000-8000-000000000022",
    executorId: executor,
    attemptId: "37700000-0000-4000-8000-000000000023",
    membershipEpoch: 1,
    authorityEpoch: 1,
    contextEpoch: 1,
    homeGeneration: 1,
    agentPrincipal: "37700000-0000-4000-8000-000000000024",
    agentUserId: "@agent-secret:atum.test",
    memberUserId: secretUser,
    managerUserId: "@manager-secret:atum.test",
    roomId: secretRoom,
    profileDigest: "a".repeat(64),
  };

  for (const scenario of [
    "feature_disabled",
    "room_facts_rpc",
    "room_facts_validate",
    "room_verify_synapse_not_configured",
    "room_verify_synapse_mas_unavailable",
    "room_verify_state_shape",
    "rpc_call",
    "response_validate",
  ] as const) {
    const diagnostics: Array<{ event: string; fields: Readonly<Record<string, string | boolean | number>> }> = [];
    const report: MatrixDiagnostics = (event, fields) => { diagnostics.push({ event, fields }); };
    const eventReader = companyPrivateCosEventReader({
      rpc: async () => {
        if (scenario === "room_facts_rpc") throw unavailable("store_unavailable");
        if (scenario === "room_facts_validate") return { schemaVersion: 1, broken: true };
        return validFacts;
      },
      synapse: {
        roomState: async () => {
          if (scenario === "room_verify_synapse_not_configured") throw unavailable("not_configured");
          if (scenario === "room_verify_synapse_mas_unavailable") throw new Error(`synapse down ${secretRoom} ${secretUser} ${token}`);
          if (scenario === "room_verify_state_shape") return { state: "not-an-array" };
          return { state: [] };
        },
        roomEvent: async () => null,
      },
      report,
    });
    const useDirectEvents = scenario === "rpc_call" || scenario === "response_validate";
    const handle = companyPrivateCosController(
      async () => {
        if (scenario === "rpc_call") throw new Error(`sql fail ${secretRoom} ${secretUser} ${token}`);
        if (scenario === "response_validate") return { schemaVersion: 1, unexpected: true };
        return {};
      },
      useDirectEvents ? events : eventReader,
      () => scenario !== "feature_disabled",
      undefined,
      report,
    );
    const response = await handle(
      request(`executors/${executor}/greeting`, "POST", greetingBody),
      ["executors", executor, "greeting"],
    );
    assert.equal(response.status, 503, scenario);
    assert.deepEqual(await response.json(), { schemaVersion: 1, error: { code: "unavailable" } }, scenario);

    const controllerEvent = diagnostics.find(entry => entry.event === "atum_private_cos_controller_failure");
    const expectedControllerPhase = scenario === "feature_disabled" ? "feature_disabled"
      : scenario === "rpc_call" ? "rpc_call"
      : scenario === "response_validate" ? "response_validate"
      : "room_verify";
    const expectedControllerReason = scenario === "room_facts_rpc" ? "store_unavailable"
      : scenario.startsWith("room_") ? "mas_unavailable"
      : "internal";
    assert.deepEqual(controllerEvent, {
      event: "atum_private_cos_controller_failure",
      fields: {
        route: "company-private-cos",
        operation: "greeting",
        phase: expectedControllerPhase,
        status: 503,
        code: "unavailable",
        reason: expectedControllerReason,
      },
    }, scenario);

    if (scenario.startsWith("room_")) {
      const eventDiag = diagnostics.find(entry => entry.event === "atum_private_cos_event_failure");
      const expectedEventPhase = scenario.startsWith("room_verify_synapse") ? "room_verify_synapse" : scenario;
      const expectedEventReason = scenario === "room_facts_rpc" ? "store_unavailable"
        : scenario === "room_verify_synapse_not_configured" ? "not_configured"
        : scenario === "room_verify_synapse_mas_unavailable" ? "internal"
        : "mas_unavailable";
      assert.deepEqual(eventDiag, {
        event: "atum_private_cos_event_failure",
        fields: {
          route: "company-private-cos",
          operation: "room",
          phase: expectedEventPhase,
          status: 503,
          reason: expectedEventReason,
        },
      }, scenario);
    }

    const serialized = JSON.stringify(diagnostics);
    assert.doesNotMatch(serialized, new RegExp(`${token}|${executor}|${controller}|secret-room|alice-secret|agent-secret|manager-secret|synapse down|sql fail`));
  }

  // 403 denial in room verification never emits a 503 diagnostic.
  const deniedDiagnostics: unknown[] = [];
  const deniedHandle = companyPrivateCosController(
    async () => assert.fail("RPC must not run"),
    { ...events, room: async () => { throw new MatrixAuthorityError(403); } },
    () => true,
    undefined,
    (event, fields) => { deniedDiagnostics.push({ event, fields }); },
  );
  const denied = await deniedHandle(
    request(`executors/${executor}/greeting`, "POST", greetingBody),
    ["executors", executor, "greeting"],
  );
  assert.equal(denied.status, 403);
  assert.deepEqual(await denied.json(), { schemaVersion: 1, error: { code: "denied" } });
  assert.deepEqual(deniedDiagnostics, []);
});

// REQ-TEAMSPACE-SLACK-UX-NAMED-BOT-01 P0 (0625 welcome repair).
const incarnation = "37700000-0000-4000-8000-000000000030";
const intentId = "37700000-0000-4000-8000-000000000031";
const bindingFacts = {
  schemaVersion: 1, companyId: "37700000-0000-4000-8000-000000000020",
  memberPrincipal: "37700000-0000-4000-8000-000000000021", membershipIncarnation: incarnation,
  executorId: executor, attemptId: "37700000-0000-4000-8000-000000000023", membershipEpoch: 1,
  authorityEpoch: 1, contextEpoch: 1, homeGeneration: 1,
  agentPrincipal: "37700000-0000-4000-8000-000000000024", agentUserId: "@agent-0625:atum.test",
  memberUserId: "@member-0625:atum.test", managerUserId: "@manager-0625:atum.test",
  roomId: "!private-0625:atum.test", profileDigest: "a".repeat(64),
};

test("greeting claim goes to the 0625 claim with the untouched request body", async () => {
  const body = { schemaVersion: 1, requestId: "37700000-0000-4000-8000-000000000032", membershipIncarnation: incarnation };
  const claimed = { schemaVersion: 1, requestId: body.requestId, executorId: executor, resource: "greeting",
    claimed: true, membershipIncarnation: incarnation, intentId, transactionId: "37700000-0000-4000-8000-000000000033" };
  const order: string[] = [];
  const diagnostics: unknown[] = [];
  let answer: Record<string, unknown> = claimed;
  const handle = companyPrivateCosController(async (name, args) => {
    order.push(name);
    assert.deepEqual(Object.keys(args).sort(), ["p_controller", "p_credential_digest", "p_executor", "p_input"]);
    assert.equal(args.p_executor, executor);
    assert.deepEqual(args.p_input, body);
    return answer;
  }, { ...events, room: async () => { order.push("room"); return {}; } }, () => true, undefined,
  (event, fields) => { diagnostics.push({ event, fields }); });
  const post = () => handle(request(`executors/${executor}/greeting`, "POST", body), ["executors", executor, "greeting"]);

  const first = await post();
  assert.equal(first.status, 200);
  assert.deepEqual(await first.json(), claimed);
  assert.deepEqual(order, ["room", "company_private_cos_greeting_claim"]);
  assert.deepEqual(diagnostics, []);

  // Device mismatch: the wire answer is the frozen not-claimed shape; the signal goes to diagnostics only.
  const notClaimed = { schemaVersion: 1, requestId: body.requestId, executorId: executor, resource: "greeting",
    claimed: false, membershipIncarnation: incarnation };
  answer = { ...notClaimed, _deviceMismatch: true };
  const mismatch = await post();
  assert.equal(mismatch.status, 200);
  assert.deepEqual(await mismatch.json(), notClaimed);
  assert.deepEqual(diagnostics, [{ event: "atum_private_cos_controller_failure", fields: {
    route: "company-private-cos", operation: "greeting", phase: "greeting_device_mismatch",
    status: 200, code: "not_claimed" } }]);
});

test("a welcome acknowledgement is recorded only through the exact-event read, with the facts beside the body", async () => {
  const body = { schemaVersion: 1, requestId: "37700000-0000-4000-8000-000000000034", membershipIncarnation: incarnation,
    intentId, publishedEventId: "$welcome-0625" };
  const accepted = { schemaVersion: 1, requestId: body.requestId, executorId: executor, resource: "published",
    accepted: true, intentId, publishedEventId: body.publishedEventId };
  const facts = { schemaVersion: 1, roomId: bindingFacts.roomId, eventId: body.publishedEventId };
  const order: string[] = [];
  let verified: unknown = facts;
  let rpcFailure: unknown = null;
  const handle = companyPrivateCosController(async (name, args) => {
    order.push(name);
    if (rpcFailure) throw rpcFailure;
    assert.deepEqual(Object.keys(args).sort(),
      ["p_controller", "p_credential_digest", "p_executor", "p_input", "p_verified_event"]);
    // The fingerprinted body is exactly what the controller sent: no verified fact is merged into it.
    assert.deepEqual(args.p_input, body);
    assert.deepEqual(args.p_verified_event, verified);
    return accepted;
  }, { ...events, welcome: async input => {
    order.push("welcome");
    assert.deepEqual(Object.keys(input).sort(), ["controller", "credentialDigest", "eventId", "executorId"]);
    assert.equal(input.eventId, body.publishedEventId);
    if (verified instanceof Error) throw verified;
    return verified;
  } }, () => true);
  const post = (value: unknown = body) =>
    handle(request(`executors/${executor}/published`, "POST", value), ["executors", executor, "published"]);

  const ok = await post();
  assert.equal(ok.status, 200);
  assert.deepEqual(await ok.json(), accepted);
  assert.deepEqual(order, ["welcome", "company_private_cos_greeting_published"]);

  // An event that does not exist is passed as null. SQL decides; the Shell invents nothing.
  verified = null; order.length = 0;
  assert.equal((await post()).status, 200);
  assert.deepEqual(order, ["welcome", "company_private_cos_greeting_published"]);

  // SQL refuses an event that is not this pair's welcome, and a different event for a published pair.
  verified = facts; order.length = 0;
  rpcFailure = new CompanyAIHandlerError(403, "denied");
  const refused = await post();
  assert.equal(refused.status, 403);
  assert.deepEqual(await refused.json(), { schemaVersion: 1, error: { code: "denied" } });
  rpcFailure = { code: "PT409", message: "matrix_request_conflict" };
  const conflict = await post();
  assert.equal(conflict.status, 409);
  assert.deepEqual(await conflict.json(), { schemaVersion: 1, error: { code: "conflict" } });

  // No verified read, no acknowledgement.
  rpcFailure = null; order.length = 0;
  verified = new MatrixAuthorityError(403);
  assert.equal((await post()).status, 403);
  verified = unavailable("mas_unavailable");
  assert.equal((await post()).status, 503);
  assert.deepEqual(order, ["welcome", "welcome"]);
});

test("other resources keep the legacy controller and its replay semantics", async () => {
  const taskId = "37700000-0000-4000-8000-000000000035";
  const seen: Array<{ name: string; resource: unknown }> = [];
  const handle = companyPrivateCosController(async (name, args) => {
    seen.push({ name, resource: args.p_resource });
    assert.equal(Object.hasOwn(args, "p_verified_event"), false);
    return { schemaVersion: 1, requestId: (args.p_input as { requestId: string }).requestId, executorId: executor,
      resource: args.p_resource, accepted: true };
  }, { ...events, welcome: async () => assert.fail("an execution publication is not a welcome") }, () => true);
  for (const [resource, body] of [
    ["published", { schemaVersion: 1, requestId: "37700000-0000-4000-8000-000000000036", taskId, eventId: "$answer" }],
    ["ready", { schemaVersion: 1, requestId: "37700000-0000-4000-8000-000000000037" }],
    ["recover", { schemaVersion: 1, requestId: "37700000-0000-4000-8000-000000000038", taskId }],
  ] as const) {
    const response = await handle(request(`executors/${executor}/${resource}`, "POST", body), ["executors", executor, resource]);
    assert.equal(response.status, 200, resource);
  }
  assert.deepEqual(seen, ["published", "ready", "recover"].map(resource => ({ name: "company_private_cos_controller", resource })));
});

test("the welcome read returns the facts of one exact event in the bound room and never guesses", async () => {
  const eventId = "$welcome-0625";
  const reads: Array<[string, string]> = [];
  const diagnostics: Array<{ event: string; fields: unknown }> = [];
  let context: unknown;
  const reader = companyPrivateCosEventReader({
    rpc: async name => { assert.equal(name, "company_private_cos_event_facts"); return bindingFacts; },
    // The only Synapse reads this adapter can make are room state and one exact event (never /messages).
    synapse: { roomState: async () => assert.fail("the welcome read needs no room state"),
      roomEvent: async (roomId, id) => { reads.push([roomId, id]); if (context instanceof Error) throw context; return context; } },
    report: (event, fields) => { diagnostics.push({ event, fields }); },
  });
  const read = () => reader.welcome({ executorId: executor, eventId, controller, credentialDigest: "d".repeat(64) });
  const welcome = { room_id: bindingFacts.roomId, event_id: eventId, sender: bindingFacts.agentUserId,
    type: "m.room.message", content: { msgtype: "m.text", body: "Welcome!\n\nOpen company board: https://atumplatform.com/#atum-board/c/b",
      format: "org.matrix.custom.html", formatted_body: "<a href=\"https://matrix.to/#/@agent-0625:atum.test\">@Chief of Staff</a>",
      "m.mentions": { user_ids: [bindingFacts.memberUserId] } } };

  context = { event: welcome, state: [] };
  assert.deepEqual(await read(), { schemaVersion: 1, roomId: bindingFacts.roomId, eventId,
    senderUserId: bindingFacts.agentUserId, eventType: "m.room.message", messageType: "m.text",
    body: welcome.content.body, formattedBody: welcome.content.formatted_body,
    mentionedUserIds: [bindingFacts.memberUserId], redacted: false });
  assert.deepEqual(reads, [[bindingFacts.roomId, eventId]]);

  // An ordinary reply, a member's message and a redaction are reported as what they are.
  context = { event: { ...welcome, content: { msgtype: "m.text", body: "Here is your answer.",
    "m.relates_to": { "m.in_reply_to": { event_id: "$question" } } } } };
  assert.deepEqual(await read(), { schemaVersion: 1, roomId: bindingFacts.roomId, eventId,
    senderUserId: bindingFacts.agentUserId, eventType: "m.room.message", messageType: "m.text",
    body: "Here is your answer.", formattedBody: undefined, mentionedUserIds: undefined, redacted: false });
  context = { event: { ...welcome, sender: bindingFacts.memberUserId } };
  assert.equal((await read() as { senderUserId: string }).senderUserId, bindingFacts.memberUserId);
  context = { event: { ...welcome, content: {}, unsigned: { redacted_because: { type: "m.room.redaction" } } } };
  assert.equal((await read() as { redacted: boolean }).redacted, true);

  // Absent is a fact (null). A broken answer or an unreachable verifier is unavailable, never absent.
  context = null;
  assert.equal(await read(), null);
  assert.equal(diagnostics.length, 0);
  context = { state: [] };
  await assert.rejects(read(), (error: unknown) => error instanceof MatrixAuthorityError && error.status === 503);
  context = new Error("synapse down");
  await assert.rejects(read(), (error: unknown) => error instanceof MatrixAuthorityError && error.status === 503);
  assert.deepEqual(diagnostics.map(entry => entry.event), ["atum_private_cos_event_failure"]);
  await assert.rejects(reader.welcome({ executorId: executor, eventId: "not-an-event", controller,
    credentialDigest: "d".repeat(64) }), (error: unknown) => error instanceof MatrixAuthorityError && error.status === 400);
});
