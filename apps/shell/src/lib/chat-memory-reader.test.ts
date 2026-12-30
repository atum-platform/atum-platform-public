import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
import { matrixChats } from "./matrix-chats.ts";
import { isReadOnlyMatrixRequest } from "./chat-view.ts";
import type { Rpc } from "./matrix-authority.ts";

const OWNER = "64200000-0000-4000-8000-000000000011";
const ISSUER = "https://mas.test/";
const OWNER_MATRIX = "@owner:chat.test";
const ASSISTANT_MATRIX = "@assistant:chat.test";
const FRIEND_MATRIX = "@friend:chat.test";
const ROOM_EXCLUDED = "!excluded:chat.test";
const ROOM_RESUMING = "!resuming:chat.test";
const ROOM_RESUMED = "!resumed:chat.test";
const ROOM_NORMAL = "!normal:chat.test";
const DEVICE = "ATUMCV0123456789ABCDEF";
const BASE_TS = 1_797_159_600_000;

interface MockEvent {
  event_id: string;
  room_id: string;
  type: string;
  sender: string;
  origin_server_ts: number;
  content: Record<string, unknown>;
  pos: number;
}

function createReaderHarness(omitExcludedPolicy = false) {
  let policyRevision = 3;
  let failPolicyRead = false;
  let bumpRevisionOnNextMatrixCall = false;

  const collectorRooms = new Map<string, Record<string, unknown>>([
    [ROOM_EXCLUDED, {
      roomId: ROOM_EXCLUDED,
      state: "excluded",
      generation: 1,
      resumeToken: null,
      resumePosition: null,
      resumedAtMs: null,
      purgeDue: 1,
      purged: 1,
      sinkEpoch: 1,
      purgeOwed: false,
    }],
    [ROOM_RESUMING, {
      roomId: ROOM_RESUMING,
      state: "resuming",
      generation: 2,
      resumeToken: null,
      resumePosition: null,
      resumedAtMs: null,
      purgeDue: 1,
      purged: 1,
      sinkEpoch: 1,
      purgeOwed: false,
    }],
    [ROOM_RESUMED, {
      roomId: ROOM_RESUMED,
      state: "included",
      generation: 3,
      resumeToken: "s50_0",
      resumePosition: 50,
      resumedAtMs: BASE_TS + 50_000,
      purgeDue: 1,
      purged: 1,
      sinkEpoch: 1,
      purgeOwed: false,
    }],
  ]);

  const eventsByRoom = new Map<string, MockEvent[]>([
    [ROOM_EXCLUDED, [
      { event_id: "$ex1", room_id: ROOM_EXCLUDED, type: "m.room.message", sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 10, content: { msgtype: "m.text", body: "EXCLUDED-SECRET-TEXT" }, pos: 10 },
    ]],
    [ROOM_RESUMING, [
      { event_id: "$res1", room_id: ROOM_RESUMING, type: "m.room.message", sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 20, content: { msgtype: "m.text", body: "RESUMING-SECRET-TEXT" }, pos: 20 },
    ]],
    [ROOM_RESUMED, [
      // Pre-boundary messages (pos <= 50), including an inactive thread message
      { event_id: "$old1", room_id: ROOM_RESUMED, type: "m.room.message", sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 30, content: { msgtype: "m.text", body: "BEFORE-CUT-X" }, pos: 30 },
      { event_id: "$oldThread", room_id: ROOM_RESUMED, type: "m.room.message", sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 40, content: { msgtype: "m.text", body: "INACTIVE-THREAD-BEFORE-CUT-X", "m.relates_to": { rel_type: "m.thread", event_id: "$old1" } }, pos: 40 },
      { event_id: "$atCut", room_id: ROOM_RESUMED, type: "m.room.message", sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 50, content: { msgtype: "m.text", body: "EXACT-CUT-X" }, pos: 50 },
      // Post-boundary messages (pos > 50)
      { event_id: "$new1", room_id: ROOM_RESUMED, type: "m.room.message", sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 60, content: { msgtype: "m.text", body: "AFTER-CUT-Y-1" }, pos: 60 },
      { event_id: "$new2", room_id: ROOM_RESUMED, type: "m.room.message", sender: ASSISTANT_MATRIX, origin_server_ts: BASE_TS + 70, content: { msgtype: "m.text", body: "AFTER-CUT-Y-2" }, pos: 70 },
    ]],
    [ROOM_NORMAL, [
      { event_id: "$norm1", room_id: ROOM_NORMAL, type: "m.room.message", sender: FRIEND_MATRIX, origin_server_ts: BASE_TS + 80, content: { msgtype: "m.text", body: "NORMAL-ROOM-HELLO" }, pos: 80 },
    ]],
  ]);

  const searchCalls: Array<{ rooms: string[] }> = [];

  const rpc: Rpc = async (name) => {
    if (name === "check_rate_limit") return [{ allowed: true }];
    if (name === "chat_view_begin") return { action: "create", operationId: randomUUID(), deviceId: DEVICE, sessionId: null };
    if (name === "chat_view_finish" || name === "chat_view_abandon") return true;
    if (name === "agent_chat_company_spaces") return {};
    if (name === "chat_memory_list") {
      if (failPolicyRead) throw new Error("sql down");
      const cr = [...collectorRooms.values()];
      const rooms = cr.map((r) => ({
        roomId: r.roomId,
        eligible: true,
        capability: { enforced: true },
        state: r.state,
        generation: r.generation,
        enforcement: "confirmed",
        ...(r.state === "included" && r.resumedAtMs ? { resumedAtMs: r.resumedAtMs } : {}),
        knowledgeBase: "purged",
      }));
      return { v: 1, revision: policyRevision, rooms, collectorRooms: omitExcludedPolicy ? cr.slice(1) : cr };
    }
    throw new Error(`unexpected rpc ${name}`);
  };

  const mas = {
    async session(action: string) {
      return action === "revoke"
        ? null
        : {
          data: {
            id: "MASSESSION1",
            attributes: {
              access_token: "syt_reader_test",
              expires_at: new Date(Date.now() + 3_600_000).toISOString(),
            },
          },
        };
    },
    async userMatrixId() {
      return OWNER_MATRIX;
    },
  };

  const fetchImpl = (async (input: URL | string, init?: RequestInit) => {
    if (bumpRevisionOnNextMatrixCall) {
      bumpRevisionOnNextMatrixCall = false;
      policyRevision += 1;
    }
    const url = new URL(String(input));
    const path = decodeURIComponent(url.pathname);

    if (path === "/_matrix/client/v3/sync") {
      const filter = JSON.parse(url.searchParams.get("filter") ?? "{}");
      const requested: string[] = filter?.room?.rooms ?? [...eventsByRoom.keys()];
      const join: Record<string, unknown> = {};
      for (const roomId of requested) {
        const list = eventsByRoom.get(roomId);
        if (!list) continue;
        const last = list[list.length - 1];
        join[roomId] = {
          state: {
            events: [
              { type: "m.room.create", state_key: "", content: { room_version: "11" } },
              { type: "m.room.name", state_key: "", content: { name: `Room ${roomId}` } },
              { type: "m.room.member", state_key: OWNER_MATRIX, content: { membership: "join", displayname: "Owner" } },
              { type: "m.room.member", state_key: ASSISTANT_MATRIX, content: { membership: "join", displayname: "Assistant" } },
            ],
          },
          timeline: { events: last ? [last] : [] },
          summary: { "m.joined_member_count": 2 },
          unread_notifications: { notification_count: 0, highlight_count: 0 },
        };
      }
      return Response.json({ next_batch: "s100_0", rooms: { join } });
    }

    const ctxMatch = /^\/_matrix\/client\/v3\/rooms\/(.+)\/context\/(.+)$/u.exec(path);
    if (ctxMatch) {
      assert.equal(url.searchParams.get("limit"), "0");
      const roomId = ctxMatch[1]!;
      const eventId = ctxMatch[2]!;
      const ev = (eventsByRoom.get(roomId) ?? []).find((e) => e.event_id === eventId);
      if (!ev) return Response.json({ errcode: "M_NOT_FOUND" }, { status: 404 });
      return Response.json({ start: `s${ev.pos}_0`, end: `s${ev.pos}_0`, event: ev });
    }

    const msgMatch = /^\/_matrix\/client\/v3\/rooms\/(.+)\/messages$/u.exec(path);
    if (msgMatch) {
      const roomId = msgMatch[1]!;
      const list = eventsByRoom.get(roomId) ?? [];
      const limit = Number(url.searchParams.get("limit") ?? 20);
      const from = url.searchParams.get("from");
      const maxPos = from ? Number(/^s(\d+)/u.exec(from)?.[1] ?? 1000) : 1000;
      const eligible = list.filter((e) => e.pos <= maxPos).reverse();
      const slice = eligible.slice(0, limit);
      const nextEv = eligible[limit];
      return Response.json({
        start: from ?? "s100_0",
        end: nextEv ? `s${nextEv.pos}_0` : undefined,
        chunk: slice,
      });
    }

    if (path === "/_matrix/client/v3/search") {
      const body = JSON.parse(String(init?.body ?? "{}"));
      const rooms: string[] = body?.search_categories?.room_events?.filter?.rooms ?? [];
      searchCalls.push({ rooms });
      const term = String(body?.search_categories?.room_events?.search_term ?? "").toLowerCase();
      const results: Array<{ result: MockEvent }> = [];
      for (const roomId of rooms) {
        for (const ev of eventsByRoom.get(roomId) ?? []) {
          const text = String(ev.content.body ?? "").toLowerCase();
          if (text.includes(term)) results.push({ result: ev });
        }
      }
      return Response.json({
        search_categories: { room_events: { results, highlights: [term] } },
      });
    }

    return Response.json({ errcode: "M_NOT_FOUND" }, { status: 404 });
  }) as typeof fetch;

  const chats = matrixChats({
    rpc,
    mas: mas as never,
    enabled: () => true,
    homeserverUrl: () => "https://chat.test",
    fetch: fetchImpl,
  });

  const owner = { principal: OWNER, issuer: ISSUER, masUser: "OWNER" };
  return {
    chats,
    owner,
    collectorRooms,
    eventsByRoom,
    searchCalls,
    setRevision(r: number) { policyRevision = r; },
    setFailPolicyRead(v: boolean) { failPolicyRead = v; },
    bumpRevisionOnNextMatrixCall() { bumpRevisionOnNextMatrixCall = true; },
  };
}

