import * as verifiedModule from './company-verified-event.ts';
import assert from "node:assert/strict";
import { test } from "node:test";
import { companyAIEventReader, companyBoardEvidenceVerifier, verifiedChannelBinding } from "./company-verified-event.ts";

const controller = "46000000-0000-4000-8000-000000000001";
const digest = "d".repeat(64);
const company = "46000000-0000-4000-8000-000000000002";
const channel = "46000000-0000-4000-8000-000000000003";
const executor = "46000000-0000-4000-8000-000000000004";
const member = "46000000-0000-4000-8000-000000000005";
const agent = "46000000-0000-4000-8000-000000000006";
const card = "46000000-0000-4000-8000-000000000007";
const room = "!channel:company.test";
const eventId = "$message:company.test";
const rootId = "$root:company.test";
const replyId = "$reply:company.test";
const sender = "@member:company.test";
const agentUser = "@cos:company.test";
const memberRef = "A".repeat(43);
const scope = "e".repeat(64);

const state = {
  state: [
    { type: "m.room.create", state_key: "", sender: "@manager:company.test",
      content: { type: "io.atum.company_channel.v1", room_version: "11",
        "io.atum.company_channel": { companyId: company, channelId: channel } } },
    { type: "m.room.history_visibility", state_key: "", sender: "@manager:company.test",
      content: { history_visibility: "shared" } },
    { type: "m.room.member", state_key: sender, sender,
      content: { membership: "join" } },
    { type: "m.room.member", state_key: agentUser, sender: agentUser,
      content: { membership: "join" } },
    { type: "m.room.member", state_key: "@peer:company.test", sender: "@peer:company.test",
      content: { membership: "join" } },
  ],
};
function message(overrides: Record<string, unknown> = {}, content: Record<string, unknown> = {},
  eventState: unknown[] = state.state) {
  return { start: "t90-1", end: "t100-2", state: eventState, event: {
    event_id: eventId, room_id: room, sender, type: "m.room.message", origin_server_ts: 1761600000000,
    content: { msgtype: "m.text", body: "Ship the launch", "m.mentions": { user_ids: [agentUser] }, ...content },
    ...overrides,
  } };
}
const aiFacts = {
  schemaVersion: 1, companyId: company, channelId: channel, roomId: room,
  senderPrincipal: member, senderMemberRef: memberRef, senderUserId: sender,
  agentPrincipal: agent, agentUserId: agentUser,
  requesterMembershipEpoch: 3, channelAdmissionGeneration: 5,
  authorityGeneration: 8, channelGeneration: 4,
};
const roomFacts = {
  schemaVersion: 1, companyId: company, channelId: channel, roomId: room,
  agentPrincipal: agent, agentUserId: agentUser, authorityGeneration: 8, channelGeneration: 4,
  observedStreamPosition: 60, factsStreamPosition: 60, scopeDigest: scope,
};
const boardFacts = {
  schemaVersion: 1, companyId: company, channelId: channel, roomId: room,
  memberPrincipal: member, memberRef, senderUserId: sender, agentPrincipal: agent, agentUserId: agentUser,
  senderRole: "member", admissionGeneration: 5, authorityGeneration: 8, channelGeneration: 4,
  observedStreamPosition: 60, factsStreamPosition: 60, scopeDigest: scope, cardAssignee: false,
};

function synapse(events: Record<string, unknown> = {}, roomState: unknown = state) {
  return {
    roomState: async (roomId: string) => roomId === room ? roomState : null,
    roomEvent: async (requestedRoom: string, requested: string) => {
      if (requestedRoom !== room) return null;
      if (requested === eventId) return events.event === undefined ? message() : events.event;
      if (requested === rootId) return events.root === undefined ? message({ event_id: rootId, sender: "@peer:company.test",
        content: { msgtype: "m.text", body: "Plan" } }) : events.root;
      if (requested === replyId) return events.reply === undefined ? message({ event_id: replyId, sender: "@peer:company.test" })
        : events.reply;
      return null;
    },
  };
}

function reader(overrides: { facts?: unknown; room?: unknown; events?: Record<string, unknown>; state?: unknown } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const read = companyAIEventReader({
    synapse: synapse(overrides.events, overrides.state),
    rpc: async (name, args) => {
      calls.push({ name, args });
      if (name === "company_ai_verified_facts") return overrides.facts ?? aiFacts;
      throw Error("unexpected rpc");
    },
  });
  return { read, calls };
}

