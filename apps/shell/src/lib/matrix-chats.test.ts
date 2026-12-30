import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { matrixChats, CHATS_PER_MINUTE, CHATS_MAX_IN_FLIGHT } from "./matrix-chats.ts";
import type { MatrixChatsDomain } from "./matrix-chats.ts";
import { matrixDomainHandler } from "./matrix-authority.ts";
import type { MatrixAuthorityConfig, Rpc } from "./matrix-authority.ts";

const fixture = (name: string) => JSON.parse(readFileSync(new URL(`../../test/fixtures/chat-view/${name}`, import.meta.url), "utf8"));
const issuer = "https://mas.test/";
const principal = "25600000-0000-4000-8000-000000000001";
const agent = "25600000-0000-4000-8000-000000000002";
const owner = { principal, issuer, masUser: "OWNER" };
const identity = { issuer, subject: "OWNER", principal };
const OP = "25600000-0000-4000-8000-0000000000a1";
const DEVICE = "ATUMCV0123456789ABCDEF";

interface World {
  rpc: Rpc;
  mas: any;
  fetch: typeof fetch;
  rpcCalls: string[];
  fetched: Array<{ method: string; path: string }>;
  reports: Array<{ event: string; fields: Record<string, unknown> }>;
  rate: { allowed: boolean; throws: boolean };
  env: { enabled: boolean; origin: string | undefined };
  /** Replace `promise` to hold every Synapse answer until it settles. */
  hold: { promise: Promise<void> };
  chats: MatrixChatsDomain;
}

