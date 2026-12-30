import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { authenticateSupervisor } from "./connection-mint.ts";
import { BoundaryError, bridgeHeader, bridgeVersion } from "./connection-device-flow.ts";
import { hostContacts } from "./host-contacts.ts";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";

const owner = "63800000-0000-4000-8000-000000000001";
const agent = "63800000-0000-4000-8000-000000000002";
const computer = "63800000-0000-4000-8000-000000000003";
const incarnation = "63800000-0000-4000-8000-000000000004";
const runtime = "synthetic-runtime-0638";
const processId = "a".repeat(64);
const room = "!pair0638:chat.example";
const event = "$owner-msg-0638";
const ownerUser = "@owner0638:chat.example";
const agentUser = "@agent0638:chat.example";

const binding = {
  owner,
  agent,
  computer,
  incarnation,
  generation: 1,
  audience: "owner",
  runtime: "hermes",
  state: "active",
  desired: "running",
};

const validFacts = {
  schemaVersion: 1 as const,
  bookRevision: 2,
  contacts: [
    {
      matrixUser: "@binh:chat.example",
      alias: "Bình",
      relationship: "SENTINEL-PRIVATE-FRIEND",
      revision: 1,
    },
  ],
};

function plainPairState(extra: Array<Record<string, unknown>> = []) {
  return {
    state: [
      { type: "m.room.member", state_key: ownerUser, content: { membership: "join" } },
      { type: "m.room.member", state_key: agentUser, content: { membership: "join" } },
      ...extra,
    ],
  };
}

function plainOwnerEvent(overrides: Record<string, unknown> = {}, stateExtra: Array<Record<string, unknown>> = []) {
  return {
    state: plainPairState(stateExtra).state,
    event: {
      event_id: event,
      room_id: room,
      sender: ownerUser,
      type: "m.room.message",
      content: { msgtype: "m.text", body: "Message Bình about dinner" },
      unsigned: {},
      ...overrides,
    },
  };
}

function post(body: unknown, headers: Record<string, string> = {}) {
  return new Request("https://shell.test/api/matrix/v1/cloud/host/contacts", {
    method: "POST",
    headers: {
      [bridgeHeader]: bridgeVersion,
      authorization: "Bearer synthetic-host-secret",
      "x-atum-computer": computer,
      "x-atum-incarnation": incarnation,
      "x-atum-runtime-credential": runtime,
      "content-type": "application/json",
      ...headers,
    },
    body: JSON.stringify(body),
  });
}

function envelope(extra: Record<string, unknown> = {}) {
  return {
    owner,
    agent,
    generation: 1,
    operationId: "op-contacts-1",
    processCredentialId: processId,
    source: { kind: "owner_turn", room, event },
    ...extra,
  };
}

function makeFixture(options: {
  sqlResult?: unknown;
  sqlResultAfterSynapse?: unknown;
  sqlError?: Error;
  sqlErrorAfterSynapse?: Error;
  roomState?: unknown;
  roomEvent?: unknown;
  revokeAfterSynapse?: boolean;
  audience?: string;
} = {}) {
  let revoked = false;
  let authCount = 0;
  let rpcCount = 0;
  let synapseCount = 0;
  const order: string[] = [];
  const defaultSqlResult = {
    owner,
    agent,
    generation: 1,
    room,
    ownerUser,
    agentUser,
    contactFacts: validFacts,
  };
  const authenticate = authenticateSupervisor({
    enrollments: async () => [{
      computer,
      incarnation,
      owners: [owner],
      digest: createHash("sha256").update("synthetic-host-secret").digest("hex"),
    }],
    checkRuntime: async credential => {
      authCount += 1;
      order.push(`auth:${authCount}`);
      assert.equal(credential, runtime);
      if (revoked) throw new BoundaryError(403);
      return { ...binding, audience: options.audience ?? "owner" };
    },
  });
  const rpc: Rpc = async (name, args) => {
    rpcCount += 1;
    order.push(`rpc:${rpcCount}`);
    assert.equal(name, "agent_runtime_host_contacts");
    assert.deepEqual(args, { p_credential: runtime });
    if (options.sqlError) throw options.sqlError;
    if (rpcCount >= 2) {
      if (options.sqlErrorAfterSynapse) throw options.sqlErrorAfterSynapse;
      if (options.sqlResultAfterSynapse !== undefined) return options.sqlResultAfterSynapse;
    }
    return options.sqlResult ?? defaultSqlResult;
  };
  const synapse = {
    synapseRoomState: async (r: string) => {
      synapseCount += 1;
      order.push("synapse:state");
      assert.equal(r, room);
      return options.roomState ?? plainPairState();
    },
    synapseRoomEvent: async (r: string, e: string) => {
      synapseCount += 1;
      order.push("synapse:event");
      assert.equal(r, room);
      assert.equal(e, event);
      if (options.revokeAfterSynapse) revoked = true;
      return options.roomEvent ?? plainOwnerEvent();
    },
  };
  return {
    handle: hostContacts({ authenticateSupervisor: authenticate, rpc, synapse }),
    counts: () => ({ authCount, rpcCount, synapseCount }),
    order: () => [...order],
  };
}