function board(overrides: { facts?: unknown; room?: unknown; events?: Record<string, unknown>; state?: unknown } = {}) {
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const verify = companyBoardEvidenceVerifier({
    synapse: synapse(overrides.events, overrides.state),
    rpc: async (name, args) => {
      calls.push({ name, args });
      if (name === "company_board_verified_room") return overrides.room ?? roomFacts;
      if (name === "company_board_verified_facts") return overrides.facts ?? boardFacts;
      throw Error("unexpected rpc");
    },
  });
  return { verify, calls };
}

const auth = { controller, credentialDigest: digest };
const aiInput = { executorId: executor, roomId: room, eventId, ...auth };
const evidence = { schemaVersion: 1, operation: "propose", requestId: card, companyId: company, channelId: channel,
  eventId, actionDigest: "f".repeat(64), cardId: null, expectedCardRevision: null,
  proposal: { title: "Ship", status: "to_do" } };

test("intake builds verified facts from the Synapse copy and the SQL sender facts", async () => {
  const { read, calls } = reader();
  assert.deepEqual(await read(aiInput), {
    schemaVersion: 1, companyId: company, channelId: channel, roomId: room, eventId,
    threadRootEventId: eventId, inReplyToEventId: null,
    senderPrincipal: member, senderMemberRef: memberRef, senderUserId: sender,
    agentPrincipal: agent, agentUserId: agentUser, relation: "top_level",
    eventType: "m.room.message", messageType: "m.text", original: true, mentionedAgent: true,
    requesterMembershipEpoch: 3, channelAdmissionGeneration: 5,
    authorityGeneration: 8, channelGeneration: 4, observedStreamPosition: 100, factsStreamPosition: 100,
  });
  assert.deepEqual(calls, [{ name: "company_ai_verified_facts", args: {
    p_controller: controller, p_credential_digest: digest, p_executor: executor, p_room: room, p_sender_user: sender } }]);
});

test("intake accepts a thread only when its root and reply are ordinary messages in the room", async () => {
  const thread = message({ content: { msgtype: "m.text", body: "Ship it", "m.mentions": { user_ids: [agentUser] },
    "m.relates_to": { rel_type: "m.thread", event_id: rootId, "m.in_reply_to": { event_id: replyId } } } });
  const { read } = reader({ events: { event: thread } });
  const verified = await read(aiInput) as Record<string, unknown>;
  assert.equal(verified.relation, "thread");
  assert.equal(verified.threadRootEventId, rootId);
  assert.equal(verified.inReplyToEventId, replyId);
  const broken = reader({ events: { event: thread, root: message({ event_id: rootId,
    content: { msgtype: "m.text", body: "Root", "m.relates_to": { rel_type: "m.thread", event_id: "$up:company.test" } } }) } });
  await assert.rejects(() => broken.read(aiInput));
  const historicalRootDrift = reader({ events: { event: thread, root: message({ event_id: rootId,
    sender: "@peer:company.test", content: { msgtype: "m.text", body: "Root" } }, {},
    state.state.filter(item => item.state_key !== "@peer:company.test")) } });
  await assert.rejects(() => historicalRootDrift.read(aiInput));
});

test("intake refuses a body claim, another room, a non-mention, an edit and a non-member sender", async () => {
  const { read } = reader();
  await assert.rejects(() => read({ ...aiInput, eventId: "$other:company.test" }));
  await assert.rejects(() => read({ ...aiInput, roomId: "!elsewhere:company.test" }));
  await assert.rejects(() => reader({ events: { event: message({}, { "m.mentions": { user_ids: ["@other:company.test"] } }) } }).read(aiInput));
  await assert.rejects(() => reader({ events: { event: message({}, { "m.relates_to": { rel_type: "m.replace", event_id: rootId } }) } }).read(aiInput));
  await assert.rejects(() => reader({ state: { state: state.state.filter(item => item.state_key !== sender) } }).read(aiInput));
  await assert.rejects(() => reader({ facts: { ...aiFacts, companyId: "46000000-0000-4000-8000-000000000099" } }).read(aiInput));
  await assert.rejects(() => reader({ facts: { ...aiFacts, agentUserId: "@other:company.test" } }).read(aiInput));
});

