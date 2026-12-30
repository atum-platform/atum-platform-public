import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import {
  CHAT_MEMORY_ENDPOINT,
  CHAT_MEMORY_VERSION,
  ChatMemoryErrorResponseSchema,
  ChatMemoryListResponseSchema,
  ChatMemoryRoomResponseSchema,
  findForbiddenChatMemoryTerms,
  isProtectedSendAuthorized,
  shouldShowMemoryPausedBadge,
  type ChatMemoryIneligibleReason,
  type ChatMemoryRoom,
} from "@atum/protocol";
import { CHAT_MEMORY_FIXTURES } from "../../../../packages/protocol/test/fixtures/chat-memory-fixtures.ts";
import { matrixChatMemory, type ChatMemoryAdmissionConfig } from "./chat-memory-route.ts";
import { MatrixAuthorityError, type Rpc } from "./matrix-authority.ts";

const OWNER = "64200000-0000-4000-8000-000000000001";
const ISSUER = "https://mas.test/";
const ROOM_PRIMARY = "!personal1:chat.atumplatform.com";
const ROOM_SECOND_AGENT = "!personal2:chat.atumplatform.com";
const ROOM_SUCCESSOR = "!successor1:chat.atumplatform.com";
const ROOM_TOMBSTONED = "!oldroom1:chat.atumplatform.com";
const ROOM_CONTROLS = "!controls1:chat.atumplatform.com";
const ROOM_COMPANY_COS = "!companycos1:chat.atumplatform.com";
const ROOM_COMPANY_CH = "!companych1:chat.atumplatform.com";
const ROOM_UNBOUND_TOPIC = "!topic1:chat.atumplatform.com";
const ROOM_PROJECTION_ONLY = "!projonly1:chat.atumplatform.com";
const ROOM_FOREIGN = "!foreign1:chat.atumplatform.com";
const DEVICE = "ATUMCV0123456789ABCDEF";
const BASE_MS = 1_797_159_600_000;

interface MockRoomSqlState {
  eligible: boolean;
  ineligibleReason?: ChatMemoryIneligibleReason;
  capabilityEnforced: boolean;
  has0259Row: boolean;
  openEffects: number;
  row: {
    state: "excluded" | "resuming" | "included";
    generation: number;
    resumeToken: string | null;
    resumePosition: number | null;
    resumedAtMs: number | null;
    purgeDue: number | null;
    purged: number | null;
    sinkEpoch: number | null;
    lastRequestId: string | null;
    lastRequestExcluded: boolean | null;
    lastRequestResult: ChatMemoryRoom | null;
  } | null;
}

interface MockMatrixRoom {
  joined: boolean;
  missingState?: boolean;
  tombstoned?: boolean;
  control?: boolean;
  streamPos: number;
  probeFailStatus?: number | undefined;
  probeBadToken?: boolean;
}

