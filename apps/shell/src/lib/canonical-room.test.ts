import assert from "node:assert/strict";
import { test } from "node:test";
import { canonicalAgentRows, canonicalRoomId, canonicalRoomStartRequest, canonicalRoomStartResponse } from "./canonical-room.ts";
import { matrixAgentDefinitions } from "./matrix-agent-definitions.ts";
import { MatrixAuthorityError } from "./matrix-authority.ts";

// Contract 5 fixtures (spec/canonical-room/v1). The room value is either null or
// a full server-qualified Matrix room ID, 4..1024 UTF-8 bytes.

test("canonicalRoomId accepts null and the contract's room IDs, and refuses everything else", () => {
  assert.equal(canonicalRoomId(null), null);
  for (const room of [
    "!moonCanonicalRoom:atum.example",
    "!a:b",
    `!${"a".repeat(1021)}:b`,
    "!room-with_many:chars.example:8448",
  ]) assert.equal(canonicalRoomId(room), room);
  for (const value of [
    undefined, "", "!ab", "room:atum.example", "not-a-room", "!room", ":server",
    `!${"a".repeat(1022)}:b`, `!${"a".repeat(1024)}:b`, "!é:ö", "!room:server\n",
    1, true, [], {}, "!room\u0000:server",
  ]) assert.throws(() => canonicalRoomId(value), error => error instanceof MatrixAuthorityError && error.status === 503, String(value));
  // The legacy outcome input's looser check stays elsewhere: `!ab` is legal there and not here.
});

test("canonicalAgentRows requires roomId on every top-level row and no roomId on tombstones", () => {
  const mixed = [
    { principal: "55000000-0000-4000-8000-000000000001", agentPrincipal: "55000000-0000-4000-8000-000000000001", roomId: "!moonCanonicalRoom:atum.example" },
    { principal: "55000000-0000-4000-8000-000000000002", agentPrincipal: "55000000-0000-4000-8000-000000000002", roomId: null },
  ];
  assert.deepEqual(canonicalAgentRows(mixed), mixed);
  const withRetired = [{ agentPrincipal: "55000000-0000-4000-8000-000000000001", roomId: "!moonCanonicalRoom:atum.example",
    retired_agents: [{ principal: "55000000-0000-4000-8000-000000000003", matrixUser: "@retired:atum.example" }] }];
  assert.deepEqual(canonicalAgentRows(withRetired), withRetired);
  assert.deepEqual(canonicalAgentRows([]), []);
  const rejected: unknown[] = [
    [{ agentPrincipal: "55000000-0000-4000-8000-000000000001" }],
    [{ agentPrincipal: "55000000-0000-4000-8000-000000000001", roomId: "not-a-room" }],
    [{ agentPrincipal: "55000000-0000-4000-8000-000000000001", roomId: `!${"a".repeat(1022)}:b` }],
    [{ agentPrincipal: "55000000-0000-4000-8000-000000000001", roomId: "!a:b", retired_agents: [{ principal: "55000000-0000-4000-8000-000000000003", roomId: "!b:c" }] }],
    [{ agentPrincipal: "55000000-0000-4000-8000-000000000001", roomId: "!a:b", retired_agents: "tombstone" }],
    [null], ["row"], "list", { roomId: null },
  ];
  for (const value of rejected) assert.throws(() => canonicalAgentRows(value), error => error instanceof MatrixAuthorityError && error.status === 503, JSON.stringify(value));
});

test("canonical-room/1.1 Start request and RPC result mirrors are strict", () => {
  const requestId = "28700000-0000-4000-8000-000000000001";
  const roomId = "!acmeCanonicalRoom:atum.example";
  const botUserId = "@app-acme:atumplatform.com";
  assert.deepEqual(canonicalRoomStartRequest({ requestId }), { requestId });
  assert.deepEqual(canonicalRoomStartRequest({ requestId, appVersion: "2.4.1", roomId }),
    { requestId, appVersion: "2.4.1", roomId });
  for (const value of [
    {}, { requestId, ownerPrincipal: uuid }, { requestId, botUserId },
    { requestId, roomId: "room:atum.example" }, { requestId, appVersion: "two words" },
  ]) assert.throws(() => canonicalRoomStartRequest(value),
    error => error instanceof MatrixAuthorityError && error.status === 400);
  for (const value of [
    { state: "ready", roomId, botUserId },
    { state: "create", botUserId },
    { state: "unavailable", reason: "app_unavailable" },
    { state: "unavailable", reason: "bot_unavailable" },
    { state: "unavailable", reason: "not_published" },
  ]) assert.deepEqual(canonicalRoomStartResponse(value), value);
  for (const value of [
    { state: "create", roomId, botUserId },
    { state: "ready", roomId, botUserId, installationId: uuid },
    { state: "unavailable", reason: "try_again" },
  ]) assert.throws(() => canonicalRoomStartResponse(value),
    error => error instanceof MatrixAuthorityError && error.status === 503);
});

const owner = { issuer: "https://mas.example/", subject: "canonical-owner",
  principal: "24400000-0000-4000-8000-0000000000a1" };
const uuid = "24400000-0000-4000-8000-0000000000b1";

test("the agents read emits exactly the validated projection", async () => {
  const rows = [{ id: uuid, agentPrincipal: uuid, roomId: "!moonCanonicalRoom:atum.example" }];
  const handle = matrixAgentDefinitions(async () => rows, () => null);
  assert.deepEqual(await handle(owner, "agents", undefined), rows);
});

test("the agents read refuses an incompatible projection instead of emitting it", async () => {
  for (const rows of [
    [{ id: uuid, agentPrincipal: uuid }],
    [{ id: uuid, agentPrincipal: uuid, roomId: "room:atum.example" }],
    [{ id: uuid, agentPrincipal: uuid, roomId: "!a:b", retired_agents: [{ principal: uuid, roomId: "!b:c" }] }],
    { agents: [] },
  ]) {
    const handle = matrixAgentDefinitions(async () => rows, () => null);
    await assert.rejects(() => handle(owner, "agents", undefined),
      error => error instanceof MatrixAuthorityError && error.status === 503, JSON.stringify(rows));
  }
});
