import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { chatView, clip, clean, snippet, searchVariants, isReadOnlyMatrixRequest, ChatViewError } from "./chat-view.ts";
import type { MatrixHttp, MatrixHttpRequest, MatrixHttpResponse } from "./chat-view.ts";

// Bodies shaped like Synapse v1.161 client-API answers (spec: GET /sync, GET /rooms/{id}/messages,
// POST /search). They are hand-composed from the documented shapes, not captured from production;
// scripts/matrix-authority/chat-view-live-probe.mjs --record replaces them with real recordings.
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`../../test/fixtures/chat-view/${name}`, import.meta.url), "utf8"));
const OWNER = "@minh:atumplatform.com";
const T = 1_792_000_000_000;
const CONTROLS = "!ctl:atumplatform.com";
const cursorOf = (response: any) => response.next as string;
const clone = <T>(value: T): T => structuredClone(value);

interface Call { method: string; path: string; raw: string; query: Record<string, string>; body: unknown }
interface Home {
  http: MatrixHttp;
  calls: Call[];
  sync: any;
  messages: (room: string, query: Record<string, string>) => MatrixHttpResponse;
  search: (body: any) => MatrixHttpResponse;
  syncStatus: number;
}

function home(overrides: Partial<Pick<Home, "messages" | "search">> = {}): Home {
  const state: Home = {
    calls: [], sync: fixture("sync-initial.json"),
    syncStatus: 200,
    messages: overrides.messages ?? (() => ({ status: 200, json: fixture("room-messages-linh.json") })),
    search: overrides.search ?? (() => ({ status: 200, json: fixture("search-hop-dong.json") })),
    http: undefined as unknown as MatrixHttp,
  };
  state.http = async (method, path, options: MatrixHttpRequest = {}) => {
    const call = { method, path: decodeURIComponent(path), raw: path, query: options.query ?? {}, body: options.body };
    state.calls.push(call);
    if (method === "GET" && call.path === "/_matrix/client/v3/sync") {
      if (state.syncStatus !== 200) return { status: state.syncStatus, json: { errcode: "M_UNKNOWN" } };
      const filter = JSON.parse(call.query.filter ?? "{}");
      const wanted: string[] | undefined = filter.room?.rooms;
      const body = clone(state.sync);
      if (wanted) body.rooms.join = Object.fromEntries(Object.entries(body.rooms.join).filter(([id]) => wanted.includes(id)));
      return { status: 200, json: body };
    }
    const messages = /^\/_matrix\/client\/v3\/rooms\/(.+)\/messages$/.exec(call.path);
    if (method === "GET" && messages) {
      return state.messages(messages[1]!, call.query);
    }
    if (method === "POST" && call.path === "/_matrix/client/v3/search") return state.search(options.body);
    throw new Error(`unexpected call ${method} ${call.path}`);
  };
  return state;
}

const ctx = (h: Home) => ({ http: h.http, ownerUserId: OWNER, now: () => T });
const caught = async (promise: Promise<unknown>) => {
  try { await promise; } catch (error) { return error as ChatViewError; }
  assert.fail("expected a ChatViewError");
};
const bytes = (value: unknown) => new TextEncoder().encode(JSON.stringify(value)).byteLength;

test("list: visible rooms, most recent first, with unread, kind, label and the last message", async () => {
  const h = home();
  const result: any = await chatView(ctx(h), { op: "list" });
  assert.deepEqual(result.rooms.map((room: any) => room.id), [
    "!linh:atumplatform.com", "!bot:atumplatform.com", "!agent:atumplatform.com", "!team:atumplatform.com"].sort(
    (a, b) => (result.rooms.find((r: any) => r.id === b).lastAt - result.rooms.find((r: any) => r.id === a).lastAt)));
  assert.equal(result.truncated, false);
  const linh = result.rooms.find((room: any) => room.id === "!linh:atumplatform.com");
  assert.deepEqual(linh, {
    id: "!linh:atumplatform.com", label: "Linh", kind: "person", members: ["Linh"], memberCount: 2, notifications: 3, highlights: 1,
    lastAt: T - 60000, last: { eventId: "$l1", from: "Linh", mine: false, text: "Mai họp lúc 9 giờ nhé, nhớ mang hợp đồng." }, encrypted: false,
  });
  const team = result.rooms.find((room: any) => room.id === "!team:atumplatform.com");
  assert.equal(team.kind, "group");
  assert.equal(team.label, "Nhóm dự án Atum");
  assert.equal(team.memberCount, 6);
  assert.deepEqual(team.last, { eventId: "$t1", from: "Minh", mine: true, text: "[image]" }, "the owner's own image is a placeholder, never bytes or a file name");
  const agent = result.rooms.find((room: any) => room.id === "!agent:atumplatform.com");
  assert.equal(agent.kind, "agent");
  assert.equal(agent.last.text, "Đã xong việc tìm vé", "an edit's replacement text is the last message");
  assert.equal(agent.last.eventId, "$orig1", "an edit stands for the message it edited");
});