function world(): World {
  const rpcCalls: string[] = [], fetched: World["fetched"] = [], reports: World["reports"] = [];
  const rate = { allowed: true, throws: false };
  const env = { enabled: true, origin: "https://chat.test" as string | undefined };
  const hold = { promise: Promise.resolve() };
  const rpc: Rpc = async (name, args) => {
    rpcCalls.push(name);
    if (name === "check_rate_limit") {
      assert.deepEqual(args, { bucket_key: `chat-view:${principal}`, limit_count: CHATS_PER_MINUTE, window_seconds: 60 });
      if (rate.throws) throw new Error("db down");
      return [{ allowed: rate.allowed, remaining: 0, retry_after_seconds: 17 }];
    }
    if (name === "chat_view_begin") return { action: "create", operationId: OP, deviceId: DEVICE, sessionId: null };
    if (name === "chat_view_finish") return true;
    if (name === "chat_view_abandon") return true;
    if (name === "agent_chat_company_spaces") {
      assert.equal(args.p_owner, principal);
      assert.ok(Array.isArray(args.p_rooms) && args.p_rooms.length > 0);
      return (args.p_rooms as string[]).includes("!team:atumplatform.com") ? { "!team:atumplatform.com": {
        kind: "company", companyId: "75000000-0000-4000-8000-000000000001", name: "Anka Studio",
      } } : {};
    }
    if (name === "chat_memory_list") return { v: 1, revision: 0, rooms: [], collectorRooms: [] };
    if (name === "matrix_resolve_principal") return identity;
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas = {
    async introspect() { return { active: true, client_id: "native", sub: "OWNER", token_type: "access_token", scope: "openid",
      nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 60 }; },
    async userStatus() { return "active" as const; },
    async session(action: string) { return action === "revoke" ? null : { data: { id: "MASSESSION1", attributes: {
      access_token: "syt_secret_token", expires_at: new Date(Date.now() + 3_600_000).toISOString() } } }; },
    async userMatrixId() { return "@minh:atumplatform.com"; },
    async agentUser() { return { id: "", matrixUser: "" }; },
  };
  const homeserver = (async (input: URL | string, init?: RequestInit) => {
    const url = new URL(String(input));
    fetched.push({ method: String(init?.method), path: url.pathname });
    await hold.promise;
    assert.equal(new Headers(init?.headers).get("authorization"), "Bearer syt_secret_token");
    if (url.pathname === "/_matrix/client/v3/sync") return Response.json(fixture("sync-initial.json"));
    if (url.pathname.endsWith("/messages")) return Response.json(fixture("room-messages-linh.json"));
    if (url.pathname === "/_matrix/client/v3/search") return Response.json(fixture("search-hop-dong.json"));
    return new Response("{}", { status: 404 });
  }) as typeof fetch;
  const chats = matrixChats({ rpc, mas, enabled: () => env.enabled, homeserverUrl: () => env.origin, fetch: homeserver,
    report: (event, fields) => { reports.push({ event, fields: { ...fields } }); } });
  return { rpc, mas, fetch: homeserver, rpcCalls, fetched, reports, rate, env, hold, chats };
}

test("the runner answers a list from the owner's own session, with the contract's shape and one structure-only log line", async () => {
  const w = world();
  const answer = await w.chats(owner, { op: "list" }, { route: "native", agent });
  assert.equal(answer.status, 200);
  const body: any = answer.body;
  assert.ok(body.rooms.length > 0 && body.truncated === false);
  assert.equal(body.rooms.find((room: any) => room.id === "!team:atumplatform.com").space.name, "Anka Studio");
  assert.ok(w.fetched.every((call) => call.method === "GET"));
  assert.deepEqual(w.rpcCalls.filter((name) => name.startsWith("chat_view_")), ["chat_view_begin", "chat_view_finish"]);
  const lines = w.reports.filter((report) => report.event === "atum_chat_view");
  assert.equal(lines.length, 1);
  assert.deepEqual(Object.keys(lines[0]!.fields).sort(), ["agent", "bytes", "homeserverCalls", "ms", "op", "reason", "rooms", "route", "status"]);
  assert.equal(lines[0]!.fields.agent, agent);
  assert.equal(lines[0]!.fields.reason, "ok");
  const text = JSON.stringify(w.reports);
  for (const content of ["Linh", "họp", "hợp đồng", "!linh", "syt_secret_token", "MASSESSION1", DEVICE, principal]) {
    assert.ok(!text.includes(content), `${content} must never reach a log line`);
  }
});

test("a second call from the same owner reuses the session: no new begin", async () => {
  const w = world();
  await w.chats(owner, { op: "list" }, { route: "native" });
  await w.chats(owner, { op: "read", id: "!linh:atumplatform.com" }, { route: "native" });
  assert.equal(w.rpcCalls.filter((name) => name === "chat_view_begin").length, 1);
});

test("host scheduled access is marked in the existing structure-only audit without changing scope", async () => {
  const w = world();
  const scheduled = await w.chats(owner, { op: "list" }, { route: "cloud", agent, source: "schedule" });
  const foreground = await w.chats(owner, { op: "list" }, { route: "cloud", agent, source: "owner_turn" });
  assert.deepEqual(scheduled, foreground, "the identical owner reader grants identical visibility");
  const lines = w.reports.filter(report => report.event === "atum_chat_view");
  assert.deepEqual(lines.map(line => line.fields.source), ["schedule", "owner_turn"]);
  assert.deepEqual(Object.keys(lines[0]!.fields).sort(),
    ["agent", "bytes", "homeserverCalls", "ms", "op", "reason", "rooms", "route", "source", "status"]);
});

test("rate limit: over budget is rate_limited with Retry-After and touches neither MAS nor Synapse; a broken limiter is unavailable", async () => {
  const limited = world();
  limited.rate.allowed = false;
  const answer = await limited.chats(owner, { op: "list" }, { route: "native" });
  assert.deepEqual([answer.status, answer.body, answer.headers], [429, { error: "rate_limited" }, { "Retry-After": "17" }]);
  assert.deepEqual(limited.fetched, []);
  assert.ok(!limited.rpcCalls.some((name) => name.startsWith("chat_view_")));

  const broken = world();
  broken.rate.throws = true;
  const down = await broken.chats(owner, { op: "list" }, { route: "native" });
  assert.deepEqual([down.status, down.body], [503, { error: "unavailable" }]);
  assert.deepEqual(broken.fetched, []);
});

test("unconfigured or switched off is the closed unavailable, never an empty list", async () => {
  for (const mutate of [(w: World) => { w.env.enabled = false; }, (w: World) => { w.env.origin = undefined; }]) {
    const w = mutate === undefined ? world() : world();
    mutate(w);
    const answer = await w.chats(owner, { op: "list" }, { route: "native" });
    assert.deepEqual([answer.status, answer.body], [503, { error: "unavailable" }]);
    assert.deepEqual(w.rpcCalls, []);
  }
});

test("an invalid request is a 400 {error:invalid}; an upstream failure is a 503 {error:unavailable} with a closed reason", async () => {
  const w = world();
  const invalid = await w.chats(owner, { op: "send", id: "!a:b" }, { route: "native" });
  assert.deepEqual([invalid.status, invalid.body], [400, { error: "invalid" }]);
  const down = world();
  down.mas.session = async () => { throw new Error("MAS down"); };
  const unavailable = await down.chats(owner, { op: "list" }, { route: "native" });
  assert.deepEqual([unavailable.status, unavailable.body], [503, { error: "unavailable" }]);
  assert.equal(down.reports.find((report) => report.event === "atum_chat_view")!.fields.reason, "session_mas_failed");
});

test("a diagnostic reporter that throws never changes the answer", async () => {
  const w = world();
  const chats = matrixChats({ rpc: w.rpc, mas: w.mas, enabled: () => true, homeserverUrl: () => "https://chat.test", fetch: w.fetch,
    report: () => { throw new Error("log sink down"); } });
  assert.equal((await chats(owner, { op: "list" }, { route: "native" })).status, 200);
});

// ── the native front: POST /api/matrix/v1/chats ─────────────────────────────────────────────────

const config: MatrixAuthorityConfig = { issuer, nativeClientId: "native", introspectionClientId: "reader", introspectionClientSecret: "r",
  operatorClientId: "operator", operatorClientSecret: "o", adminBaseUrl: "https://admin.test/" };
const nativeHandler = (w: World, chats: MatrixChatsDomain | undefined | null = w.chats) =>
  (matrixDomainHandler as (...args: unknown[]) => (request: Request, resource: unknown) => Promise<Response>)(
    config, w.mas, w.rpc, ...Array(19).fill(undefined), chats ?? undefined);
const post = (body: unknown, headers: Record<string, string> = {}, url = "https://api.test/api/matrix/v1/chats") =>
  new Request(url, { method: "POST", headers: { authorization: "Bearer test", "content-type": "application/json", ...headers },
    body: typeof body === "string" ? body : JSON.stringify(body) });

test("native POST /chats: the owner's token reaches the shaper; the calling agent is audit only", async () => {
  const w = world();
  const response = await nativeHandler(w)(post({ op: "list", limit: 2 }, { "atum-agent": agent }), "chats");
  assert.equal(response.status, 200);
  assert.equal(response.headers.get("cache-control"), "no-store");
  const body: any = await response.json();
  assert.equal(body.rooms.length, 2);
  assert.equal(body.truncated, true);
  assert.equal(w.reports.find((report) => report.event === "atum_chat_view")!.fields.agent, agent);
  // An unrelated or malformed agent header grants nothing and is not logged.
  const other = await nativeHandler(w)(post({ op: "list" }, { "atum-agent": "not-a-uuid" }), "chats");
  assert.equal(other.status, 200);
  assert.equal(w.reports.filter((report) => report.event === "atum_chat_view").at(-1)!.fields.agent, "none");
});

test("native POST /chats refuses everything but a strict JSON POST, and any ambient browser authority", async () => {
  const w = world();
  const handle = nativeHandler(w);
  const get = await handle(new Request("https://api.test/api/matrix/v1/chats", { headers: { authorization: "Bearer test" } }), "chats");
  assert.deepEqual([get.status, await get.json()], [400, { error: "invalid" }]);
  const query = await handle(post({ op: "list" }, {}, "https://api.test/api/matrix/v1/chats?owner=forged"), "chats");
  assert.equal(query.status, 400);
  const text = await handle(post("{}", { "content-type": "text/plain" }), "chats");
  assert.equal(text.status, 400);
  const malformed = await handle(post("{not json"), "chats");
  assert.deepEqual([malformed.status, await malformed.json()], [400, { error: "invalid" }]);
  const huge = await handle(post({ op: "search", query: "x".repeat(5000) }), "chats");
  assert.equal(huge.status, 400);
  assert.equal((await handle(post({ op: "list" }, { cookie: "session=forged" }), "chats")).status, 403);
  assert.equal((await handle(post({ op: "list" }, { "x-atum-principal": principal }), "chats")).status, 403);
  assert.equal((await handle(post({ op: "list" }, { origin: "https://evil.test" }), "chats")).status, 403);
  assert.equal((await handle(new Request("https://api.test/api/matrix/v1/chats", { method: "POST", body: "{}", headers: { "content-type": "application/json" } }), "chats")).status, 401);
  assert.deepEqual(w.fetched, [], "none of these reached Synapse");
});

test("native POST /chats without the composition is unavailable, and a contract error keeps its own body and status", async () => {
  const w = world();
  assert.equal((await nativeHandler(w, null)(post({ op: "list" }), "chats")).status, 503);
  w.rate.allowed = false;
  const limited = await nativeHandler(w)(post({ op: "list" }), "chats");
  assert.deepEqual([limited.status, limited.headers.get("retry-after"), await limited.json()], [429, "17", { error: "rate_limited" }]);
  const invalid = await nativeHandler(world())(post({ op: "read" }), "chats");
  assert.deepEqual([invalid.status, await invalid.json()], [400, { error: "invalid" }]);
});

test("native POST /chats: a room that is not joined (or unknown) is not_found, the same answer for every id", async () => {
  const w = world();
  const stranger = await nativeHandler(w)(post({ op: "read", id: "!stranger:atumplatform.com" }), "chats");
  const unknown = await nativeHandler(w)(post({ op: "read", id: "!nowhere:atumplatform.com" }), "chats");
  assert.deepEqual([stranger.status, await stranger.json()], [unknown.status, await unknown.json()]);
  assert.equal(stranger.status, 404);
});

test("in flight: at most 2 operations per owner at once; a third is rate_limited (Retry-After 1) and touches nothing; the slot frees when one ends", async () => {
  const w = world();
  let release!: () => void;
  w.hold.promise = new Promise<void>((resolve) => { release = resolve; });
  const running = Array.from({ length: CHATS_MAX_IN_FLIGHT }, () => w.chats(owner, { op: "list" }, { route: "native" }));
  await new Promise((resolve) => setTimeout(resolve, 20));
  const before = w.rpcCalls.length;
  const third = await w.chats(owner, { op: "list" }, { route: "native" });
  assert.deepEqual([third.status, third.body, third.headers], [429, { error: "rate_limited" }, { "Retry-After": "1" }]);
  assert.equal(w.rpcCalls.length, before, "refused before the rate limiter, MAS and Synapse");
  const other = { ...owner, principal: "25600000-0000-4000-8000-0000000000ff" };
  assert.notEqual((await Promise.race([w.chats(other, { op: "list" }, { route: "native" }), new Promise<{ status: number }>((r) => setTimeout(() => r({ status: 0 }), 50))])).status, 429,
    "another owner is not counted");
  release();
  assert.deepEqual((await Promise.all(running)).map((answer) => answer.status), [200, 200]);
  w.hold.promise = Promise.resolve();
  assert.equal((await w.chats(owner, { op: "list" }, { route: "native" })).status, 200);
});

test("in flight: a failing operation still frees its slot", async () => {
  const w = world();
  w.env.enabled = true;
  w.rate.throws = true;
  for (let index = 0; index < CHATS_MAX_IN_FLIGHT + 2; index++) assert.equal((await w.chats(owner, { op: "list" }, { route: "native" })).status, 503);
});