test("P2c T3.8: list omits excluded/resuming rooms, strips pre-boundary preview/lastAt, and drops pre-boundary edit preview", async () => {
  const h = createReaderHarness();

  // Normal list: ROOM_EXCLUDED and ROOM_RESUMING omitted; ROOM_RESUMED shows post-boundary preview Y-2
  const res1 = await h.chats(h.owner, { op: "list" }, { route: "cloud" });
  assert.equal(res1.status, 200);
  const rooms1 = (res1.body as any).rooms as any[];
  const ids1 = rooms1.map((r) => r.id);
  assert.ok(!ids1.includes(ROOM_EXCLUDED), "excluded room must be omitted from list");
  assert.ok(!ids1.includes(ROOM_RESUMING), "resuming room must be omitted from list");
  assert.ok(ids1.includes(ROOM_RESUMED));
  assert.ok(ids1.includes(ROOM_NORMAL));
  assert.equal(rooms1.find((r) => r.id === ROOM_RESUMED).last.text, "AFTER-CUT-Y-2");

  // If ROOM_RESUMED's latest event is at/before boundary -> preview & lastAt are null
  h.eventsByRoom.set(ROOM_RESUMED, [
    { event_id: "$old1", room_id: ROOM_RESUMED, type: "m.room.message", sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 30, content: { msgtype: "m.text", body: "BEFORE-CUT-X" }, pos: 30 },
  ]);
  const res2 = await h.chats(h.owner, { op: "list" }, { route: "cloud" });
  assert.equal(res2.status, 200);
  const resumed2 = (res2.body as any).rooms.find((r: any) => r.id === ROOM_RESUMED);
  assert.equal(resumed2.last, null);
  assert.equal(resumed2.lastAt, null);

  // §6.4 edit resolution: if latest event is a post-boundary edit targeting a pre-boundary event -> dropped!
  h.eventsByRoom.set(ROOM_RESUMED, [
    { event_id: "$old1", room_id: ROOM_RESUMED, type: "m.room.message", sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 30, content: { msgtype: "m.text", body: "BEFORE-CUT-X" }, pos: 30 },
    {
      event_id: "$editOld",
      room_id: ROOM_RESUMED,
      type: "m.room.message",
      sender: OWNER_MATRIX,
      origin_server_ts: BASE_TS + 90,
      content: {
        msgtype: "m.text",
        body: "* EDITED-PRE-BOUNDARY",
        "m.new_content": { msgtype: "m.text", body: "EDITED-PRE-BOUNDARY" },
        "m.relates_to": { rel_type: "m.replace", event_id: "$old1" },
      },
      pos: 90,
    },
  ]);
  const res3 = await h.chats(h.owner, { op: "list" }, { route: "cloud" });
  assert.equal(res3.status, 200);
  const resumed3 = (res3.body as any).rooms.find((r: any) => r.id === ROOM_RESUMED);
  assert.equal(resumed3.last, null);
  assert.equal(resumed3.lastAt, null);
});