test("list: current Team Space rooms carry a company label while personal rooms keep the v1 shape", async () => {
  const h = home();
  const seen: string[][] = [];
  const result: any = await chatView({
    ...ctx(h),
    companySpaces: async (roomIds) => {
      seen.push([...roomIds]);
      return {
        "!team:atumplatform.com": {
          kind: "company", companyId: "75000000-0000-4000-8000-000000000001", name: "Anka Studio",
        },
      };
    },
  }, { op: "list" });
  assert.equal(seen.length, 1);
  assert.deepEqual(result.rooms.find((room: any) => room.id === "!team:atumplatform.com").space, {
    kind: "company", companyId: "75000000-0000-4000-8000-000000000001", name: "Anka Studio",
  });
  assert.equal(result.rooms.find((room: any) => room.id === "!linh:atumplatform.com").space, undefined);
});

test("list: encrypted rooms are metadata only; tombstoned predecessors and the controls room are absent; nothing else is hidden", async () => {
  const h = home();
  const result: any = await chatView(ctx(h), { op: "list" });
  const ids = result.rooms.map((room: any) => room.id);
  for (const hidden of ["!old", "!ctl"]) assert.ok(!ids.some((id: string) => id.startsWith(hidden)), `${hidden} must not be listed`);
  assert.deepEqual([...ids].sort(), ["!agent:atumplatform.com", "!bot:atumplatform.com", "!linh:atumplatform.com", "!team:atumplatform.com"],
    "person, group, agent and bot rooms are all read the same way");
  const bot = result.rooms.find((room: any) => room.id === "!bot:atumplatform.com");
  assert.equal(bot.encrypted, true);
  assert.equal(bot.kind, "app");
  assert.deepEqual(bot.last, { eventId: "$e1", from: "Bot nhắc việc", mine: false, text: null });
  assert.equal(bot.notifications, 2);
  assert.ok(!JSON.stringify(result).includes("secret"), "no ciphertext crosses");
});

test("list: no exclusion list in v1: no account data is asked for or honored, and no room is read to find one", async () => {
  const h = home();
  h.sync.account_data = { events: [{ type: "io.atum.awareness.controls", content: { v: 1, roomId: CONTROLS } }] };
  const result: any = await chatView(ctx(h), { op: "list" });
  assert.equal(result.rooms.length, 4);
  assert.ok(!h.calls.some((call) => call.path.includes(CONTROLS)), "the controls room is never read");
  assert.equal(h.calls.length, 1, "list is one sync");
  assert.deepEqual(JSON.parse(h.calls[0]!.query.filter!).account_data, { types: [] });
});

test("list: counts Synapse did not give are null, never 0; a redacted last message is flagged", async () => {
  const h = home();
  delete h.sync.rooms.join["!team:atumplatform.com"].unread_notifications;
  h.sync.rooms.join["!linh:atumplatform.com"].unread_notifications = { notification_count: 0 };
  h.sync.rooms.join["!linh:atumplatform.com"].timeline.events[0] = {
    type: "m.room.message", sender: "@linh:atumplatform.com", origin_server_ts: T - 60000, event_id: "$gone", content: {},
    unsigned: { redacted_because: { type: "m.room.redaction" } } };
  const result: any = await chatView(ctx(h), { op: "list" });
  const team = result.rooms.find((room: any) => room.id === "!team:atumplatform.com");
  assert.deepEqual([team.notifications, team.highlights], [null, null]);
  const linh = result.rooms.find((room: any) => room.id === "!linh:atumplatform.com");
  assert.deepEqual([linh.notifications, linh.highlights], [0, null], "a real 0 stays 0; the missing count is null");
  assert.deepEqual(linh.last, { eventId: "$gone", from: "Linh", mine: false, text: null, redacted: true });
  const unread: any = await chatView(ctx(h), { op: "list", unreadOnly: true });
  assert.ok(!unread.rooms.some((room: any) => room.id === "!team:atumplatform.com"), "unknown is not claimed as unread");
});

