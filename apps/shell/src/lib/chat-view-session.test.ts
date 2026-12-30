import assert from "node:assert/strict";
import { test } from "node:test";
import { chatViewSessions } from "./chat-view-session.ts";
import type { ChatViewOwner } from "./chat-view-session.ts";
import type { Rpc } from "./matrix-authority.ts";

const SYNC = { query: { set_presence: "offline" } };

const owner: ChatViewOwner = { principal: "25500000-0000-4000-8000-000000000001", issuer: "https://mas.test/", masUser: "OWNER" };
const DEVICE = "ATUMCV0123456789ABCDEF";
const OP = "25500000-0000-4000-8000-0000000000a1";
const T0 = 1_792_000_000_000;

function fixture(options: { begins?: Array<Record<string, unknown>>; finish?: boolean; masFailsOn?: string[] } = {}) {
  const clock = { now: T0 };
  const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
  const masCalls: Array<{ action: string; binding: any }> = [];
  const reports: Array<{ event: string; fields: unknown }> = [];
  const fetched: Array<{ url: string; method: string; authorization: string | null; redirect: string | undefined; body: unknown }> = [];
  const begins = [...(options.begins ?? [{ action: "create", operationId: OP, deviceId: DEVICE, sessionId: null }])];
  let issued = 0;
  const rpc: Rpc = async (name, args) => {
    calls.push({ name, args });
    if (name === "chat_view_begin") return begins.length > 1 ? begins.shift() : begins[0];
    if (name === "chat_view_finish") return options.finish ?? true;
    if (name === "chat_view_abandon") return true;
    throw new Error(`unexpected RPC ${name}`);
  };
  const mas = {
    session: async (action: string, binding: any) => {
      masCalls.push({ action, binding });
      if (options.masFailsOn?.includes(action)) throw new Error("MAS down");
      if (action === "revoke") return null;
      issued++;
      return { data: { id: binding.sessionId ?? "MASSESSION1", attributes: {
        access_token: `token-${issued}`, expires_at: new Date(clock.now + 3_600_000).toISOString() } } };
    },
    userMatrixId: async () => "@minh:atumplatform.com",
  };
  let answers: Array<{ status: number; body: unknown }> = [{ status: 200, body: { ok: true } }];
  const transport = (async (url: URL, init: RequestInit) => {
    fetched.push({ url: String(url), method: String(init.method), authorization: new Headers(init.headers).get("authorization"),
      redirect: init.redirect, body: init.body });
    const answer = answers.length > 1 ? answers.shift()! : answers[0]!;
    return new Response(JSON.stringify(answer.body), { status: answer.status });
  }) as typeof fetch;
  const sessions = chatViewSessions({ mas: mas as never, rpc, homeserverUrl: "https://chat.test", fetch: transport,
    now: () => clock.now, report: (event, fields) => { reports.push({ event, fields }); } });
  return { sessions, calls, masCalls, fetched, reports, clock, answers: (value: typeof answers) => { answers = value; } };
}

test("the first read creates the owner's one device, records it, and signs the read with the token it got", async () => {
  const f = fixture();
  const http = f.sessions.http(owner);
  const response = await http("GET", "/_matrix/client/v3/sync", { query: { timeout: "0", set_presence: "offline" } });
  assert.equal(response.status, 200);
  assert.deepEqual(f.calls.map((call) => call.name), ["chat_view_begin", "chat_view_finish"]);
  assert.deepEqual(f.calls[0]!.args, { p_owner: owner.principal, p_issuer: owner.issuer, p_subject: "OWNER" });
  assert.equal(f.masCalls[0]!.action, "create");
  assert.deepEqual({ ...f.masCalls[0]!.binding }, { kind: "chat_view", masUser: "OWNER", deviceId: DEVICE, sessionId: null });
  assert.deepEqual(f.calls[1]!.args, { p_owner: owner.principal, p_operation: OP, p_session: "MASSESSION1",
    p_expires: new Date(T0 + 3_600_000).toISOString() });
  assert.deepEqual(f.fetched.map((entry) => [entry.method, entry.url, entry.authorization, entry.redirect]),
    [["GET", "https://chat.test/_matrix/client/v3/sync?timeout=0&set_presence=offline", "Bearer token-1", "manual"]]);
});