test("P2c: an incomplete policy cannot make an excluded room look untouched", async () => {
  const h = createReaderHarness(true);
  const result = await h.chats(h.owner, { op: "read", id: ROOM_EXCLUDED }, { route: "cloud" });
  assert.equal(result.status, 503);
  assert.deepEqual(result.body, { error: "unavailable" });
});

test("P2c: context from a different room cannot establish a position", async () => {
  const h = createReaderHarness();
  h.eventsByRoom.get(ROOM_RESUMED)!.at(-1)!.room_id = ROOM_NORMAL;
  const result = await h.chats(h.owner, { op: "read", id: ROOM_RESUMED }, { route: "cloud" });
  assert.equal(result.status, 503);
  assert.deepEqual(result.body, { error: "unavailable" });
});

test("P2c: only a zero-limit GET can read event context", () => {
  const path = "/_matrix/client/v3/rooms/!room%3Achat.test/context/%24event";
  assert.ok(isReadOnlyMatrixRequest("GET", path, { limit: "0" }));
  assert.ok(!isReadOnlyMatrixRequest("GET", path));
  assert.ok(!isReadOnlyMatrixRequest("GET", path, { limit: "1" }));
  assert.ok(!isReadOnlyMatrixRequest("POST", path, { limit: "0" }));
});