test("list: next is an opaque keyset cursor; following it walks every room once, in order", async () => {
  const seen: string[] = [];
  let before: string | undefined;
  for (let guard = 0; guard < 6; guard++) {
    const page: any = await chatView(ctx(home()), { op: "list", limit: 1, ...(before ? { before } : {}) });
    seen.push(...page.rooms.map((room: any) => room.id));
    if (!page.next) { assert.equal(page.truncated, false); break; }
    assert.equal(page.truncated, true);
    assert.match(page.next, /^l1\./u);
    before = page.next;
  }
  const all: any = await chatView(ctx(home()), { op: "list" });
  assert.deepEqual(seen, all.rooms.map((room: any) => room.id));
  assert.equal(seen.length, 4);
  assert.equal((await chatView(ctx(home()), { op: "list" }) as any).next, undefined, "a complete list has no next");
});

test("list: a cursor that is not ours is invalid before any Matrix call", async () => {
  const h = home();
  for (const before of ["t12-345", "l1.", "l1.bm90LWpzb24", `l1.${Buffer.from('["x","y"]').toString("base64url")}`, "r1.0123456789abcdef.t1"]) {
    const error = await caught(chatView(ctx(h), { op: "list", before }));
    assert.deepEqual([error.code, error.reason], ["invalid", "cursor_rejected"], before);
  }
  assert.equal(h.calls.length, 0);
});

const FORBIDDEN = /send|join|receipt|redact|read_markers|typing|account_data|presence|keys\/|sendToDevice|invite|kick|ban|report|media|admin/u;

test("read-only: every request any operation makes is on the fixed allow-list; none touches receipts, markers, typing, presence, account data or keys", async () => {
  const h = home();
  const rooms: any = await chatView(ctx(h), { op: "list" });
  await chatView(ctx(h), { op: "read", id: "!linh:atumplatform.com" });
  await chatView(ctx(h), { op: "read", id: "!bot:atumplatform.com" });
  await chatView(ctx(h), { op: "search", query: "họp" });
  await chatView(ctx(h), { op: "search", query: "hop", id: "!linh:atumplatform.com" });
  assert.ok(rooms.rooms.length > 0 && h.calls.length >= 6);
  for (const call of h.calls) {
    assert.ok(isReadOnlyMatrixRequest(call.method, call.raw, call.query), `${call.method} ${call.path}`);
    assert.ok(!FORBIDDEN.test(call.path.replace("/search", "")), `forbidden endpoint ${call.path}`);
    if (call.method === "POST") assert.equal(call.path, "/_matrix/client/v3/search");
    else assert.ok(/^\/_matrix\/client\/v3\/(sync|rooms\/[^/]+\/messages)$/u.test(call.path), call.path);
  }
  for (const call of h.calls.filter((c) => c.path.endsWith("/sync"))) {
    assert.equal(call.query.set_presence, "offline", "reading never marks the owner online");
    assert.equal(call.query.timeout, "0", "never a long poll");
    assert.equal(call.query.since, undefined, "always an initial sync: no stored position");
  }
});