test("a second read reuses the in-memory token: one device, one begin, no new MAS call", async () => {
  const f = fixture();
  const http = f.sessions.http(owner);
  await http("GET", "/_matrix/client/v3/sync", SYNC);
  await http("GET", "/_matrix/client/v3/sync", SYNC);
  assert.equal(f.calls.filter((call) => call.name === "chat_view_begin").length, 1);
  assert.equal(f.masCalls.length, 1);
  assert.equal(f.fetched.length, 2);
});

test("near expiry the same device is regenerated, never a new one", async () => {
  const f = fixture({ begins: [
    { action: "create", operationId: OP, deviceId: DEVICE, sessionId: null },
    { action: "rotate", operationId: "25500000-0000-4000-8000-0000000000a2", deviceId: DEVICE, sessionId: "MASSESSION1" },
  ] });
  const http = f.sessions.http(owner);
  await http("GET", "/_matrix/client/v3/sync", SYNC);
  f.clock.now += 3_600_000 - 60_000; // inside the two-minute refresh margin
  await http("GET", "/_matrix/client/v3/sync", SYNC);
  assert.deepEqual(f.masCalls.map((call) => call.action), ["create", "rotate"]);
  assert.equal(f.masCalls[1]!.binding.sessionId, "MASSESSION1");
  assert.equal(f.masCalls[1]!.binding.deviceId, DEVICE);
  assert.equal(f.fetched[1]!.authorization, "Bearer token-2");
});

test("a 401 means a newer instance superseded the token: regenerate once and retry; a second 401 is returned", async () => {
  const f = fixture({ begins: [
    { action: "create", operationId: OP, deviceId: DEVICE, sessionId: null },
    { action: "rotate", operationId: "25500000-0000-4000-8000-0000000000a2", deviceId: DEVICE, sessionId: "MASSESSION1" },
    { action: "rotate", operationId: "25500000-0000-4000-8000-0000000000a3", deviceId: DEVICE, sessionId: "MASSESSION1" },
  ] });
  f.answers([{ status: 401, body: { errcode: "M_UNKNOWN_TOKEN" } }, { status: 200, body: { ok: true } }]);
  const response = await f.sessions.http(owner)("GET", "/_matrix/client/v3/sync", SYNC);
  assert.equal(response.status, 200);
  assert.deepEqual(f.fetched.map((entry) => entry.authorization), ["Bearer token-1", "Bearer token-2"]);

  const g = fixture();
  g.answers([{ status: 401, body: {} }]);
  const stuck = await g.sessions.http(owner)("GET", "/_matrix/client/v3/sync", SYNC);
  assert.equal(stuck.status, 401);
  assert.equal(g.fetched.length, 2, "exactly one retry");
});

test("concurrent first reads share one begin, one MAS create and one device", async () => {
  const f = fixture();
  const http = f.sessions.http(owner);
  await Promise.all([http("GET", "/_matrix/client/v3/sync", SYNC), http("GET", "/_matrix/client/v3/sync", SYNC), http("GET", "/_matrix/client/v3/sync", SYNC)]);
  assert.equal(f.calls.filter((call) => call.name === "chat_view_begin").length, 1);
  assert.equal(f.masCalls.length, 1);
});