test("Read B returns post-Synapse active contactFacts for verified plain unencrypted owner_turn and reauthenticates after I/O", async () => {
  const f = makeFixture();
  const res = await f.handle(post(envelope()));
  assert.equal(res.status, 200);
  assert.equal(res.headers.get(bridgeHeader), bridgeVersion);
  assert.equal(res.headers.get("cache-control"), "no-store");
  assert.deepEqual(await res.json(), validFacts);
  assert.deepEqual(f.counts(), { authCount: 2, rpcCount: 2, synapseCount: 2 });
  assert.deepEqual(f.order(), ["auth:1", "rpc:1", "synapse:state", "synapse:event", "rpc:2", "auth:2"]);
});

test("Read B never returns a contact deleted or subject suspended while Synapse verification is in flight", async () => {
  const preSynapseFacts = {
    schemaVersion: 1 as const,
    bookRevision: 2,
    contacts: [
      { matrixUser: "@binh:chat.example", alias: "Bình", relationship: "friend", revision: 1 },
      { matrixUser: "@chi:chat.example", alias: "Chi", relationship: "SENTINEL-DELETED-IN-FLIGHT", revision: 2 },
    ],
  };
  const postSynapseFacts = {
    schemaVersion: 1 as const,
    bookRevision: 3,
    contacts: [
      { matrixUser: "@binh:chat.example", alias: "Bình", relationship: "friend", revision: 1 },
    ],
  };
  const f = makeFixture({
    sqlResult: { owner, agent, generation: 1, room, ownerUser, agentUser, contactFacts: preSynapseFacts },
    sqlResultAfterSynapse: { owner, agent, generation: 1, room, ownerUser, agentUser, contactFacts: postSynapseFacts },
  });
  const res = await f.handle(post(envelope()));
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.deepEqual(body, postSynapseFacts);
  assert.equal(JSON.stringify(body).includes("SENTINEL-DELETED-IN-FLIGHT"), false);

  // Subject suspended in flight -> post-Synapse SQL returns empty active list, never stale pre-Synapse contact.
  const suspended = makeFixture({
    sqlResult: { owner, agent, generation: 1, room, ownerUser, agentUser, contactFacts: preSynapseFacts },
    sqlResultAfterSynapse: {
      owner,
      agent,
      generation: 1,
      room,
      ownerUser,
      agentUser,
      contactFacts: { schemaVersion: 1, bookRevision: 3, contacts: [] },
    },
  });
  const suspendedRes = await suspended.handle(post(envelope()));
  assert.equal(suspendedRes.status, 200);
  assert.deepEqual(await suspendedRes.json(), { schemaVersion: 1, bookRevision: 3, contacts: [] });
});

test("Read B fails closed 403 if owner, agent, generation, room, or participant MXID drifts or revokes during Synapse I/O", async () => {
  const base = { owner, agent, generation: 1, room, ownerUser, agentUser, contactFacts: validFacts };
  const driftCases: Array<{ name: string; after: Record<string, unknown> }> = [
    { name: "owner drifted", after: { ...base, owner: "63800000-0000-4000-8000-000000000099" } },
    { name: "agent drifted", after: { ...base, agent: "63800000-0000-4000-8000-000000000099" } },
    { name: "generation drifted", after: { ...base, generation: 2 } },
    { name: "room drifted", after: { ...base, room: "!rotated0638:chat.example" } },
    { name: "ownerUser drifted", after: { ...base, ownerUser: "@other0638:chat.example" } },
    { name: "agentUser drifted", after: { ...base, agentUser: "@otheragent0638:chat.example" } },
  ];
  for (const c of driftCases) {
    const f = makeFixture({ sqlResult: base, sqlResultAfterSynapse: c.after });
    const res = await f.handle(post(envelope()));
    assert.equal(res.status, 403, c.name);
    assert.deepEqual(await res.json(), { state: "refused" }, c.name);
  }

  // Runtime revoked in SQL during Synapse I/O -> post-Synapse RPC throws 403.
  const revokedSql = makeFixture({ sqlErrorAfterSynapse: new MatrixAuthorityError(403) });
  const revokedRes = await revokedSql.handle(post(envelope()));
  assert.equal(revokedRes.status, 403);
  assert.deepEqual(await revokedRes.json(), { state: "refused" });
});