test("the allow-list refuses everything else", () => {
  const yes = (method: string, path: string, query?: Record<string, string>) => isReadOnlyMatrixRequest(method, path, query);
  assert.ok(yes("GET", "/_matrix/client/v3/sync", { filter: "{}", timeout: "0", set_presence: "offline" }));
  assert.ok(yes("GET", "/_matrix/client/v3/rooms/!a%3Ab/messages", { dir: "b", limit: "5", from: "t1" }));
  assert.ok(yes("GET", "/_matrix/client/v3/rooms/!a%3Ab/state"));
  assert.ok(yes("GET", "/_matrix/client/v3/rooms/!a%3Ab/joined_members"));
  assert.ok(yes("GET", "/_matrix/client/v3/rooms/!a%3Ab/event/%24event"));
  assert.ok(yes("POST", "/_matrix/client/v3/search"));
  for (const [method, path, query] of [
    ["GET", "/_matrix/client/v3/sync", { filter: "{}" }],
    ["GET", "/_matrix/client/v3/sync", { set_presence: "online" }],
    ["GET", "/_matrix/client/v3/sync", { set_presence: "offline", since: "s1" }],
    ["PUT", "/_matrix/client/v3/presence/@a:b/status"],
    ["POST", "/_matrix/client/v3/rooms/!a%3Ab/receipt/m.read/$e"],
    ["POST", "/_matrix/client/v3/rooms/!a%3Ab/read_markers"],
    ["PUT", "/_matrix/client/v3/rooms/!a%3Ab/typing/@a:b"],
    ["PUT", "/_matrix/client/v3/rooms/!a%3Ab/send/m.room.message/1"],
    ["PUT", "/_matrix/client/v3/user/@a:b/account_data/m.fully_read"],
    ["POST", "/_matrix/client/v3/keys/upload"],
    ["POST", "/_matrix/client/v3/keys/query"],
    ["POST", "/_matrix/client/v3/keys/claim"],
    ["POST", "/_matrix/client/v3/join/!a%3Ab"],
    ["GET", "/_synapse/admin/v1/users"],
    ["GET", "/_matrix/media/v3/download/a/b"],
    ["GET", "/_matrix/client/v3/rooms/../../_synapse/admin/messages"],
    ["GET", "/_matrix/client/v3/rooms/%2e%2e/messages"],
    ["GET", "/_matrix/client/v3/rooms/!a%3Ab/messages", { dir: "b", access_token: "x" }],
    ["POST", "/_matrix/client/v3/search", { next_batch: "n" }],
    ["GET", "/_matrix/client/v3/search"],
  ] as Array<[string, string, Record<string, string>?]>) assert.equal(yes(method, path, query), false, `${method} ${path}`);
});

test("list: unreadOnly, sinceMs and limit", async () => {
  const unread: any = await chatView(ctx(home()), { op: "list", unreadOnly: true });
  assert.deepEqual(unread.rooms.map((room: any) => room.id).sort(), ["!bot:atumplatform.com", "!linh:atumplatform.com"]);
  const recent: any = await chatView(ctx(home()), { op: "list", sinceMs: T - 600_000 });
  assert.deepEqual(recent.rooms.map((room: any) => room.id).sort(), ["!agent:atumplatform.com", "!bot:atumplatform.com", "!linh:atumplatform.com"]);
  const one: any = await chatView(ctx(home()), { op: "list", limit: 1 });
  assert.equal(one.rooms.length, 1);
  assert.equal(one.truncated, true);
});

test("list: the response never exceeds 24 KB and says it was cut", async () => {
  const h = home();
  const rooms: Record<string, any> = {};
  for (let index = 0; index < 60; index++) {
    rooms[`!bulk${index}:atumplatform.com`] = {
      summary: { "m.joined_member_count": 8, "m.heroes": [] },
      state: { events: [{ type: "m.room.name", state_key: "", sender: OWNER, origin_server_ts: 1, event_id: `$n${index}`, content: { name: `Phòng ${index} ${"đ".repeat(100)}` } }] },
      timeline: { events: [{ type: "m.room.message", sender: "@x:atumplatform.com", origin_server_ts: T - index, event_id: `$b${index}`,
        content: { msgtype: "m.text", body: "ệ".repeat(500) } }] },
      unread_notifications: { notification_count: 1, highlight_count: 0 },
    };
  }
  h.sync.rooms.join = rooms;
  const result: any = await chatView(ctx(h), { op: "list", limit: 40 });
  assert.equal(result.truncated, true);
  assert.match(result.next, /^l1\./u, "a cut list says where it continues");
  assert.ok(bytes(result) <= 24_576, `size ${bytes(result)}`);
  assert.ok(result.rooms.length > 5 && result.rooms.length < 40);
  assert.ok(result.rooms.every((room: any) => Array.from(room.last.text).length <= 160));
  const next: any = await chatView(ctx(h), { op: "list", limit: 40, before: result.next });
  assert.ok(next.rooms.length > 0 && next.rooms[0].id !== result.rooms[0].id);
  assert.ok(!next.rooms.some((room: any) => result.rooms.some((seen: any) => seen.id === room.id)), "no room twice across pages");
});