test("intake and board evidence require event-time membership under the frozen shared-history scope", async () => {
  const withoutHistoricalSender = state.state.filter(item => item.state_key !== sender);
  const historicalLeave = message({}, {}, withoutHistoricalSender);
  await assert.rejects(() => reader({ events: { event: historicalLeave } }).read(aiInput));
  await assert.rejects(() => board({ events: { event: historicalLeave } }).verify(evidence, auth));

  const restrictedHistory = state.state.map(item => item.type === "m.room.history_visibility"
    ? { ...item, content: { history_visibility: "joined" } } : item);
  const historicallyRestricted = message({}, {}, restrictedHistory);
  await assert.rejects(() => reader({ events: { event: historicallyRestricted } }).read(aiInput));
  await assert.rejects(() => board({ events: { event: historicallyRestricted } }).verify(evidence, auth));

  const currentPolicyDrift = { state: restrictedHistory };
  await assert.rejects(() => reader({ state: currentPolicyDrift }).read(aiInput));
  await assert.rejects(() => board({ state: currentPolicyDrift }).verify(evidence, auth));
});

test("proactive verification accepts only an ordinary unmentioned event in a channel the CoS joined", async () => {
  const unmentioned = message({}, { "m.mentions": { user_ids: [] } });
  const { read } = reader({ events: { event: unmentioned } });
  const verified = await read({ ...aiInput, mode: "proactive" }) as Record<string, unknown>;
  assert.equal(verified.mentionedAgent, false);
  assert.equal(verified.eventId, eventId);
  await assert.rejects(() => reader().read({ ...aiInput, mode: "proactive" }),
    "the mention path must not be admitted as a proactive offer");
  await assert.rejects(() => reader({ events: { event: unmentioned }, state: {
    state: state.state.filter(item => item.state_key !== agentUser),
  } }).read({ ...aiInput, mode: "proactive" }), "the CoS must still be a current room member");
});

test("intake treats a missing event, a redacted event and an unavailable verifier as closed failures", async () => {
  await assert.rejects(() => reader({ events: { event: null } }).read(aiInput));
  await assert.rejects(() => reader({ events: { event: message({ unsigned: { redacted_because: {} } }) } }).read(aiInput));
  const unconfigured = companyAIEventReader({ synapse: { roomState: async () => { throw Error("x"); },
    roomEvent: async () => message() }, rpc: async () => aiFacts });
  await assert.rejects(() => unconfigured(aiInput));
});

test("board evidence proves the platform room, sender facts and a stable 16-key object", async () => {
  const { verify, calls } = board();
  const verified = await verify(evidence, auth);
  assert.deepEqual(Object.keys(verified).sort(), ["acceptanceKind", "admissionGeneration", "agentPrincipal", "at",
    "authorityGeneration", "channelGeneration", "channelId", "companyId", "eventId", "factsStreamPosition",
    "memberPrincipal", "memberRef", "observedStreamPosition", "revisionEventId", "scopeDigest",
    "threadRootEventId"]);
  assert.equal(verified.acceptanceKind, "status_update");
  assert.equal(verified.observedStreamPosition, 100);
  assert.equal(verified.factsStreamPosition, 100);
  assert.equal(verified.scopeDigest, scope);
  assert.equal(verified.revisionEventId, null);
  assert.deepEqual(calls.map(item => item.name), ["company_board_verified_room", "company_board_verified_facts"]);
});

test("board evidence derives completion, self-assignment and redaction without trusting the body", async () => {
  const done = await board({ facts: { ...boardFacts, cardAssignee: true } })
    .verify({ ...evidence, cardId: card, expectedCardRevision: 1, proposal: { status: "done" } }, auth);
  assert.equal(done.acceptanceKind, "completion");
  const self = await board().verify({ ...evidence, proposal: { owners: [memberRef], primaryOwner: memberRef } }, auth);
  assert.equal(self.acceptanceKind, "explicit_self");
  const redacted = await board({ events: { event: message({ unsigned: { redacted_because: {} } }) } })
    .verify(evidence, auth);
  assert.equal(redacted.acceptanceKind, "redacted");
  const edited = board({ events: { event: message({}, { "m.relates_to": { rel_type: "m.replace", event_id: rootId } }) } });
  await assert.rejects(() => edited.verify(evidence, auth));
});