test("P2c: an edit targeting old history does not hide the next page of eligible messages", async () => {
  const h = createReaderHarness();
  h.eventsByRoom.get(ROOM_RESUMED)!.push({
    event_id: "$edit", room_id: ROOM_RESUMED, type: "m.room.message", sender: OWNER_MATRIX,
    origin_server_ts: BASE_TS + 80, pos: 80, content: {
      "m.relates_to": { rel_type: "m.replace", event_id: "$old1" },
      "m.new_content": { msgtype: "m.text", body: "OLD-EDIT" },
    },
  });
  const first = await h.chats(h.owner, { op: "read", id: ROOM_RESUMED, limit: 1 }, { route: "cloud" });
  assert.deepEqual((first.body as any).messages, []);
  const before = (first.body as any).next;
  assert.ok(before);
  const page = await h.chats(h.owner, { op: "read", id: ROOM_RESUMED, before }, { route: "cloud" });
  assert.deepEqual((page.body as any).messages.map((m: any) => m.text), ["AFTER-CUT-Y-1", "AFTER-CUT-Y-2"]);
});

test("P2c T3.8: read hides excluded/resuming, drops pre-boundary events including inactive thread, and stops paging at boundary", async () => {
  const h = createReaderHarness();

  // Excluded & resuming -> 404 not_found (room_not_visible)
  assert.equal((await h.chats(h.owner, { op: "read", id: ROOM_EXCLUDED }, { route: "cloud" })).status, 404);
  assert.equal((await h.chats(h.owner, { op: "read", id: ROOM_RESUMING }, { route: "cloud" })).status, 404);

  // Read ROOM_RESUMED with limit=1: page 1 returns Y-2 and emits a generation-3 cursor (`r2...`)
  const p1 = await h.chats(h.owner, { op: "read", id: ROOM_RESUMED, limit: 1 }, { route: "cloud" });
  assert.equal(p1.status, 200);
  const b1 = p1.body as any;
  assert.deepEqual(b1.messages.map((m: any) => m.text), ["AFTER-CUT-Y-2"]);
  assert.ok(typeof b1.next === "string" && b1.next.startsWith("r2."));

  // Page 2 with limit=5: fetches Y-1 (pos 60) + hits exact-cut (pos 50), inactive thread (pos 40), old1 (pos 30) ->
  // keeps ONLY Y-1 and STOPS paging (next is omitted!)
  const p2 = await h.chats(h.owner, { op: "read", id: ROOM_RESUMED, limit: 5, before: b1.next }, { route: "cloud" });
  assert.equal(p2.status, 200);
  const b2 = p2.body as any;
  assert.deepEqual(b2.messages.map((m: any) => m.text), ["AFTER-CUT-Y-1"]);
  assert.equal(b2.next, undefined, "paging must stop at the boundary");
});

test("P2c T3.8: search omits excluded/resuming rooms and drops pre-boundary hits in scoped & global search", async () => {
  const h = createReaderHarness();

  // Scoped search on excluded/resuming -> 404 not_found
  assert.equal((await h.chats(h.owner, { op: "search", id: ROOM_EXCLUDED, query: "SECRET" }, { route: "cloud" })).status, 404);
  assert.equal((await h.chats(h.owner, { op: "search", id: ROOM_RESUMING, query: "SECRET" }, { route: "cloud" })).status, 404);

  // Global search for "CUT" matches X (pre-cut), inactive thread X, exact-cut X, and Y (post-cut) in Synapse ->
  // excluded/resuming never included in Synapse room filter, and ONLY Y-1 & Y-2 survive!
  const globalSearch = await h.chats(h.owner, { op: "search", query: "CUT" }, { route: "cloud" });
  assert.equal(globalSearch.status, 200);
  const hits = (globalSearch.body as any).hits as any[];
  assert.deepEqual(hits.map((hit) => hit.snippet), ["AFTER-CUT-Y-2", "AFTER-CUT-Y-1"]);
  assert.ok(h.searchCalls.every((c) => !c.rooms.includes(ROOM_EXCLUDED) && !c.rooms.includes(ROOM_RESUMING)));

  // Scoped search on ROOM_RESUMED for "INACTIVE-THREAD" -> 0 hits!
  const scopedThread = await h.chats(h.owner, { op: "search", id: ROOM_RESUMED, query: "INACTIVE-THREAD" }, { route: "cloud" });
  assert.equal(scopedThread.status, 200);
  assert.deepEqual((scopedThread.body as any).hits, []);
});