test("a MAS failure is closed; a failed rotation retires the session so the next begin creates afresh", async () => {
  const create = fixture({ masFailsOn: ["create"] });
  await assert.rejects(create.sessions.http(owner)("GET", "/_matrix/client/v3/sync", SYNC), (error: any) => error.code === "unavailable" && error.reason === "session_mas_failed");
  assert.deepEqual(create.calls.map((call) => call.name), ["chat_view_begin"], "an unknown create is left to the database's 30 s fence");
  assert.equal(create.fetched.length, 0);

  const rotate = fixture({ begins: [{ action: "rotate", operationId: OP, deviceId: DEVICE, sessionId: "MASSESSION1" }], masFailsOn: ["rotate"] });
  await assert.rejects(rotate.sessions.http(owner)("GET", "/_matrix/client/v3/sync", SYNC), (error: any) => error.reason === "session_mas_failed");
  assert.deepEqual(rotate.calls.map((call) => call.name), ["chat_view_begin", "chat_view_abandon"]);
  assert.deepEqual(rotate.masCalls.map((call) => call.action), ["rotate", "revoke"]);
});

test("a credential the database will not record is revoked and never used", async () => {
  const f = fixture({ finish: false });
  await assert.rejects(f.sessions.http(owner)("GET", "/_matrix/client/v3/sync", SYNC), (error: any) => error.reason === "session_finish_rejected");
  assert.deepEqual(f.masCalls.map((call) => call.action), ["create", "revoke"]);
  assert.equal(f.fetched.length, 0);
});

test("a rotation that answers for another session, or an expiry beyond the hour, is refused and revoked", async () => {
  const mismatch = chatViewSessions({ rpc: async (name) => name === "chat_view_begin" ? { action: "rotate", operationId: OP, deviceId: DEVICE, sessionId: "MASSESSION1" } : true,
    mas: { session: async (action: string) => action === "revoke" ? null : { data: { id: "SOMEOTHER", attributes: { access_token: "t", expires_at: new Date(T0 + 3_000_000).toISOString() } } },
      userMatrixId: async () => "@a:b" } as never,
    homeserverUrl: "https://chat.test", now: () => T0, fetch: (async () => Response.json({})) as typeof fetch });
  await assert.rejects(mismatch.http(owner)("GET", "/_matrix/client/v3/sync", SYNC), (error: any) => error.reason === "session_credential_invalid");

  const far = chatViewSessions({ rpc: async (name) => name === "chat_view_begin" ? { action: "create", operationId: OP, deviceId: DEVICE, sessionId: null } : true,
    mas: { session: async (action: string) => action === "revoke" ? null : { data: { id: "S1", attributes: { access_token: "t", expires_at: new Date(T0 + 7_200_000).toISOString() } } },
      userMatrixId: async () => "@a:b" } as never,
    homeserverUrl: "https://chat.test", now: () => T0, fetch: (async () => Response.json({})) as typeof fetch });
  await assert.rejects(far.http(owner)("GET", "/_matrix/client/v3/sync", SYNC), (error: any) => error.reason === "session_credential_invalid");
});

test("a malformed begin from the database is refused before MAS is touched", async () => {
  for (const bad of [{ action: "create", operationId: "x", deviceId: DEVICE, sessionId: null },
    { action: "create", operationId: OP, deviceId: "NOTADEVICE", sessionId: null },
    { action: "rotate", operationId: OP, deviceId: DEVICE, sessionId: null },
    { action: "create", operationId: OP, deviceId: DEVICE, sessionId: "MASSESSION1" }, null, "create"]) {
    const f = fixture({ begins: [bad as never] });
    await assert.rejects(f.sessions.http(owner)("GET", "/_matrix/client/v3/sync", SYNC), (error: any) => error.reason === "session_begin_shape", JSON.stringify(bad));
    assert.equal(f.masCalls.length, 0);
  }
});