function createHarness(options: { enabled?: boolean; homeserverUrl?: string } = {}) {
  const config: ChatMemoryAdmissionConfig = {
    issuer: ISSUER,
    nativeClientId: "desktop-client",
    iosDomainClientId: "ios-domain-client",
    iosCombinedClientId: "ios-combined-client",
    macCombinedClientId: "mac-combined-client",
  };

  let clock = BASE_MS;
  let ownerRevision = 0;
  let enabled = options.enabled ?? true;
  let homeserverUrl: string | undefined = options.homeserverUrl === undefined ? "https://chat.test" : options.homeserverUrl;
  let tokenClientId = "desktop-client";
  let tokenActive = true;

  const sqlRooms = new Map<string, MockRoomSqlState>([
    [ROOM_PRIMARY, { eligible: true, capabilityEnforced: true, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_SECOND_AGENT, { eligible: true, capabilityEnforced: false, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_SUCCESSOR, { eligible: true, capabilityEnforced: true, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_TOMBSTONED, { eligible: true, capabilityEnforced: true, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_CONTROLS, { eligible: true, capabilityEnforced: true, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_COMPANY_COS, { eligible: false, ineligibleReason: "company_cos_room", capabilityEnforced: false, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_COMPANY_CH, { eligible: false, ineligibleReason: "company_room", capabilityEnforced: false, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_UNBOUND_TOPIC, { eligible: false, ineligibleReason: "no_verified_binding", capabilityEnforced: false, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_PROJECTION_ONLY, { eligible: false, ineligibleReason: "no_verified_binding", capabilityEnforced: false, has0259Row: true, openEffects: 0, row: null }],
    [ROOM_FOREIGN, { eligible: false, ineligibleReason: "no_verified_binding", capabilityEnforced: false, has0259Row: true, openEffects: 0, row: null }],
  ]);

  const matrixRooms = new Map<string, MockMatrixRoom>([
    [ROOM_PRIMARY, { joined: true, streamPos: 100 }],
    [ROOM_SECOND_AGENT, { joined: true, streamPos: 200 }],
    [ROOM_SUCCESSOR, { joined: true, streamPos: 300 }],
    [ROOM_TOMBSTONED, { joined: true, tombstoned: true, streamPos: 400 }],
    [ROOM_CONTROLS, { joined: true, control: true, streamPos: 500 }],
    [ROOM_COMPANY_COS, { joined: true, streamPos: 600 }],
    [ROOM_COMPANY_CH, { joined: true, streamPos: 700 }],
    [ROOM_UNBOUND_TOPIC, { joined: true, streamPos: 800 }],
    [ROOM_PROJECTION_ONLY, { joined: true, streamPos: 900 }],
    [ROOM_FOREIGN, { joined: false, streamPos: 1000 }],
  ]);

  let forceBoundaryConflictOnce = false;
  let forceBoundaryFailOnce = false;
  let loseBoundaryReply = false;
  let syncHook: (() => void | Promise<void>) | undefined;
  let roomReadHook: ((roomId: string) => unknown | Promise<unknown>) | undefined;
  let probeHook: ((roomId: string) => void | Promise<void>) | null = null;
  const rpcCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const matrixCalls: Array<{ path: string; query: Record<string, string> }> = [];

  function projectRoom(roomId: string): ChatMemoryRoom {
    const meta = sqlRooms.get(roomId) ?? {
      eligible: false,
      ineligibleReason: "no_verified_binding" as const,
      capabilityEnforced: false,
      has0259Row: true,
      openEffects: 0,
      row: null,
    };
    const row = meta.row;
    const base: ChatMemoryRoom = {
      roomId,
      eligible: meta.eligible,
      ...(meta.eligible ? {} : { ineligibleReason: meta.ineligibleReason ?? "no_verified_binding" }),
      capability: { enforced: meta.eligible && meta.capabilityEnforced },
      state: row ? row.state : "included",
      generation: row ? row.generation : 0,
      enforcement: row && row.state === "excluded" && meta.openEffects > 0 ? "applying" : "confirmed",
      ...(row && row.state === "included" && row.resumedAtMs !== null ? { resumedAtMs: row.resumedAtMs } : {}),
      knowledgeBase: !row || row.purgeDue === null
        ? "none"
        : row.purgeDue > (row.purged ?? 0)
          ? "reconciling"
          : "purged",
    };
    return base;
  }

  const rpc: Rpc = async (name, args) => {
    rpcCalls.push({ name, args });
    if (name === "matrix_resolve_principal") {
      return { principal: OWNER, issuer: ISSUER, subject: "OWNER" };
    }
    if (name === "chat_view_begin") {
      return { action: "create", operationId: randomUUID(), deviceId: DEVICE, sessionId: null };
    }
    if (name === "chat_view_finish" || name === "chat_view_abandon") return true;

    if (name === "chat_memory_room_read") {
      assert.equal(args.p_owner, OWNER);
      if (roomReadHook) {
        const overridden = await roomReadHook(String(args.p_room_id));
        if (overridden !== undefined) return overridden;
      }
      return projectRoom(String(args.p_room_id));
    }

    if (name === "chat_memory_list_admitted") {
      assert.equal(args.p_issuer, ISSUER);
      assert.equal(args.p_subject, "OWNER");
      const rooms: ChatMemoryRoom[] = [];
      const collectorRooms: Array<Record<string, unknown>> = [];
      for (const [roomId, meta] of [...sqlRooms.entries()].sort(([a], [b]) => a.localeCompare(b))) {
        if (!meta.row) continue;
        rooms.push(projectRoom(roomId));
        collectorRooms.push({
          roomId,
          state: meta.row.state,
          generation: meta.row.generation,
          resumeToken: meta.row.resumeToken,
          resumePosition: meta.row.resumePosition,
          resumedAtMs: meta.row.resumedAtMs,
          purgeDue: meta.row.purgeDue,
          purged: meta.row.purged,
          sinkEpoch: meta.row.sinkEpoch,
          purgeOwed: meta.row.purgeDue !== null && meta.row.purgeDue > (meta.row.purged ?? 0),
        });
      }
      return { ownerPrincipal: OWNER, result: { v: 1, revision: ownerRevision, rooms, collectorRooms } };
    }

    if (name === "chat_memory_list") {
      assert.equal(args.p_owner, OWNER);
      const rooms: ChatMemoryRoom[] = [];
      const collectorRooms: Array<Record<string, unknown>> = [];
      for (const [roomId, meta] of [...sqlRooms.entries()].sort(([a], [b]) => a.localeCompare(b))) {
        if (!meta.row) continue;
        rooms.push(projectRoom(roomId));
        collectorRooms.push({
          roomId,
          state: meta.row.state,
          generation: meta.row.generation,
          resumeToken: meta.row.resumeToken,
          resumePosition: meta.row.resumePosition,
          resumedAtMs: meta.row.resumedAtMs,
          purgeDue: meta.row.purgeDue,
          purged: meta.row.purged,
          sinkEpoch: meta.row.sinkEpoch,
          purgeOwed: meta.row.purgeDue !== null && meta.row.purgeDue > (meta.row.purged ?? 0),
        });
      }
      return { v: 1, revision: ownerRevision, rooms, collectorRooms };
    }

    if (name === "chat_memory_set") {
      assert.equal(args.p_owner, OWNER);
      const roomId = String(args.p_room_id);
      const excluded = Boolean(args.p_excluded);
      const expectedGen = Number(args.p_expected_generation);
      const requestId = String(args.p_request_id);
      const meta = sqlRooms.get(roomId) ?? {
        eligible: false,
        ineligibleReason: "no_verified_binding" as const,
        capabilityEnforced: false,
        has0259Row: true,
        openEffects: 0,
        row: null,
      };
      sqlRooms.set(roomId, meta);

      if (meta.row && meta.row.lastRequestId === requestId) {
        if (meta.row.lastRequestExcluded !== excluded) {
          throw new MatrixAuthorityError(400);
        }
        return {
          outcome: "ok",
          replayed: true,
          needsBoundary: meta.row.state === "resuming",
          room: meta.row.lastRequestResult,
        };
      }

      if (excluded || meta.row === null) {
        if (!meta.eligible) {
          return {
            outcome: "ineligible",
            reason: meta.ineligibleReason ?? "no_verified_binding",
            room: projectRoom(roomId),
          };
        }
      }

      const currentGen = meta.row?.generation ?? 0;
      if (expectedGen !== currentGen) {
        return { outcome: "generation_conflict", room: projectRoom(roomId) };
      }

      if (excluded) {
        if (!meta.capabilityEnforced) {
          return { outcome: "enforcement_unavailable", room: projectRoom(roomId) };
        }
        if (meta.row && meta.row.state === "excluded") {
          const roomJson = projectRoom(roomId);
          meta.row.lastRequestId = requestId;
          meta.row.lastRequestExcluded = true;
          meta.row.lastRequestResult = roomJson;
          return { outcome: "ok", replayed: false, needsBoundary: false, room: roomJson };
        }
        ownerRevision += 1;
        const newGen = ownerRevision;
        meta.row = {
          state: "excluded",
          generation: newGen,
          resumeToken: null,
          resumePosition: null,
          resumedAtMs: null,
          purgeDue: meta.has0259Row ? newGen : (meta.row?.purgeDue ?? null),
          purged: meta.row?.purged ?? null,
          sinkEpoch: meta.row?.sinkEpoch ?? null,
          lastRequestId: null,
          lastRequestExcluded: null,
          lastRequestResult: null,
        };
        const roomJson = projectRoom(roomId);
        meta.row.lastRequestId = requestId;
        meta.row.lastRequestExcluded = true;
        meta.row.lastRequestResult = roomJson;
        return { outcome: "ok", replayed: false, needsBoundary: false, room: roomJson };
      } else {
        if (!meta.row || meta.row.state === "included") {
          const roomJson = projectRoom(roomId);
          if (meta.row) {
            meta.row.lastRequestId = requestId;
            meta.row.lastRequestExcluded = false;
            meta.row.lastRequestResult = roomJson;
          }
          return { outcome: "ok", replayed: false, needsBoundary: false, room: roomJson };
        }
        if (meta.row.state === "resuming") {
          const roomJson = projectRoom(roomId);
          meta.row.lastRequestId = requestId;
          meta.row.lastRequestExcluded = false;
          meta.row.lastRequestResult = roomJson;
          return { outcome: "ok", replayed: false, needsBoundary: true, room: roomJson };
        }
        ownerRevision += 1;
        meta.row.state = "resuming";
        meta.row.generation = ownerRevision;
        meta.row.resumeToken = null;
        meta.row.resumePosition = null;
        meta.row.resumedAtMs = null;
        const roomJson = projectRoom(roomId);
        meta.row.lastRequestId = requestId;
        meta.row.lastRequestExcluded = false;
        meta.row.lastRequestResult = roomJson;
        return { outcome: "ok", replayed: false, needsBoundary: true, room: roomJson };
      }
    }

    if (name === "chat_memory_set_boundary") {
      assert.equal(args.p_owner, OWNER);
      if (forceBoundaryFailOnce) {
        forceBoundaryFailOnce = false;
        throw new MatrixAuthorityError(503);
      }
      const roomId = String(args.p_room_id);
      const meta = sqlRooms.get(roomId);
      if (!meta || !meta.row || meta.row.state !== "resuming" || meta.row.generation !== Number(args.p_generation) || forceBoundaryConflictOnce) {
        forceBoundaryConflictOnce = false;
        return { outcome: "generation_conflict", room: projectRoom(roomId) };
      }
      ownerRevision += 1;
      meta.row.state = "included";
      meta.row.generation = ownerRevision;
      meta.row.resumeToken = String(args.p_token);
      meta.row.resumePosition = Number(args.p_position);
      meta.row.resumedAtMs = clock;
      const roomJson = projectRoom(roomId);
      if (meta.row.lastRequestId && meta.row.lastRequestExcluded === false) {
        meta.row.lastRequestResult = roomJson;
      }
      if (loseBoundaryReply) throw new MatrixAuthorityError(503);
      return { outcome: "ok", room: roomJson };
    }

    throw new Error(`unexpected rpc ${name}`);
  };

  const mas = {
    async introspect() {
      if (!tokenActive) return { active: false };
      return {
        active: true,
        token_type: "access_token",
        client_id: tokenClientId,
        sub: "OWNER",
        iss: ISSUER,
        scope: "openid",
        nbf: clock / 1000 - 10,
        exp: clock / 1000 + 300,
      };
    },
    async session(action: string) {
      return action === "revoke"
        ? null
        : {
          data: {
            id: "MASSESSION1",
            attributes: {
              access_token: "syt_owner_chat_memory",
              expires_at: new Date(clock + 3_600_000).toISOString(),
            },
          },
        };
    },
    async userMatrixId() {
      return "@owner:chat.atumplatform.com";
    },
  };

  const fetchImpl = (async (input: URL | string) => {
    const url = new URL(String(input));
    const path = decodeURIComponent(url.pathname);
    matrixCalls.push({ path, query: Object.fromEntries(url.searchParams.entries()) });

    if (path === "/_matrix/client/v3/sync") {
      if (syncHook) await syncHook();
      const filter = JSON.parse(url.searchParams.get("filter") ?? "{}");
      const requestedRooms: string[] = filter?.room?.rooms ?? [...matrixRooms.keys()];
      const join: Record<string, unknown> = {};
      for (const roomId of requestedRooms) {
        const mr = matrixRooms.get(roomId);
        if (!mr || !mr.joined) continue;
        const events: Array<Record<string, unknown>> = [
          {
            type: "m.room.create",
            state_key: "",
            content: {
              room_version: "11",
              ...(mr.control ? { type: "io.atum.awareness.controls.v1" } : { type: "io.atum.assistant" }),
            },
          },
          { type: "m.room.member", state_key: "@owner:chat.atumplatform.com", content: { membership: "join" } },
          { type: "m.room.member", state_key: "@assistant:chat.atumplatform.com", content: { membership: "join" } },
        ];
        if (mr.tombstoned) {
          events.push({ type: "m.room.tombstone", state_key: "", content: { replacement_room: ROOM_SUCCESSOR } });
        }
        join[roomId] = {
          state: mr.missingState ? undefined : { events },
          timeline: { events: [] },
          summary: { "m.joined_member_count": 2 },
        };
      }
      return Response.json({ next_batch: "s999", rooms: { join } });
    }

    const msgMatch = /^\/_matrix\/client\/v3\/rooms\/(.+)\/messages$/u.exec(path);
    if (msgMatch) {
      const roomId = msgMatch[1]!;
      const mr = matrixRooms.get(roomId);
      if (!mr || !mr.joined) return Response.json({ errcode: "M_NOT_FOUND" }, { status: 404 });
      if (probeHook) await probeHook(roomId);
      if (mr.probeFailStatus) {
        const status = mr.probeFailStatus;
        mr.probeFailStatus = undefined;
        return Response.json({ errcode: "M_UNKNOWN" }, { status });
      }
      const start = mr.probeBadToken ? "not-a-synapse-token" : `s${mr.streamPos}_0`;
      return Response.json({ start, end: null, chunk: [] });
    }

    return Response.json({ errcode: "M_NOT_FOUND" }, { status: 404 });
  }) as typeof fetch;

  const handler = matrixChatMemory({
    config,
    mas,
    rpc,
    enabled: () => enabled,
    homeserverUrl: () => homeserverUrl,
    fetch: fetchImpl,
    now: () => clock,
  });

  const makeReq = (
    method: string,
    path: string = CHAT_MEMORY_ENDPOINT,
    body?: unknown,
    headers: Record<string, string> = {},
  ) =>
    new Request(`https://api.atumplatform.com${path}`, {
      method,
      headers: {
        authorization: "Bearer owner-access-token",
        ...(body !== undefined ? { "content-type": "application/json" } : {}),
        ...headers,
      },
      ...(body !== undefined ? { body: typeof body === "string" ? body : JSON.stringify(body) } : {}),
    });

  return {
    handler,
    makeReq,
    sqlRooms,
    matrixRooms,
    rpcCalls,
    matrixCalls,
    setEnabled(v: boolean) { enabled = v; },
    setHomeserver(v: string | undefined) { homeserverUrl = v; },
    setClientId(v: string) { tokenClientId = v; },
    setTokenActive(v: boolean) { tokenActive = v; },
    setForceBoundaryConflictOnce() { forceBoundaryConflictOnce = true; },
    setForceBoundaryFailOnce() { forceBoundaryFailOnce = true; },
    loseBoundaryReply() { loseBoundaryReply = true; },
    setSyncHook(fn: (() => void | Promise<void>) | undefined) { syncHook = fn; },
    setRoomReadHook(fn: ((roomId: string) => unknown | Promise<unknown>) | undefined) { roomReadHook = fn; },
    setProbeHook(fn: ((roomId: string) => void | Promise<void>) | null) { probeHook = fn; },
    advanceClock(ms: number) { clock += ms; },
  };
}

test("P2a feature gate defaults safely OFF (503 unavailable) and refuses auth/header violations", async () => {
  const h = createHarness({ enabled: false });
  const offRes = await h.handler(h.makeReq("GET"));
  assert.equal(offRes.status, 503);
  assert.equal(offRes.headers.get("cache-control"), "no-store");
  assert.deepEqual(await offRes.json(), { error: "unavailable" });

  h.setEnabled(true);
  // Missing / inactive bearer -> 401 unauthorized
  const noAuth = await h.handler(new Request(`https://api.atumplatform.com${CHAT_MEMORY_ENDPOINT}`, { method: "GET" }));
  assert.equal(noAuth.status, 401);
  assert.deepEqual(await noAuth.json(), { error: "unauthorized" });

  h.setTokenActive(false);
  const badAuth = await h.handler(h.makeReq("GET"));
  assert.equal(badAuth.status, 401);
  assert.deepEqual(await badAuth.json(), { error: "unauthorized" });
  h.setTokenActive(true);

  // Wrong client_id -> 403 not_owner_room
  h.setClientId("foreign-web-client");
  const wrongClient = await h.handler(h.makeReq("GET"));
  assert.equal(wrongClient.status, 403);
  assert.deepEqual(await wrongClient.json(), { error: "not_owner_room" });
  h.setClientId("desktop-client");

  // Untrusted headers refused
  for (const header of ["cookie", "origin", "x-atum-principal", "x-atum-controller", "x-atum-runtime-credential"]) {
    const res = await h.handler(h.makeReq("GET", CHAT_MEMORY_ENDPOINT, undefined, { [header]: "injected" }));
    assert.equal(res.status, 403, `header ${header} must be refused`);
    assert.deepEqual(await res.json(), { error: "not_owner_room" });
  }

  // Method check
  const delRes = await h.handler(h.makeReq("DELETE"));
  assert.equal(delRes.status, 405);
  assert.equal(delRes.headers.get("allow"), "GET, PUT");
});

test("P2a T6.7 & T6.12: shared negative PUT and GET query fixtures are strictly rejected with 400 invalid", async () => {
  const h = createHarness();

  for (const fixture of CHAT_MEMORY_FIXTURES) {
    if (fixture.expect !== "reject") continue;
    if (fixture.kind === "put.request") {
      const res = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, fixture.input));
      assert.equal(res.status, 400, `negative PUT fixture ${fixture.name} must return 400`);
      const json = await res.json();
      assert.ok(ChatMemoryErrorResponseSchema.safeParse(json).success);
      assert.equal(json.error, "invalid");
    } else if (fixture.kind === "get.query") {
      const qs = new URLSearchParams(fixture.input as Record<string, string>).toString();
      const res = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?${qs}`));
      assert.equal(res.status, 400, `negative GET query fixture ${fixture.name} must return 400`);
      const json = await res.json();
      assert.equal(json.error, "invalid");
    }
  }

  // PUT with query string or wrong content-type -> 400
  const putWithQuery = await h.handler(h.makeReq("PUT", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_PRIMARY)}`, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  assert.equal(putWithQuery.status, 400);

  const putText = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, "not-json", { "content-type": "text/plain" }));
  assert.equal(putText.status, 400);
});

test("P2a T6.1, T6.2, T6.6, T6.11: ON, generation conflict, idempotent replay, per-room capability, and two-agent isolation", async () => {
  const h = createHarness();

  // Absent-row GET (single room & empty list)
  const list0 = await h.handler(h.makeReq("GET"));
  assert.equal(list0.status, 200);
  const list0Json = ChatMemoryListResponseSchema.parse(await list0.json());
  assert.deepEqual(list0Json, { v: CHAT_MEMORY_VERSION, revision: 0, rooms: [] });

  const room0 = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_PRIMARY)}`));
  assert.equal(room0.status, 200);
  const room0Json = ChatMemoryRoomResponseSchema.parse(await room0.json());
  assert.equal(room0Json.generation, 0);
  assert.equal(room0Json.state, "included");
  assert.equal(room0Json.eligible, true);
  assert.equal(room0Json.capability.enforced, true);

  // T6.6 mixed rollout: ROOM_SECOND_AGENT has capability.enforced === false -> 409 enforcement_unavailable
  const secondGet = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_SECOND_AGENT)}`));
  assert.equal(secondGet.status, 200);
  assert.equal((await secondGet.json()).capability.enforced, false);

  const secondOn = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_SECOND_AGENT, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  assert.equal(secondOn.status, 409);
  assert.deepEqual(await secondOn.json(), { error: "enforcement_unavailable" });

  // ON on ROOM_PRIMARY succeeds (generation 1)
  const reqId1 = "11111111-1111-4111-8111-111111111111";
  const onRes = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: reqId1,
  }));
  assert.equal(onRes.status, 200);
  const onRoom = ChatMemoryRoomResponseSchema.parse(await onRes.json());
  assert.equal(onRoom.state, "excluded");
  assert.equal(onRoom.generation, 1);
  assert.equal(onRoom.enforcement, "confirmed");
  assert.equal(onRoom.knowledgeBase, "reconciling");
  assert.equal(shouldShowMemoryPausedBadge(onRoom), true);
  assert.equal(isProtectedSendAuthorized({ expectedRoomId: ROOM_PRIMARY, expectedGeneration: 1, room: onRoom }), true);

  // T6.2: Idempotent replay of same requestId returns same Room without bumping generation
  const replayRes = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: reqId1,
  }));
  assert.equal(replayRes.status, 200);
  assert.deepEqual(await replayRes.json(), onRoom);

  // Conflicting reuse of same requestId with opposite excluded -> 400 invalid
  const badReplay = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: false, expectedGeneration: 1, requestId: reqId1,
  }));
  assert.equal(badReplay.status, 400);
  assert.deepEqual(await badReplay.json(), { error: "invalid" });

  // T6.1: Stale expectedGeneration -> 409 generation_conflict carrying authoritative Room
  const staleOff = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: false, expectedGeneration: 0, requestId: randomUUID(),
  }));
  assert.equal(staleOff.status, 409);
  const conflictJson = await staleOff.json();
  assert.ok(ChatMemoryErrorResponseSchema.safeParse(conflictJson).success);
  assert.equal(conflictJson.error, "generation_conflict");
  assert.equal(conflictJson.room.generation, 1);
  assert.equal(conflictJson.room.state, "excluded");

  // T6.6 runtime replacement under excluded room: capability drops, badge drops, sends held, SQL stays excluded
  h.sqlRooms.get(ROOM_PRIMARY)!.capabilityEnforced = false;
  const afterReplace = ChatMemoryRoomResponseSchema.parse(
    await (await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_PRIMARY)}`))).json(),
  );
  assert.equal(afterReplace.state, "excluded");
  assert.equal(afterReplace.capability.enforced, false);
  assert.equal(shouldShowMemoryPausedBadge(afterReplace), false);
  assert.equal(isProtectedSendAuthorized({ expectedRoomId: ROOM_PRIMARY, expectedGeneration: 1, room: afterReplace }), false);

  // T6.11: Second agent becomes capable and toggles independently without affecting ROOM_PRIMARY
  h.sqlRooms.get(ROOM_SECOND_AGENT)!.capabilityEnforced = true;
  const secondOn2 = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_SECOND_AGENT, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  assert.equal(secondOn2.status, 200);
  const list2 = ChatMemoryListResponseSchema.parse(await (await h.handler(h.makeReq("GET"))).json());
  assert.equal(list2.rooms.length, 2);
  assert.equal(list2.rooms.find((r) => r.roomId === ROOM_PRIMARY)?.generation, 1);
  assert.equal(list2.rooms.find((r) => r.roomId === ROOM_SECOND_AGENT)?.generation, 2);
});

test("P2a T2.2, T2.2a, T2.12: two-phase OFF probe is the cut, resuming is not protected, retried probe moves cut later, GET completes stuck resuming", async () => {
  const h = createHarness();
  const onRes = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  assert.equal(onRes.status, 200);

  // T2.2: During probe (between Phase 1 and Phase 2), room is in `resuming` (NEVER reported as excluded!)
  let midProbeRoom: ChatMemoryRoom | null = null;
  h.setProbeHook(() => {
    const row = h.sqlRooms.get(ROOM_PRIMARY)!.row!;
    assert.equal(row.state, "resuming");
    assert.equal(row.generation, 2);
    // Simulate a second device's fresh GET mid-probe while probe is running:
    midProbeRoom = {
      roomId: ROOM_PRIMARY,
      eligible: true,
      capability: { enforced: true },
      state: row.state,
      generation: row.generation,
      enforcement: "confirmed",
      knowledgeBase: "reconciling",
    };
    // Message M1 arrives before sample -> stream advances to 105
    h.matrixRooms.get(ROOM_PRIMARY)!.streamPos = 105;
  });

  const offReqId = "22222222-2222-4222-8222-222222222222";
  const offRes = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: false, expectedGeneration: 1, requestId: offReqId,
  }));
  h.setProbeHook(null);
  assert.equal(offRes.status, 200);
  const offRoom = ChatMemoryRoomResponseSchema.parse(await offRes.json());
  assert.equal(offRoom.state, "included");
  assert.equal(offRoom.generation, 3);
  assert.equal(typeof offRoom.resumedAtMs, "number");
  assert.equal(h.sqlRooms.get(ROOM_PRIMARY)!.row!.resumeToken, "s105_0");
  assert.equal(h.sqlRooms.get(ROOM_PRIMARY)!.row!.resumePosition, 105);
  assert.ok(midProbeRoom);
  assert.equal(shouldShowMemoryPausedBadge(midProbeRoom!), false);
  assert.equal(isProtectedSendAuthorized({ expectedRoomId: ROOM_PRIMARY, expectedGeneration: 1, room: midProbeRoom! }), false);

  // T2.2a: Turn ON (gen 4), then OFF where Phase 2 fails -> room stays `resuming` at gen 5;
  // stream moves from 105 -> 130; retried PUT replays requestId and moves cut to 130 (never earlier!)
  const on2 = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 3, requestId: randomUUID(),
  }));
  assert.equal(on2.status, 200);
  h.matrixRooms.get(ROOM_PRIMARY)!.streamPos = 115;
  h.setForceBoundaryFailOnce();

  const offReq2 = "33333333-3333-4333-8333-333333333333";
  const failedOff = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: false, expectedGeneration: 4, requestId: offReq2,
  }));
  assert.equal(failedOff.status, 503);
  assert.equal(h.sqlRooms.get(ROOM_PRIMARY)!.row!.state, "resuming");

  // Messages arrive between failed probe (115) and retried probe (130)
  h.matrixRooms.get(ROOM_PRIMARY)!.streamPos = 130;
  const retriedOff = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: false, expectedGeneration: 4, requestId: offReq2,
  }));
  assert.equal(retriedOff.status, 200);
  const retriedRoom = ChatMemoryRoomResponseSchema.parse(await retriedOff.json());
  assert.equal(retriedRoom.state, "included");
  assert.equal(h.sqlRooms.get(ROOM_PRIMARY)!.row!.resumePosition, 130);

  // T2.12: Turn ON (gen 7), Phase 1 OFF moves to resuming (gen 8), probe fails with 503 ->
  // room stays `resuming`; a later GET completes Phase 2 and returns `included`!
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: retriedRoom.generation, requestId: randomUUID(),
  }));
  h.matrixRooms.get(ROOM_PRIMARY)!.probeFailStatus = 502;
  const stuckOff = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: false, expectedGeneration: 7, requestId: randomUUID(),
  }));
  assert.equal(stuckOff.status, 503);
  assert.equal(h.sqlRooms.get(ROOM_PRIMARY)!.row!.state, "resuming");

  h.matrixRooms.get(ROOM_PRIMARY)!.streamPos = 155;
  const completedByGet = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_PRIMARY)}`));
  assert.equal(completedByGet.status, 200);
  const completedRoom = ChatMemoryRoomResponseSchema.parse(await completedByGet.json());
  assert.equal(completedRoom.state, "included");
  assert.equal(h.sqlRooms.get(ROOM_PRIMARY)!.row!.resumePosition, 155);
});