test("P2c T3.9: read cursor minted before ON (gen 0) or at older generation is rejected after OFF", async () => {
  const h = createReaderHarness();

  // Mint cursor on ROOM_NORMAL at generation 0 (`r1...`)
  h.eventsByRoom.get(ROOM_NORMAL)!.push({
    event_id: "$norm2", room_id: ROOM_NORMAL, type: "m.room.message", sender: FRIEND_MATRIX,
    origin_server_ts: BASE_TS + 85, content: { msgtype: "m.text", body: "NORMAL-2" }, pos: 85,
  });
  const beforeOn = await h.chats(h.owner, { op: "read", id: ROOM_NORMAL, limit: 1 }, { route: "cloud" });
  assert.equal(beforeOn.status, 200);
  const gen0Cursor = (beforeOn.body as any).next as string;
  assert.ok(gen0Cursor.startsWith("r1."));

  // Now ROOM_NORMAL goes through ON -> OFF to generation 5 with boundary 82
  h.collectorRooms.set(ROOM_NORMAL, {
    roomId: ROOM_NORMAL,
    state: "included",
    generation: 5,
    resumeToken: "s82_0",
    resumePosition: 82,
    resumedAtMs: BASE_TS + 82_000,
    purgeDue: 4,
    purged: 4,
    sinkEpoch: 1,
    purgeOwed: false,
  });
  h.setRevision(5);

  // Reusing gen-0 cursor after OFF -> 400 invalid (cursor_rejected)
  const staleUse = await h.chats(h.owner, { op: "read", id: ROOM_NORMAL, before: gen0Cursor }, { route: "cloud" });
  assert.equal(staleUse.status, 400);
  assert.deepEqual(staleUse.body, { error: "invalid" });

  // Minting gen-5 cursor, then toggling again to gen 8 -> gen-5 cursor also rejected!
  h.eventsByRoom.get(ROOM_NORMAL)!.push({
    event_id: "$norm3", room_id: ROOM_NORMAL, type: "m.room.message", sender: FRIEND_MATRIX,
    origin_server_ts: BASE_TS + 90, content: { msgtype: "m.text", body: "NORMAL-3" }, pos: 90,
  });
  const atGen5 = await h.chats(h.owner, { op: "read", id: ROOM_NORMAL, limit: 1 }, { route: "cloud" });
  assert.equal(atGen5.status, 200);
  const gen5Cursor = (atGen5.body as any).next as string;
  assert.ok(gen5Cursor.startsWith("r2."));

  h.collectorRooms.get(ROOM_NORMAL)!.generation = 8;
  h.setRevision(8);
  const staleGen5Use = await h.chats(h.owner, { op: "read", id: ROOM_NORMAL, before: gen5Cursor }, { route: "cloud" });
  assert.equal(staleGen5Use.status, 400);
  assert.deepEqual(staleGen5Use.body, { error: "invalid" });
});

test("P2c T3.10: toggle during list, read, or search fails closed with 503 unavailable; policy read error never returns empty", async () => {
  const h = createReaderHarness();

  for (const op of [
    { op: "list" },
    { op: "read", id: ROOM_NORMAL },
    { op: "search", query: "NORMAL" },
  ] as const) {
    h.bumpRevisionOnNextMatrixCall();
    const res = await h.chats(h.owner, op, { route: "cloud" });
    assert.equal(res.status, 503, `${op.op} must fail closed when policy revision changes during Matrix I/O`);
    assert.deepEqual(res.body, { error: "unavailable" });
  }

  // Policy RPC failure -> 503 unavailable (never empty success!)
  h.setFailPolicyRead(true);
  const errRes = await h.chats(h.owner, { op: "list" }, { route: "cloud" });
  assert.equal(errRes.status, 503);
  assert.deepEqual(errRes.body, { error: "unavailable" });
});