test("board thread evidence verifies the root against the same event-time audience", async () => {
  const thread = message({ content: { msgtype: "m.text", body: "Ship it",
    "m.relates_to": { rel_type: "m.thread", event_id: rootId } } });
  const verified = await board({ events: { event: thread } }).verify(evidence, auth);
  assert.equal(verified.threadRootEventId, rootId);
  const historicalRootDrift = board({ events: { event: thread, root: message({ event_id: rootId,
    sender: "@peer:company.test", content: { msgtype: "m.text", body: "Root" } }, {},
    state.state.filter(item => item.state_key !== "@peer:company.test")) } });
  await assert.rejects(() => historicalRootDrift.verify(evidence, auth));
});

test("board evidence refuses a room that is not the company/channel binding and a mismatched sender fact", async () => {
  await assert.rejects(() => board({ state: { state: state.state.map(item => item.type === "m.room.create"
    ? { ...item, content: { ...item.content, "io.atum.company_channel": { companyId: company,
      channelId: "46000000-0000-4000-8000-000000000098" } } } : item) } })
    .verify(evidence, auth));
  await assert.rejects(() => board({ facts: { ...boardFacts, senderUserId: "@other:company.test" } }).verify(evidence, auth));
  await assert.rejects(() => board({ room: { ...roomFacts, roomId: "!other:company.test" } }).verify(evidence, auth));
  await assert.rejects(() => board({ facts: { ...boardFacts, memberPrincipal: agent } }).verify(evidence, auth));
});

test("the immutable binding needs exactly one typed create event with matching ids", () => {
  assert.deepEqual(verifiedChannelBinding(state, room), { companyId: company, channelId: channel });
  assert.equal(verifiedChannelBinding({ state: [...state.state, state.state[0]] }, room), null);
  assert.equal(verifiedChannelBinding({ state: [{ type: "m.room.create", state_key: "",
    content: { type: "io.atum.assistant", companyId: company, channelId: channel } }] }, room), null);
  assert.equal(verifiedChannelBinding({ state: [...state.state, { type: "m.room.tombstone", state_key: "", content: {} }] }, room), null);
  // Regression (owner 11-03, every real mention refused): only the nested shape the room manager writes binds;
  // flattened ids at the top level of the create content are not a binding.
  assert.equal(verifiedChannelBinding({ state: [{ type: "m.room.create", state_key: "",
    content: { type: "io.atum.company_channel.v1", companyId: company, channelId: channel } }] }, room), null);
  assert.equal(verifiedChannelBinding({ state: [{ type: "m.room.create", state_key: "",
    content: { type: "io.atum.company_channel.v1", "io.atum.company_channel": { companyId: company, channelId: "not-a-uuid" } } }] }, room), null);
});

test("an oversized room-state is unavailable 503, never a denied 403", async () => {
  const oversized = { state: [...state.state, ...Array.from({ length: 513 - state.state.length }, (_, index) => ({
    type: "m.room.member", state_key: `@filler${index}:company.test`, content: { membership: "leave" } }))] };
  assert.equal(oversized.state.length, 513);
  // The binding proof must not swallow its own unavailable into a null binding,
  // which both callers would map to 403 denied.
  assert.throws(() => verifiedChannelBinding(oversized, room),
    (error: unknown) => error instanceof Error && (error as { status?: number }).status === 503);
  await assert.rejects(() => reader({ state: oversized }).read(aiInput),
    (error: unknown) => error instanceof Error && (error as { status?: number }).status === 503);
  await assert.rejects(() => board({ state: oversized }).verify(evidence, auth),
    (error: unknown) => error instanceof Error && (error as { status?: number }).status === 503);
});

test('native conversational evidence binds the exact resolved room and event', async () => {
  const { verify, calls } = board();
  for (const source of [{ room: '!other:company.test', event: eventId },
    { room, event: '$other:company.test' }]) {
    await assert.rejects(() => verify(evidence, auth, source), { status: 403 });
    assert.equal(calls.at(-1)?.name, 'company_board_verified_room');
  }
  const verified = await verify(evidence, auth, { room, event: eventId });
  assert.equal(verified.memberPrincipal, member);
  assert.equal(verified.eventId, eventId);
});