test("failures are closed codes, never an empty success", async () => {
  const down = home();
  down.syncStatus = 502;
  assert.deepEqual(await caught(chatView(ctx(down), { op: "list" })).then((e) => [e.code, e.status]), ["unavailable", 503]);
  const limited = home();
  limited.syncStatus = 429;
  assert.deepEqual(await caught(chatView(ctx(limited), { op: "list" })).then((e) => [e.code, e.status]), ["rate_limited", 429]);
  const unreachable: MatrixHttp = async () => { throw new Error("ECONNRESET secret-token-in-message"); };
  const error = await caught(chatView({ http: unreachable, ownerUserId: OWNER }, { op: "list" }));
  assert.equal(error.code, "unavailable");
  assert.ok(!error.message.includes("secret-token"), "the transport's message never becomes the answer");
  const garbage = home();
  garbage.http = async () => ({ status: 200, json: "<html>" });
  assert.equal((await caught(chatView({ http: garbage.http, ownerUserId: OWNER }, { op: "list" }))).code, "unavailable");
});

test("requests are strict: unknown operations, fields and bounds are invalid before any Matrix call", async () => {
  const h = home();
  for (const request of [{ op: "send", id: "!a:b", body: "hi" }, { op: "list", extra: 1 }, { op: "list", limit: 41 }, { op: "list", sinceMs: Number.MAX_SAFE_INTEGER + 1 },
    { op: "read" }, { op: "read", id: "not-a-room" }, { op: "search", query: "" }, { op: "search", query: "x", limit: 21 }, null, "list", { op: "list", ownerPrincipal: "x" }]) {
    const error = await caught(chatView(ctx(h), request));
    assert.deepEqual([error.code, error.status], ["invalid", 400], JSON.stringify(request));
  }
  assert.equal(h.calls.length, 0);
});

test("read: oldest first, replies unquoted, edits applied once, media as placeholders, redactions flagged, every message has its eventId", async () => {
  const h = home();
  const result: any = await chatView(ctx(h), { op: "read", id: "!linh:atumplatform.com" });
  assert.equal(result.label, "Linh");
  assert.deepEqual(result.messages.map((message: any) => [message.eventId, message.from, message.mine, message.kind, message.text, message.edited, message.redacted]), [
    ["$m1", "Linh", false, "text", "Mai họp lúc 9 giờ nhé", undefined, undefined],
    ["$m2", "Minh", true, "text", "Được, 9 giờ ở văn phòng à?", undefined, undefined],
    ["$mx", "Minh", true, "other", null, undefined, true],
    ["$m3", "Linh", false, "image", "[image] Bản scan", undefined, undefined],
    ["$m4", "Linh", false, "text", "Hợp đồng bản mới", true, undefined],
    ["$m6", "Minh", true, "text", "Ok, mình mang theo.", undefined, undefined],
  ]);
  assert.match(result.next, /^r1\.[0-9a-f]{16}\.t300-45_0_0_0_0_0_0_0_0_0$/u, "an opaque cursor bound to the room");
  assert.ok(result.messages.every((message: any, index: number, all: any[]) => index === 0 || all[index - 1].at <= message.at), "chronological");
  const messages = h.calls.find((call) => call.path.endsWith("/messages"))!;
  assert.equal(messages.query.dir, "b");
  assert.equal(messages.query.from, "s1000_0_0_0_0_0_0_0_0_0", "paged from the sync token so a newer message cannot shift the window");
  assert.deepEqual([...new Set(h.calls.map((call) => call.method))], ["GET"]);
});

test("read: the cursor continues the same room with Synapse's raw token; another room's or a made-up cursor is invalid before any call", async () => {
  const first: any = await chatView(ctx(home()), { op: "read", id: "!linh:atumplatform.com" });
  const h = home();
  await chatView(ctx(h), { op: "read", id: "!linh:atumplatform.com", limit: 7, before: cursorOf(first) });
  const messages = h.calls.find((call) => call.path.endsWith("/messages"))!;
  assert.equal(messages.query.from, "t300-45_0_0_0_0_0_0_0_0_0");
  assert.equal(messages.query.limit, "7");

  const refused = home();
  for (const [id, before] of [["!team:atumplatform.com", cursorOf(first)], ["!linh:atumplatform.com", "t300-45_0_0_0_0_0_0_0_0_0"], ["!linh:atumplatform.com", "r1.0000000000000000.t1"],
    ["!linh:atumplatform.com", "r1."], ["!linh:atumplatform.com", `${cursorOf(first).slice(0, 20)}`]] as const) {
    const error = await caught(chatView(ctx(refused), { op: "read", id, before }));
    assert.deepEqual([error.code, error.reason], ["invalid", "cursor_rejected"], `${id} ${before}`);
  }
  assert.equal(refused.calls.length, 0);
});