test("only the client API is reachable: another path or a traversal is refused before any request", async () => {
  const f = fixture();
  for (const path of ["/_synapse/admin/v1/users", "/_matrix/client/v3/../../_synapse/admin", "/_matrix/media/v3/download/x/y", "/_matrix/client/v3/keys/query", "/_matrix/client/v3/rooms/!a%3Ab/read_markers", "/_matrix/client/v3/rooms/!a%3Ab/receipt/m.read/$e", "/_matrix/client/v3/presence/@a:b/status"]) {
    await assert.rejects(f.sessions.http(owner)("GET", path), (error: any) => error.reason === "path_refused", path);
  }
  for (const [method, path] of [["POST", "/_matrix/client/v3/rooms/!a%3Ab/read_markers"], ["PUT", "/_matrix/client/v3/rooms/!a%3Ab/typing/@a:b"]] as const)
    await assert.rejects(f.sessions.http(owner)(method as "GET", path), (error: any) => error.reason === "path_refused", `${method} ${path}`);
  await assert.rejects(f.sessions.http(owner)("GET", "/_matrix/client/v3/sync"), (error: any) => error.reason === "path_refused", "a sync that does not set presence offline");
  assert.equal(f.fetched.length, 0);
  assert.equal(f.calls.length, 0, "no session was even begun for a refused path");
});

test("a homeserver origin must be https with no path or credentials", () => {
  for (const origin of ["http://chat.test", "https://u:p@chat.test", "https://chat.test/x", "https://chat.test/?a=1"]) {
    assert.throws(() => chatViewSessions({ mas: {} as never, rpc: async () => null, homeserverUrl: origin }), /homeserver_origin_invalid/, origin);
  }
});

test("a homeserver body over 2 MB is refused, and a non-JSON body is a null JSON, not a crash", async () => {
  const big = chatViewSessions({ rpc: async (name) => name === "chat_view_begin" ? { action: "create", operationId: OP, deviceId: DEVICE, sessionId: null } : true,
    mas: { session: async () => ({ data: { id: "S1", attributes: { access_token: "t", expires_at: new Date(T0 + 3_000_000).toISOString() } } }),
      userMatrixId: async () => "@a:b" } as never,
    homeserverUrl: "https://chat.test", now: () => T0,
    fetch: (async () => new Response("x".repeat(2 * 1024 * 1024 + 10))) as typeof fetch });
  await assert.rejects(big.http(owner)("GET", "/_matrix/client/v3/sync", SYNC), (error: any) => error.reason === "homeserver_body_too_large");
  const html = chatViewSessions({ rpc: async (name) => name === "chat_view_begin" ? { action: "create", operationId: OP, deviceId: DEVICE, sessionId: null } : true,
    mas: { session: async () => ({ data: { id: "S1", attributes: { access_token: "t", expires_at: new Date(T0 + 3_000_000).toISOString() } } }),
      userMatrixId: async () => "@a:b" } as never,
    homeserverUrl: "https://chat.test", now: () => T0, fetch: (async () => new Response("<html>", { status: 502 })) as typeof fetch });
  assert.deepEqual(await html.http(owner)("GET", "/_matrix/client/v3/sync", SYNC), { status: 502, json: null });
});

test("diagnostics carry outcomes only: never a token, a session or a device", async () => {
  const f = fixture();
  await f.sessions.http(owner)("GET", "/_matrix/client/v3/sync", SYNC);
  const text = JSON.stringify(f.reports);
  assert.ok(f.reports.length > 0);
  for (const secret of ["token-1", "MASSESSION1", DEVICE, owner.principal]) assert.ok(!text.includes(secret), secret);
});

test("the owner's Matrix id is read once per principal and must look like one", async () => {
  let reads = 0;
  const sessions = chatViewSessions({ rpc: async () => null, mas: { session: async () => null, userMatrixId: async () => { reads++; return "@minh:atumplatform.com"; } } as never,
    homeserverUrl: "https://chat.test" });
  assert.equal(await sessions.matrixUserId(owner), "@minh:atumplatform.com");
  assert.equal(await sessions.matrixUserId(owner), "@minh:atumplatform.com");
  assert.equal(reads, 1);
  const bad = chatViewSessions({ rpc: async () => null, mas: { session: async () => null, userMatrixId: async () => "not-an-id" } as never, homeserverUrl: "https://chat.test" });
  await assert.rejects(bad.matrixUserId(owner), (error: any) => error.reason === "user_id_invalid");
});