test('native conversational evidence requires a direct CoS mention', async () => {
  const source = { room, event: eventId };
  const unmentioned = message({}, { 'm.mentions': { user_ids: ['@other:company.test'] } });
  await assert.rejects(() => board({ events: { event: unmentioned } }).verify(evidence, auth, source),
    { status: 403 });
});

for (const [proposal, kind] of [
  [{ title: 'Peer task', owners: ['B'.repeat(43)], primaryOwner: 'B'.repeat(43) }, 'peer_request'],
  [{ title: 'Unassigned' }, 'ambiguous'],
] as const) test(`non-pilot owner_turn without mention retains ${kind}`, async () => {
  const { verify } = board({ events: { event: message({}, { 'm.mentions': { user_ids: [] } }) } });
  const request = new Request('https://shell.invalid');
  const result = await verify({ ...evidence, proposal }, auth,
    ('companyHostEvidenceSource' in verifiedModule
      ? verifiedModule.companyHostEvidenceSource(request, { kind: 'owner_turn', room, event: eventId })
      : { kind: 'owner_turn' as const, room, event: eventId }));
  assert.equal(result.acceptanceKind, kind);
});


test('non-pilot owner completion without mention remains completion', async () => {
  const { verify } = board({ facts: { ...boardFacts, senderRole: 'owner' },
    events: { event: message({}, { 'm.mentions': { user_ids: [] } }) } });
  const result = await verify({ ...evidence, proposal: { title: 'Done', status: 'done' } }, auth,
    verifiedModule.companyHostEvidenceSource(new Request('https://shell.invalid'), { kind: 'owner_turn', room, event: eventId }));
  assert.equal(result.acceptanceKind, 'completion');
});

test('specialist source uses the actual channel sender and no CoS/board authority', async()=>{
 const binding={companyId:company,agent,channelId:channel,admissionRevision:2};
 const facts={companyId:company,channelId:channel,room,agentUserId:agentUser,memberPrincipal:member,admissionGeneration:5,channelGeneration:4,admissionRevision:2};
 const calls:string[]=[];
 const rpc=async(name:string)=>{calls.push(name);assert.equal(name,'company_agent_source_facts');return facts;};
 const source=await verifiedModule.companyAgentChannelSource({synapse:synapse(),rpc},{room,event:eventId},binding,'specialist');
 assert.equal(source.memberPrincipal,member);
 assert.deepEqual(calls,['company_agent_source_facts']);
 await assert.rejects(()=>verifiedModule.companyAgentChannelSource({synapse:synapse(),rpc},{room:'!owner:company.test',event:eventId},binding,'specialist'));
 await assert.rejects(()=>verifiedModule.companyAgentChannelSource({synapse:synapse(),rpc},{room,event:eventId},{...binding,admissionRevision:3},'specialist'));
 await assert.rejects(()=>verifiedModule.companyAgentChannelSource({synapse:synapse({event:message({}, {'m.mentions':{user_ids:[]}})}),rpc},{room,event:eventId},binding,'specialist'));
});

test("adopted group evidence requires the current manager marker and the same historical origin", async () => {
  const manager = "@manager:company.test";
  const create = {
    type: "m.room.create", state_key: "", sender: manager,
    content: { type: "io.atum.company_conversation.v1", room_version: "11",
      "io.atum.company_conversation": { companyId: company, conversationId: channel,
        conversationKind: "group_dm", participantSetDigest: digest } },
  };
  const original = [create, ...state.state.slice(1)];
  const marker = { type: "io.atum.company_channel_adoption", state_key: "", sender: manager,
    content: { channelId: channel, participantSetDigest: digest } };
  const current = { state: [...original, marker] };

  assert.equal(verifiedChannelBinding({ state: original }, room), null);
  assert.equal(verifiedChannelBinding({ state: [...original, { ...marker, sender }] }, room), null);
  const accepted = reader({ state: current, events: { event: message({}, {}, original) } });
  assert.equal((await accepted.read(aiInput) as typeof aiFacts).channelId, channel);
  const unbound = reader({ state: current, events: { event: message({}, {}, original) },
    facts: { ...aiFacts, roomId: "!different:company.test" } });
  await assert.rejects(unbound.read(aiInput));
});