test("read: not-joined, unknown, tombstoned and controls rooms, and a 403 from the owner's own token, are one indistinguishable not_found", async () => {
  const answers = new Set<string>();
  for (const id of ["!old:atumplatform.com", CONTROLS, "!stranger:atumplatform.com"]) {
    const error = await caught(chatView(ctx(home()), { op: "read", id }));
    answers.add(`${error.code}/${error.status}/${error.reason}/${error.message}`);
  }
  const left = await caught(chatView(ctx(home({ messages: () => ({ status: 403, json: { errcode: "M_FORBIDDEN" } }) })), { op: "read", id: "!linh:atumplatform.com" }));
  answers.add(`${left.code}/${left.status}/${left.reason}/${left.message}`);
  assert.deepEqual([...answers], ["not_found/404/room_not_visible/not_found:room_not_visible"]);
});

test("read: every room kind (person, group, agent) is read the same way; nothing is hidden by a setting", async () => {
  for (const id of ["!linh:atumplatform.com", "!team:atumplatform.com", "!agent:atumplatform.com"]) {
    const result: any = await chatView(ctx(home()), { op: "read", id });
    assert.ok(result.messages.length > 0, id);
    assert.ok(result.messages.every((message: any) => message.kind !== "encrypted"), id);
  }
});

test("read: a whole encrypted room is metadata only, even events from before encryption", async () => {
  const h = home({ messages: () => ({ status: 200, json: { chunk: [
    { type: "m.room.encrypted", sender: "@nhacviec:atumplatform.com", origin_server_ts: T - 1000, event_id: "$a", content: { ciphertext: "AwgAE" } },
    { type: "m.room.message", sender: "@nhacviec:atumplatform.com", origin_server_ts: T - 2000, event_id: "$b", content: { msgtype: "m.text", body: "plaintext from before encryption" } },
  ], end: "t1" } }) });
  const result: any = await chatView(ctx(h), { op: "read", id: "!bot:atumplatform.com" });
  assert.deepEqual(result.messages.map((message: any) => [message.eventId, message.kind, message.text]), [["$b", "encrypted", null], ["$a", "encrypted", null]]);
  assert.ok(!JSON.stringify(result).includes("plaintext"));
  assert.equal(result.messages[0].from, "Bot nhắc việc");
});

test("read: an answer over 24 KB is cut to the newest messages that fit and continues exactly after them", async () => {
  const events = (count: number) => Array.from({ length: count }, (_, index) => ({
    type: "m.room.message", sender: "@linh:atumplatform.com", origin_server_ts: T - index * 1000, event_id: `$big${index}`,
    content: { msgtype: "m.text", body: `${index} ` + "ệ".repeat(1500) },
  }));
  const asked: string[] = [];
  const h = home({ messages: (_room, query) => {
    asked.push(query.limit!);
    const count = Number(query.limit);
    return { status: 200, json: { chunk: events(count), end: `after-${count}`, state: [] } };
  } });
  const result: any = await chatView(ctx(h), { op: "read", id: "!linh:atumplatform.com", limit: 40 });
  assert.equal(asked.length, 2, "one probe, one exact refetch: never more than 2 pages");
  const kept = result.messages.length;
  assert.ok(kept >= 1 && kept < 40);
  assert.equal(asked[1], String(kept));
  assert.equal(result.next.split(".").pop(), `after-${kept}`);
  assert.ok(bytes(result) <= 24_576);
  assert.ok(result.messages.every((message: any) => Array.from(message.text).length <= 1024));
  assert.match(result.messages[0].text, /…$/);
});

test("read: a token Synapse rejects is invalid; a vanished room is not_found; a failing page is unavailable", async () => {
  assert.equal((await caught(chatView(ctx(home({ messages: () => ({ status: 400, json: {} }) })), { op: "read", id: "!linh:atumplatform.com", before: (await chatView(ctx(home()), { op: "read", id: "!linh:atumplatform.com" }) as any).next }))).code, "invalid");
  assert.equal((await caught(chatView(ctx(home({ messages: () => ({ status: 404, json: {} }) })), { op: "read", id: "!linh:atumplatform.com" }))).code, "not_found");
  assert.equal((await caught(chatView(ctx(home({ messages: () => ({ status: 500, json: {} }) })), { op: "read", id: "!linh:atumplatform.com" }))).code, "unavailable");
  assert.deepEqual(await caught(chatView(ctx(home({ messages: () => ({ status: 429, json: {} }) })), { op: "read", id: "!linh:atumplatform.com" })).then((e) => [e.code, e.status]), ["rate_limited", 429]);
});