test("P2a: an incomplete sync cannot establish room eligibility", async () => {
  const h = createHarness();
  h.matrixRooms.get(ROOM_CONTROLS)!.missingState = true;
  const reply = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_CONTROLS, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  assert.equal(reply.status, 503);
  assert.ok(!h.rpcCalls.some((call) => call.name === "chat_memory_set"));
});

test("P2a T6.5: a fresh single-room GET preserves resuming state when boundary probe returns a bad token", async () => {
  const h = createHarness();
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  const row = h.sqlRooms.get(ROOM_PRIMARY)!.row!;
  row.state = "resuming";
  row.generation = 2;
  h.matrixRooms.get(ROOM_PRIMARY)!.probeBadToken = true;
  const reply = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_PRIMARY)}`));
  assert.equal(reply.status, 200);
  assert.equal((await reply.json()).state, "resuming");
  assert.ok(!h.rpcCalls.some((call) => call.name === "chat_memory_set_boundary"));
});

test("Batch 5B: non-resuming list GET calls chat_memory_list once and tolerates concurrent room inserts", async () => {
  const h = createHarness();
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  h.rpcCalls.length = 0;

  // Even if another room is inserted while Matrix /sync runs, non-resuming GET does not re-read or fail 503.
  h.setSyncHook(() => {
    const second = h.sqlRooms.get(ROOM_SECOND_AGENT)!;
    second.capabilityEnforced = true;
    second.row = {
      state: "excluded",
      generation: 2,
      resumeToken: null,
      resumePosition: null,
      resumedAtMs: null,
      purgeDue: 2,
      purged: null,
      sinkEpoch: null,
      lastRequestId: null,
      lastRequestExcluded: null,
      lastRequestResult: null,
    };
  });

  const res = await h.handler(h.makeReq("GET"));
  h.setSyncHook(undefined);
  assert.equal(res.status, 200);
  const body = ChatMemoryListResponseSchema.parse(await res.json());
  assert.equal(body.rooms.length, 1);
  assert.equal(body.rooms[0]!.roomId, ROOM_PRIMARY);
  const listCalls = h.rpcCalls.filter((call) => call.name === "chat_memory_list_admitted" || call.name === "chat_memory_list");
  assert.equal(listCalls.length, 1);
  assert.equal(listCalls[0]!.name, "chat_memory_list_admitted");
});

test("Batch 5B: a lost boundary reply still refreshes the committed list revision", async () => {
  const h = createHarness();
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  h.sqlRooms.get(ROOM_PRIMARY)!.row!.state = "resuming";
  h.loseBoundaryReply();
  h.rpcCalls.length = 0;
  const res = await h.handler(h.makeReq("GET"));
  const body = ChatMemoryListResponseSchema.parse(await res.json());
  assert.equal(body.rooms[0]!.state, "included");
  assert.equal(body.revision, 2);
  assert.deepEqual(
    h.rpcCalls.filter(call => call.name === "chat_memory_list_admitted" || call.name === "chat_memory_list").map(c => c.name),
    ["chat_memory_list_admitted", "chat_memory_list"],
  );
});

test("Batch 5B: resuming list GET completes resuming rooms concurrently and re-reads chat_memory_list", async () => {
  const h = createHarness();
  h.sqlRooms.get(ROOM_SECOND_AGENT)!.capabilityEnforced = true;
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_SECOND_AGENT, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));

  // Leave both rooms in `resuming` state.
  h.matrixRooms.get(ROOM_PRIMARY)!.probeFailStatus = 502;
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: false, expectedGeneration: 1, requestId: randomUUID(),
  }));
  h.matrixRooms.get(ROOM_SECOND_AGENT)!.probeFailStatus = 502;
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_SECOND_AGENT, excluded: false, expectedGeneration: 2, requestId: randomUUID(),
  }));
  assert.equal(h.sqlRooms.get(ROOM_PRIMARY)!.row!.state, "resuming");
  assert.equal(h.sqlRooms.get(ROOM_SECOND_AGENT)!.row!.state, "resuming");

  let activeProbes = 0;
  let peakProbes = 0;
  let resolveBothProbing!: () => void;
  const bothProbing = new Promise<void>((resolve) => { resolveBothProbing = resolve; });
  h.setProbeHook(async () => {
    activeProbes += 1;
    peakProbes = Math.max(peakProbes, activeProbes);
    if (activeProbes >= 2) resolveBothProbing();
    await bothProbing;
    activeProbes -= 1;
  });

  h.rpcCalls.length = 0;
  const res = await h.handler(h.makeReq("GET"));
  h.setProbeHook(null);
  assert.equal(res.status, 200);
  assert.equal(peakProbes, 2, "resuming probes should run concurrently");
  const body = ChatMemoryListResponseSchema.parse(await res.json());
  assert.equal(body.rooms.length, 2);
  assert.ok(body.rooms.every((r) => r.state === "included"));
  const listCalls = h.rpcCalls.filter((call) => call.name === "chat_memory_list_admitted" || call.name === "chat_memory_list");
  assert.deepEqual(listCalls.map((call) => call.name), ["chat_memory_list_admitted", "chat_memory_list"], "resuming transition must re-read chat_memory_list");
});

test("Batch 5B: single-room GET runs Matrix verification and SQL room read concurrently while preserving exact error precedence", async () => {
  const h = createHarness();
  await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));

  // 1. Prove both run concurrently via a rendezvous barrier (serial execution would deadlock).
  let arrived = 0;
  let resolveBarrier!: () => void;
  const barrier = new Promise<void>((resolve) => { resolveBarrier = resolve; });
  const arrive = async () => {
    arrived += 1;
    if (arrived === 2) resolveBarrier();
    await barrier;
  };
  h.setSyncHook(arrive);
  h.setRoomReadHook(async () => {
    await arrive();
    return undefined;
  });

  const okRes = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_PRIMARY)}`));
  assert.equal(okRes.status, 200);
  assert.equal((await okRes.json()).state, "excluded");
  assert.equal(arrived, 2);
  h.setSyncHook(undefined);
  h.setRoomReadHook(undefined);

  // 2. !verification (missing state -> verifyOwnerMatrixRooms returns null) -> 503 unavailable takes precedence.
  h.matrixRooms.get(ROOM_PRIMARY)!.missingState = true;
  h.setRoomReadHook(() => ({ invalid: true }));
  const unavailVerify = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_PRIMARY)}`));
  assert.equal(unavailVerify.status, 503);
  assert.deepEqual(await unavailVerify.json(), { error: "unavailable" });
  h.matrixRooms.get(ROOM_PRIMARY)!.missingState = false;

  // 3. !verification.ok (foreign room) -> 403 not_owner_room takes precedence even if SQL room read fails or is malformed.
  h.setRoomReadHook(() => { throw new MatrixAuthorityError(503); });
  const foreignDenied = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_FOREIGN)}`));
  assert.equal(foreignDenied.status, 403);
  assert.deepEqual(await foreignDenied.json(), { error: "not_owner_room" });

  // 4. Verified room with invalid SQL payload -> 503 unavailable.
  h.setRoomReadHook(() => ({ malformed: true }));
  const badRoom = await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_PRIMARY)}`));
  assert.equal(badRoom.status, 503);
  assert.deepEqual(await badRoom.json(), { error: "unavailable" });
  h.setRoomReadHook(undefined);
});

test("P2a T6.9, T6.10, T2.10: eligibility matrix, tombstoned predecessor stays suppressed and never resumes, foreign room 403", async () => {
  const h = createHarness();

  // Ineligible SQL rooms (CoS, company channel, unbound topic, projection-only without placement) -> 422 ineligible
  for (const [roomId, expectedReason] of [
    [ROOM_COMPANY_COS, "company_cos_room"],
    [ROOM_COMPANY_CH, "company_room"],
    [ROOM_UNBOUND_TOPIC, "no_verified_binding"],
    [ROOM_PROJECTION_ONLY, "no_verified_binding"],
  ] as const) {
    const res = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
      v: 1, roomId, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
    }));
    assert.equal(res.status, 422, `${roomId} must return 422 ineligible`);
    const json = await res.json();
    assert.ok(ChatMemoryErrorResponseSchema.safeParse(json).success);
    assert.equal(json.error, "ineligible");
    assert.equal(json.reason, expectedReason);
  }

  // Matrix refusals are uniform on single-room reads and both directions of PUT.
  h.matrixRooms.get(ROOM_PRIMARY)!.joined = false;
  for (const roomId of [ROOM_FOREIGN, ROOM_PRIMARY, ROOM_CONTROLS, ROOM_TOMBSTONED]) {
    for (const request of [
      h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(roomId)}`),
      ...[true, false].map((excluded) => h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
        v: 1, roomId, excluded, expectedGeneration: 0, requestId: randomUUID(),
      })),
    ]) {
      const denied = await h.handler(request);
      assert.equal(denied.status, 403);
      assert.deepEqual(await denied.json(), { error: "not_owner_room" });
    }
  }
  h.matrixRooms.get(ROOM_PRIMARY)!.joined = true;

  // T6.10 & T2.10: Room turned ON, then tombstoned -> GET overlays ineligibleReason `room_tombstoned` while keeping excluded row;
  // OFF is refused (tombstoned room NEVER resumes); successor room has no row and no badge!
  const onPrimary = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: true, expectedGeneration: 0, requestId: randomUUID(),
  }));
  assert.equal(onPrimary.status, 200);
  h.matrixRooms.get(ROOM_PRIMARY)!.tombstoned = true;

  const tombGet = ChatMemoryListResponseSchema.parse(await (await h.handler(h.makeReq("GET"))).json()).rooms[0]!;
  assert.equal(tombGet.eligible, false);
  assert.equal(tombGet.ineligibleReason, "room_tombstoned");
  assert.equal(tombGet.state, "excluded");
  assert.equal(tombGet.capability.enforced, false);

  const tombOff = await h.handler(h.makeReq("PUT", CHAT_MEMORY_ENDPOINT, {
    v: 1, roomId: ROOM_PRIMARY, excluded: false, expectedGeneration: 1, requestId: randomUUID(),
  }));
  assert.equal(tombOff.status, 403);
  assert.deepEqual(await tombOff.json(), { error: "not_owner_room" });
  assert.equal(h.sqlRooms.get(ROOM_PRIMARY)!.row!.state, "excluded");

  const succGet = ChatMemoryRoomResponseSchema.parse(
    await (await h.handler(h.makeReq("GET", `${CHAT_MEMORY_ENDPOINT}?roomId=${encodeURIComponent(ROOM_SUCCESSOR)}`))).json(),
  );
  assert.equal(succGet.generation, 0);
  assert.equal(succGet.state, "included");
  assert.equal(shouldShowMemoryPausedBadge(succGet), false);

  // §12 Privacy wording boundary: zero forbidden terms across all error responses
  assert.deepEqual(findForbiddenChatMemoryTerms(JSON.stringify({ tombGet, succGet })), []);
});