test("Read B refuses encrypted rooms, tombstoned rooms, group rooms, edited/redacted/non-owner/non-text events", async () => {
  const cases: Array<{ name: string; roomState?: unknown; roomEvent?: unknown }> = [
    {
      name: "encrypted current room state",
      roomState: plainPairState([{ type: "m.room.encryption", state_key: "", content: { algorithm: "m.megolm.v1.aes-sha2" } }]),
    },
    {
      name: "encrypted event-context room state",
      roomEvent: plainOwnerEvent({}, [{ type: "m.room.encryption", state_key: "", content: { algorithm: "m.megolm.v1.aes-sha2" } }]),
    },
    {
      name: "tombstoned room",
      roomState: plainPairState([{ type: "m.room.tombstone", state_key: "", content: { replacement_room: "!next:chat.example" } }]),
    },
    {
      name: "third member joined (group room)",
      roomState: plainPairState([{ type: "m.room.member", state_key: "@guest:chat.example", content: { membership: "join" } }]),
    },
    {
      name: "third member invited",
      roomState: plainPairState([{ type: "m.room.member", state_key: "@guest:chat.example", content: { membership: "invite" } }]),
    },
    {
      name: "event sent by agent instead of owner",
      roomEvent: plainOwnerEvent({ sender: agentUser }),
    },
    {
      name: "non-text msgtype",
      roomEvent: plainOwnerEvent({ content: { msgtype: "m.notice", body: "Notice" } }),
    },
    {
      name: "redacted event",
      roomEvent: plainOwnerEvent({ unsigned: { redacted_because: { event_id: "$red" } } }),
    },
    {
      name: "edited event (unsigned m.replace)",
      roomEvent: plainOwnerEvent({ unsigned: { "m.relations": { "m.replace": { event_id: "$edit" } } } }),
    },
    {
      name: "replacement event (content m.relates_to m.replace)",
      roomEvent: plainOwnerEvent({ content: { msgtype: "m.text", body: "Edited", "m.relates_to": { rel_type: "m.replace", event_id: "$orig" } } }),
    },
    {
      name: "mismatched event_id",
      roomEvent: plainOwnerEvent({ event_id: "$different" }),
    },
  ];

  for (const c of cases) {
    const f = makeFixture({ roomState: c.roomState, roomEvent: c.roomEvent });
    const res = await f.handle(post(envelope()));
    assert.equal(res.status, 403, c.name);
    assert.deepEqual(await res.json(), { state: "refused" }, c.name);
  }
});

test("Read B discards result when host bearer is revoked during Synapse I/O", async () => {
  const f = makeFixture({ revokeAfterSynapse: true });
  const res = await f.handle(post(envelope()));
  assert.equal(res.status, 403);
  assert.deepEqual(await res.json(), { state: "refused" });
});

test("Read B refuses wrong room, note leakage from SQL, bad source shape, and non-owner audience", async () => {
  // Wrong room compared to SQL-authorized room.
  const wrongRoom = makeFixture({
    sqlResult: { owner, agent, generation: 1, room: "!other-room:chat.example", ownerUser, agentUser, contactFacts: validFacts },
  });
  assert.equal((await wrongRoom.handle(post(envelope()))).status, 403);

  // SQL payload carrying `note` fails closed 503 (never leaks note).
  const leakedNote = makeFixture({
    sqlResult: {
      owner,
      agent,
      generation: 1,
      room,
      ownerUser,
      agentUser,
      contactFacts: {
        schemaVersion: 1,
        bookRevision: 1,
        contacts: [{ matrixUser: "@binh:chat.example", alias: "Bình", relationship: "friend", note: "secret", revision: 1 }],
      },
    },
  });
  const noteRes = await leakedNote.handle(post(envelope()));
  assert.equal(noteRes.status, 503);
  assert.deepEqual(await noteRes.json(), { state: "unavailable" });

  // Invalid source shapes -> 400 before SQL.
  for (const badSource of [
    null,
    { kind: "schedule", room, event },
    { kind: "owner_turn", room, event, extra: 1 },
    { kind: "owner_turn", room: "bad-room", event },
  ]) {
    const f = makeFixture();
    assert.equal((await f.handle(post(envelope({ source: badSource })))).status, 400);
    assert.equal(f.counts().rpcCount, 0);
  }

  // Company audience refused by admitHostBackend before SQL.
  const company = makeFixture({ audience: "company" });
  assert.equal((await company.handle(post(envelope()))).status, 403);
  assert.equal(company.counts().rpcCount, 0);

  // SQL 403 / 503 stay bare refusals, never empty contacts.
  const denied = makeFixture({ sqlError: new MatrixAuthorityError(403) });
  assert.equal((await denied.handle(post(envelope()))).status, 403);
  const unavail = makeFixture({ sqlError: new MatrixAuthorityError(503) });
  assert.equal((await unavail.handle(post(envelope()))).status, 503);
});