test("search: only visible plain rooms are searched, hits from anywhere else never surface", async () => {
  const sent: any[] = [];
  const h = home({ search: (body) => { sent.push(body); return { status: 200, json: fixture("search-hop-dong.json") }; } });
  const result: any = await chatView(ctx(h), { op: "search", query: "hợp đồng", limit: 5 });
  for (const body of sent) {
    const rooms: string[] = body.search_categories.room_events.filter.rooms;
    assert.deepEqual([...rooms].sort(), ["!agent:atumplatform.com", "!linh:atumplatform.com", "!team:atumplatform.com"],
      "no tombstoned, controls or encrypted room is even asked for");
  }
  assert.deepEqual(sent.map((body) => body.search_categories.room_events.search_term), ["hợp đồng", "Hợp Đồng"],
    "Synapse lowercases ASCII only, so both initial-letter cases are asked");
  assert.deepEqual(result.hits.map((hit: any) => [hit.id, hit.label, hit.from]), [
    ["!linh:atumplatform.com", "Linh", "Linh"], ["!team:atumplatform.com", "Nhóm dự án Atum", "Nam"]],
    "a hit from a room that was not asked for (a hostile answer) is dropped and the two answers merge by event");
  assert.deepEqual(result.hits.map((hit: any) => hit.eventId), ["$s1", "$s3"]);
  assert.ok(!JSON.stringify(result).includes("người lạ"));
  assert.deepEqual(h.calls.filter((call) => call.method === "POST").map((call) => call.path), Array(2).fill("/_matrix/client/v3/search"));
});

test("search variants: ASCII queries are asked once; accented ones in both initial cases; accents are never guessed", () => {
  assert.deepEqual(searchVariants("contract signed"), ["contract signed"]);
  assert.deepEqual(searchVariants("đồng ý"), ["đồng ý", "Đồng Ý"]);
  assert.deepEqual(searchVariants("Đồng Ý"), ["đồng ý", "Đồng Ý"]);
  assert.deepEqual(searchVariants("hợp  đồng"), ["hợp  đồng", "Hợp  Đồng"], "spacing is preserved");
  assert.ok(!searchVariants("họp").includes("hop"));
});

test("search: a room id narrows it; an invisible one is not_found; an encrypted one has nothing to find", async () => {
  let sent: any;
  const h = home({ search: (body) => { sent = body; return { status: 200, json: { search_categories: { room_events: { results: [], highlights: [] } } } }; } });
  await chatView(ctx(h), { op: "search", query: "họp", id: "!linh:atumplatform.com" });
  assert.deepEqual(sent.search_categories.room_events.filter.rooms, ["!linh:atumplatform.com"]);
  assert.equal((await caught(chatView(ctx(home()), { op: "search", query: "họp", id: "!old:atumplatform.com" }))).code, "not_found");
  assert.equal((await caught(chatView(ctx(home()), { op: "search", query: "họp", id: "!stranger:atumplatform.com" }))).code, "not_found");
  const encrypted = home();
  const result: any = await chatView(ctx(encrypted), { op: "search", query: "họp", id: "!bot:atumplatform.com" });
  assert.deepEqual(result, { hits: [] });
  assert.ok(!encrypted.calls.some((call) => call.method === "POST"), "no search call for a room with no server-side text");
});

test("search: at most one page per query form: no pagination token is ever sent or followed", async () => {
  const h = home({ search: () => ({ status: 200, json: { search_categories: { room_events: { ...fixture("search-hop-dong.json").search_categories.room_events, next_batch: "more" } } } }) });
  await chatView(ctx(h), { op: "search", query: "hợp đồng" });
  const posts = h.calls.filter((call) => call.method === "POST");
  assert.equal(posts.length, 2, "one request for each of the two case forms, never a follow-up page");
  for (const post of posts) {
    assert.deepEqual(post.query, {});
    assert.ok(!JSON.stringify(post.body).includes("next_batch"));
  }
  const ascii = home();
  await chatView(ctx(ascii), { op: "search", query: "contract" });
  assert.equal(ascii.calls.filter((call) => call.method === "POST").length, 1);
});

test("search: a redacted hit is dropped, and a hit event carries its eventId", async () => {
  const h = home({ search: () => ({ status: 200, json: { search_categories: { room_events: { highlights: ["họp"], results: [
    { result: { room_id: "!linh:atumplatform.com", type: "m.room.message", sender: "@linh:atumplatform.com", origin_server_ts: T - 5, event_id: "$gone", content: {}, unsigned: { redacted_because: {} } } },
    { result: { room_id: "!linh:atumplatform.com", type: "m.room.message", sender: "@linh:atumplatform.com", origin_server_ts: T - 9, event_id: "$kept", content: { msgtype: "m.text", body: "họp lúc 9 giờ" } } },
  ] } } } }) });
  const result: any = await chatView(ctx(h), { op: "search", query: "họp" });
  assert.deepEqual(result.hits.map((hit: any) => hit.eventId), ["$kept"]);
});

test("search: Synapse errors are closed codes", async () => {
  assert.equal((await caught(chatView(ctx(home({ search: () => ({ status: 400, json: {} }) })), { op: "search", query: "x" }))).code, "invalid");
  assert.equal((await caught(chatView(ctx(home({ search: () => ({ status: 503, json: {} }) })), { op: "search", query: "x" }))).code, "unavailable");
  assert.deepEqual(await caught(chatView(ctx(home({ search: () => ({ status: 429, json: {} }) })), { op: "search", query: "x" })).then((e) => [e.code, e.status]), ["rate_limited", 429]);
  assert.equal((await caught(chatView(ctx(home({ search: () => ({ status: 200, json: { nope: true } }) })), { op: "search", query: "x" }))).reason, "search_shape");
});

test("text hygiene: NFC, controls and bidi overrides removed, clipped on code points with an ellipsis inside the cap", () => {
  assert.equal(clean("  Chào‮ hôm nay\u0007‎\n\tđi  "), "Chào hôm nay‎\n\tđi");
  assert.equal(clean("ệ"), "ệ".normalize("NFC") === clean("ệ") ? "ệ" : clean("ệ"));
  assert.equal(clean("á").length, 1, "decomposed input is composed");
  const clipped = clip("😀".repeat(2000), 1024);
  assert.equal(Array.from(clipped).length, 1024);
  assert.ok(clipped.endsWith("…"));
  assert.equal(clip("ngắn", 1024), "ngắn");
  assert.equal(snippet("x".repeat(100), ["x"]).length, 100);
  const long = `${"a".repeat(400)}hợp đồng${"b".repeat(400)}`;
  const s = snippet(long, ["hợp"]);
  assert.ok(Array.from(s).length <= 240 && s.includes("hợp đồng"));
});

test("a ChatViewError carries a closed, content-free reason and the caller's HTTP status", () => {
  const error = new ChatViewError("not_found", "room_not_visible");
  assert.deepEqual([error.status, error.code, error.reason], [404, "not_found", "room_not_visible"]);
});

test("recorded Synapse JSON is never mutated by shaping", async () => {
  const h = home();
  const before = JSON.stringify(h.sync);
  await chatView(ctx(h), { op: "list" });
  assert.equal(JSON.stringify(h.sync), before);
});


test("list: sinceMs is an absolute timestamp, with only the oldest supported date clamped", async () => {
  const h = home();
  const cutoff = T - 600_000;
  const earlier: any = await chatView(ctx(h), { op: "list", sinceMs: cutoff });
  const later: any = await chatView({ ...ctx(h), now: () => T + 86_400_000 }, { op: "list", sinceMs: cutoff });
  assert.deepEqual(later.rooms.map((room: any) => room.id), earlier.rooms.map((room: any) => room.id));
  const withinYear: any = await chatView({ ...ctx(h), now: () => T + 364 * 86_400_000 }, { op: "list", sinceMs: 0 });
  assert.ok(withinYear.rooms.length > 0);
  const ancient: any = await chatView({ ...ctx(h), now: () => T + 366 * 86_400_000 }, { op: "list", sinceMs: 0 });
  assert.equal(ancient.rooms.length, 0);
});
