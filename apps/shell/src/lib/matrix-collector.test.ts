import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";

// @ts-expect-error test-only in-memory brain harness backed by local-brain BrainState.
import { TestBrain, TestBrainPool, ProviderError } from "./__tests__/brain-test-harness.mjs";
// @ts-expect-error shared local-brain test corpus fixture.
import { AGENTS, retrievalRequest } from "../../../../packages/local-brain/test/fixtures/corpus.mjs";
import { isReadOnlyMatrixRequest } from "./chat-view.ts";
import {
  createAccountBrainMatrixSink,
  matrixCollector,
  MatrixCollectorError,
  MATRIX_COLLECTOR_LIMITS,
} from "./matrix-collector.ts";
import { matrixCollectorOperator } from "./matrix-collector-operator.ts";
import type { Rpc } from "./matrix-authority.ts";

const A = "21000000-0000-4000-8000-000000000001";
const B = "21000000-0000-4000-8000-000000000002";
const OWNER_A = "@owner-a:matrix.test";
const OWNER_B = "@owner-b:matrix.test";
const AGENT_A = AGENTS.a;
const AGENT_B = AGENTS.b;
const AGENT_USER = "@assistant:matrix.test";
const DEVICE = "ATUMCV0123456789ABCDEF";
const BASE = 1_792_483_200_000;
const SOURCE = MATRIX_COLLECTOR_LIMITS.checkpointSource;

class TestJournal {
  data: Array<Record<string, unknown>> = [];
  checkpoints = new Map<string, { cursor: string; revision: number }>();
  failAtCas: number | null = null;
  casCalls = 0;
  failAppend = 0;

  async open() { return structuredClone(this.data); }
  assertAvailable() {}
  async records() { return structuredClone(this.data); }
  async append(records: Array<Record<string, unknown>>) {
    if (this.failAppend > 0) { this.failAppend -= 1; throw new Error("synthetic_append_failure"); }
    this.data.push(...structuredClone(records));
  }
  async close() {}
  async readCollectionCheckpoint(source: string) {
    const row = this.checkpoints.get(source);
    return row ? { ...row } : null;
  }
  async compareAndSetCollectionCheckpoint(change: { source: string; expectedCursor: string | null; expectedRevision: number | null; nextCursor: string }) {
    this.casCalls += 1;
    if (this.failAtCas !== null && this.casCalls === this.failAtCas) throw new ProviderError("checkpoint_conflict");
    const row = this.checkpoints.get(change.source);
    if (change.expectedRevision === null) {
      if (row) return null;
      const next = { cursor: change.nextCursor, revision: 1 };
      this.checkpoints.set(change.source, next);
      return next;
    }
    if (!row || row.cursor !== change.expectedCursor || row.revision !== change.expectedRevision) return null;
    const next = { cursor: change.nextCursor, revision: row.revision + 1 };
    this.checkpoints.set(change.source, next);
    return next;
  }
}

class TestEngine {
  pages = new Map<string, string>();
  cancelled = false;
  async start() { this.cancelled = false; }
  async stop() { this.cancelled = true; }
  cancel() { this.cancelled = true; }
  async call(method: string, args: Record<string, any>) {
    if (method === "get_page") {
      if (!this.pages.has(args.slug)) throw new ProviderError("not_found");
      return { compiled_truth: this.pages.get(args.slug) };
    }
    if (method === "put_page") { this.pages.set(args.slug, args.content); return {}; }
    if (method === "delete_page") { this.pages.delete(args.slug); return {}; }
    if (method === "purge_deleted_pages") return {};
    if (method === "search") return [...this.pages].map(([slug, chunk_text]) => ({ slug, chunk_text }));
    throw new Error(`unexpected engine method ${method}`);
  }
}

class TestControl {
  private readonly states = new Map<string, { state: string; revision: number }>();
  private readonly listeners = new Set<(event: { owner: string; revision: number }) => void>();
  constructor(owner: string) { this.states.set(owner, { state: "on", revision: 1 }); }
  async read(owner: string) { return this.states.get(owner) ?? null; }
  subscribe(listener: (event: { owner: string; revision: number }) => void) {
    this.listeners.add(listener);
    return () => { this.listeners.delete(listener); };
  }
  async set(owner: string, action: string) {
    const prior = this.states.get(owner) ?? { state: "off", revision: 0 };
    const state = action === "forget" ? "forgotten" : action;
    const next = { state, revision: prior.revision + 1 };
    this.states.set(owner, next);
    for (const listener of this.listeners) listener({ owner, revision: next.revision });
    return { owner, ...next };
  }
}

type MatrixEvent = Record<string, unknown> & {
  event_id: string; type: string; sender: string; origin_server_ts: number;
  content: Record<string, unknown>;
};

class TestRoom {
  readonly events: MatrixEvent[] = [];
  readonly state = new Map<string, MatrixEvent>();
  readonly id: string;
  readonly owner: string;
  readonly kind: "group" | "person" | "agent" | "app";
  left = false;
  private sequence = 0;
  constructor(id: string, owner: string, kind: "group" | "person" | "agent" | "app",
    members = kind === "group" ? 3 : 2) {
    this.id = id;
    this.owner = owner;
    this.kind = kind;
    this.putState("m.room.create", "", { room_version: "11", creator: owner,
      ...(kind === "agent" ? { type: "io.atum.assistant" } : kind === "app" ? { type: "io.atum.app_group.v1" } : {}) });
    this.putState("m.room.history_visibility", "", { history_visibility: kind === "group" ? "shared" : "joined" });
    this.putState("m.room.member", owner, { membership: "join", displayname: "Owner" });
    for (let index = 1; index < members; index += 1) {
      const user = kind === "agent" && index === 1 ? AGENT_USER : `@person${index}:matrix.test`;
      this.putState("m.room.member", user, { membership: "join", displayname: `Person ${index}` });
    }
  }
  private nextId(prefix: string) { this.sequence += 1; return `$${prefix}-${this.id}-${this.sequence}`; }
  putState(type: string, stateKey: string, content: Record<string, unknown>, at = BASE) {
    const event: MatrixEvent = { event_id: this.nextId("state"), type, state_key: stateKey, sender: this.owner,
      origin_server_ts: at, content };
    this.state.set(`${type}\u0000${stateKey}`, event);
    return event;
  }
  removeState(type: string) { for (const key of [...this.state.keys()]) if (key.startsWith(`${type}\u0000`)) this.state.delete(key); }
  message(sender: string, body: string, at = BASE + this.events.length + 1, extra: Record<string, unknown> = {}) {
    const event: MatrixEvent = { event_id: this.nextId("message"), type: "m.room.message", sender, origin_server_ts: at,
      content: { msgtype: "m.text", body, ...extra } };
    this.events.push(event);
    return event;
  }
  edit(sender: string, target: string, body: string, at = BASE + this.events.length + 1) {
    return this.message(sender, `* ${body}`, at, {
      "m.new_content": { msgtype: "m.text", body },
      "m.relates_to": { rel_type: "m.replace", event_id: target },
    });
  }
  redact(sender: string, target: string, at = BASE + this.events.length + 1) {
    const event: MatrixEvent = { event_id: this.nextId("redaction"), type: "m.room.redaction", sender,
      origin_server_ts: at, content: {}, redacts: target };
    this.events.push(event);
    return event;
  }
}

class TestHomeserver {
  readonly rooms = new Map<string, TestRoom>();
  readonly leaves = new Set<string>();
  readonly calls: Array<{ path: string; query: Record<string, string> }> = [];
  readonly badBackfill = new Set<string>();
  readonly badForward = new Map<string, string>();
  private batch = 1;
  fence: number | null = null;
  block: { promise: Promise<void>; release: () => void } | null = null;

  room(room: TestRoom) { this.rooms.set(room.id, room); return room; }
  leave(roomId: string) { this.leaves.add(roomId); const room = this.rooms.get(roomId); if (room) room.left = true; }
  hold() {
    let release!: () => void;
    const promise = new Promise<void>((resolve) => { release = resolve; });
    this.block = { promise, release };
    return () => { this.block = null; release(); };
  }
  token(index: number) { return `t${index}`; }
  index(token: string | null, fallback: number) {
    if (!token) return fallback;
    const match = /^t(\d+)$/u.exec(token);
    if (!match) throw new Error("bad token");
    return Number(match[1]);
  }
  private response(status: number, body: unknown) { return new Response(JSON.stringify(body), { status }); }

  fetch = async (input: URL | RequestInfo, init?: RequestInit): Promise<Response> => {
    const url = input instanceof URL ? input : new URL(String(input));
    const path = decodeURIComponent(url.pathname);
    const query = Object.fromEntries(url.searchParams.entries());
    this.calls.push({ path, query });
    if (this.block) await Promise.race([
      this.block.promise,
      new Promise<never>((_, reject) => {
        const signal = init?.signal;
        if (!signal) return;
        if (signal.aborted) reject(new Error("aborted"));
        signal.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
      }),
    ]);
    if (path === "/_matrix/client/v3/sync") return this.sync(query);
    const messages = /^\/_matrix\/client\/v3\/rooms\/(.+)\/messages$/u.exec(path);
    if (messages?.[1]) return this.messages(messages[1], query);
    return this.response(404, { errcode: "M_NOT_FOUND" });
  };

  private sync(query: Record<string, string>) {
    const join: Record<string, unknown> = {};
    for (const room of this.rooms.values()) {
      if (room.left || this.leaves.has(room.id)) continue;
      join[room.id] = {
        summary: { "m.joined_member_count": [...room.state.values()].filter((event) => event.type === "m.room.member"
          && (event.content as { membership?: string }).membership === "join").length },
        state: { events: [...room.state.values()] },
        timeline: { events: [], prev_batch: this.token(room.events.length) },
        unread_notifications: {},
      };
    }
    const leave: Record<string, unknown> = {};
    for (const id of this.leaves) {
      const room = this.rooms.get(id);
      room?.putState("m.room.member", room.owner, { membership: "leave" }, BASE + 900_000);
      leave[id] = { state: { events: room ? [...room.state.values()] : [] }, timeline: { events: [] } };
    }
    this.leaves.clear();
    this.batch += 1;
    return this.response(200, {
      next_batch: `s${this.batch}${query.since ? "-delta" : ""}`,
      account_data: { events: this.fence === null ? [] : [{ type: "io.atum.google_fence", content: { v: 1, since: this.fence } }] },
      rooms: { join, leave },
    });
  }

  private messages(roomId: string, query: Record<string, string>) {
    const room = this.rooms.get(roomId);
    if (!room || room.left) return this.response(404, { errcode: "M_NOT_FOUND" });
    if (query.dir === "b" && this.badBackfill.has(roomId)) {
      return this.response(400, { errcode: "M_UNKNOWN_POS" });
    }
    if (query.dir === "f" && this.badForward.get(roomId) === query.from) {
      return this.response(400, { errcode: "M_UNKNOWN_POS" });
    }
    const limit = Math.max(1, Math.min(500, Number(query.limit) || 50));
    if (query.dir === "b") {
      const end = this.index(query.from ?? null, room.events.length);
      const start = Math.max(0, end - limit);
      return this.response(200, {
        start: this.token(end),
        end: start > 0 ? this.token(start) : null,
        chunk: room.events.slice(start, end).reverse(),
      });
    }
    if (query.dir === "f") {
      const start = this.index(query.from ?? null, 0);
      const end = Math.min(room.events.length, start + limit);
      return this.response(200, { start: this.token(start), end: this.token(end), chunk: room.events.slice(start, end) });
    }
    return this.response(400, { errcode: "M_INVALID_PARAM" });
  }
}

interface Space {
  journal: TestJournal;
  engine: TestEngine;
  brain: any;
  control: TestControl;
  pool: any;
  close(): Promise<void>;
}

async function space(principal: string, journal = new TestJournal(), engine = new TestEngine(),
  control = new TestControl(principal)): Promise<Space> {
  let brain: any;
  const pool = new TestBrainPool({
    control,
    createAccount: async () => {
      brain = new TestBrain({ principal, journal, engine });
      return { brain, engine };
    },
    forgetAccount: async () => ({ status: "partial", journal: "withdrawn", files: "absent", database: "retained" }),
    maxAccounts: 2,
  });
  const space = { journal, engine, control, pool, get brain() { return brain; }, close: () => pool.close() };
  await pool.use(principal, async () => undefined);
  return space as Space;
}

function owner(principal: string, matrixUser: string) {
  return { principal, issuer: "https://mas.test/", masUser: matrixUser === OWNER_A ? "OWNER_A" : "OWNER_B" };
}

function fixture(principal: string, rooms: TestRoom[], agentRooms: Record<string, string> = {}, projection?: unknown) {
  const rpc: Rpc = async (name) => {
    if (name === "chat_view_begin") return { action: "create", operationId: randomUUID(), deviceId: DEVICE, sessionId: null };
    if (name === "chat_view_finish") return true;
    if (name === "chat_view_abandon") return true;
    if (name === "chat_memory_list") return { v: 1, revision: 0, rooms: [], collectorRooms: [] };
    if (name === "matrix_agents_projection") {
      if (projection !== undefined) return projection;
      return Object.entries(agentRooms).map(([roomId, agentPrincipal]) => ({ roomId, agentPrincipal, matrixUser: AGENT_USER }));
    }
    throw new Error(`unexpected rpc ${name}`);
  };
  const mas = {
    session: async (action: string) => action === "revoke" ? null : ({ data: { id: "MASSESSION1",
      attributes: { access_token: `token-${randomUUID()}`, expires_at: new Date(BASE + 3_600_000).toISOString() } } }),
    userMatrixId: async () => (principal === A ? OWNER_A : OWNER_B),
  };
  const home = new TestHomeserver();
  for (const room of rooms) home.room(room);
  let clock = BASE;
  const collector = matrixCollector({ rpc, mas, homeserverUrl: "https://matrix.test", fetch: home.fetch,
    now: () => (clock += 1), pageSize: 25, maxPages: 20 });
  return { home, collector, rpc, mas, rooms, agentRooms };
}

async function collectUntilComplete(collector: ReturnType<typeof matrixCollector>, space: Space,
  principal: string, home: TestHomeserver,
  ownerOverride?: { principal: string; issuer: string; masUser: string }) {
  const who = ownerOverride ?? owner(principal, principal === A ? OWNER_A : OWNER_B);
  let result: any;
  for (let guard = 0; guard < 100; guard += 1) {
    result = await collector.collect({ control: space.control, pool: space.pool }, who);
    if (result.complete) return result;
  }
  assert.fail(`collection did not complete; last=${JSON.stringify(result)}`);
}

function retrieval(space: Space, principal: string, query: string) {
  const context = { principal, kind: "owner", agentPrincipal: principal === A ? AGENT_A : AGENT_B,
    audience: { class: "private_owner" } };
  return space.pool.use(principal, (brain: any) => brain.handle(context, "retrieve",
    retrievalRequest({ class: "private_owner" }, query, { maxItems: 20, maxContentBytes: 32_768,
      agentPrincipal: principal === A ? AGENT_A : AGENT_B })));
}

const accepted = (journal: TestJournal, roomId: string) => journal.data.filter((record) =>
  record.type === "accept" && (record.source as { id?: string } | undefined)?.id === roomId).length;

test("collects every eligible message beyond the 40-message UI reader cap by real /messages pagination", async () => {
  const room = new TestRoom("!bulk:matrix.test", OWNER_A, "group");
  for (let index = 0; index < 120; index += 1) room.message(OWNER_A, `BULK-${String(index).padStart(3, "0")}-CANARY`);
  const f = fixture(A, [room]);
  const s = await space(A);
  const result = await collectUntilComplete(f.collector, s, A, f.home);
  assert.equal(result.complete, true);
  assert.ok(accepted(s.journal, room.id) >= 120, `expected 120 accepted records, got ${accepted(s.journal, room.id)}`);
  assert.ok(f.home.calls.some((call) => call.path.endsWith("/messages") && call.query.dir === "b"));
  assert.ok(f.home.calls.some((call) => call.path.endsWith("/messages") && call.query.dir === "f"));
  assert.ok(!f.home.calls.some((call) => "sinceMs" in call.query), "sinceMs is never a collector cursor");
  const oldest = await retrieval(s, A, "BULK-000-CANARY");
  const newest = await retrieval(s, A, "BULK-119-CANARY");
  assert.ok(oldest.items.some((item: any) => String(item.content).includes("BULK-000-CANARY")));
  assert.ok(newest.items.some((item: any) => String(item.content).includes("BULK-119-CANARY")));
  await s.close();
});

test("restart resumes the durable cursor without re-ingesting old history", async () => {
  const room = new TestRoom("!restart:matrix.test", OWNER_A, "person");
  room.message(OWNER_A, "RESTART-OLD-CANARY");
  const f = fixture(A, [room]);
  const first = await space(A);
  await collectUntilComplete(f.collector, first, A, f.home);
  const before = accepted(first.journal, room.id);
  assert.ok(before >= 1);
  await first.close();

  room.message(OWNER_A, "RESTART-NEW-CANARY");
  const journal = new TestJournal();
  journal.data = structuredClone(first.journal.data);
  journal.checkpoints = new Map([...first.journal.checkpoints].map(([key, value]) => [key, { ...value }]));
  const engine = new TestEngine();
  engine.pages = new Map(first.engine.pages);
  const second = await space(A, journal, engine);
  await collectUntilComplete(f.collector, second, A, f.home);
  assert.equal(accepted(second.journal, room.id), before + 1, "only the new event is accepted after restart");
  const old = await retrieval(second, A, "RESTART-OLD-CANARY");
  const fresh = await retrieval(second, A, "RESTART-NEW-CANARY");
  assert.ok(old.items.some((item: any) => String(item.content).includes("RESTART-OLD-CANARY")));
  assert.ok(fresh.items.some((item: any) => String(item.content).includes("RESTART-NEW-CANARY")));
  await second.close();
});

test("a lost checkpoint commit replays the page and relies on duplicate receipts, then advances", async () => {
  const room = new TestRoom("!replay:matrix.test", OWNER_A, "group");
  room.message(OWNER_A, "REPLAY-CANARY-ONE");
  const f = fixture(A, [room]);
  const s = await space(A);
  s.journal.failAtCas = 1;
  await assert.rejects(collectUntilComplete(f.collector, s, A, f.home),
    (error: any) => error instanceof MatrixCollectorError && error.code === "checkpoint_conflict");
  const afterFailure = accepted(s.journal, room.id);
  assert.ok(afterFailure >= 1, "the service wrote the page before the lost checkpoint commit");
  await collectUntilComplete(f.collector, s, A, f.home);
  assert.equal(accepted(s.journal, room.id), afterFailure, "the retry receives duplicate receipts, not a second record");
  const recall = await retrieval(s, A, "REPLAY-CANARY-ONE");
  assert.ok(recall.items.some((item: any) => String(item.content).includes("REPLAY-CANARY-ONE")));
  await s.close();
});

test("edits supersede and redactions withdraw through the existing managed service", async () => {
  const room = new TestRoom("!edits:matrix.test", OWNER_A, "group");
  const original = room.message(OWNER_A, "EDIT-BEFORE-CANARY");
  const edit = room.edit(OWNER_A, original.event_id, "EDIT-AFTER-CANARY");
  const f = fixture(A, [room]);
  const s = await space(A);
  await collectUntilComplete(f.collector, s, A, f.home);
  const edited = await retrieval(s, A, "EDIT-AFTER-CANARY");
  assert.ok(edited.items.some((item: any) => item.citation?.eventId === edit.event_id && item.object?.revision >= 1));
  assert.ok(!JSON.stringify(edited).includes("EDIT-BEFORE-CANARY"));
  const redaction = room.redact(OWNER_A, original.event_id);
  await collectUntilComplete(f.collector, s, A, f.home);
  assert.ok(!JSON.stringify(await retrieval(s, A, "EDIT-AFTER-CANARY")).includes("EDIT-AFTER-CANARY"));
  assert.ok(!JSON.stringify(await retrieval(s, A, "EDIT-BEFORE-CANARY")).includes("EDIT-BEFORE-CANARY"));
  assert.ok(s.journal.data.some((record) => record.type === "redact" && record.objectKey));
  assert.ok(redaction.event_id);
  await s.close();
});

test("leave, encryption and tombstone withdraw the source and stop recall", async () => {
  const leave = new TestRoom("!leave:matrix.test", OWNER_A, "group");
  const encrypted = new TestRoom("!encrypted:matrix.test", OWNER_A, "group");
  const tombstoned = new TestRoom("!tombstone:matrix.test", OWNER_A, "group");
  leave.message(OWNER_A, "LEAVE-CANARY");
  encrypted.message(OWNER_A, "ENCRYPT-CANARY");
  tombstoned.message(OWNER_A, "TOMBSTONE-CANARY");
  const f = fixture(A, [leave, encrypted, tombstoned]);
  const s = await space(A);
  await collectUntilComplete(f.collector, s, A, f.home);
  assert.ok((await retrieval(s, A, "LEAVE-CANARY")).items.length > 0);
  assert.ok((await retrieval(s, A, "ENCRYPT-CANARY")).items.length > 0);
  assert.ok((await retrieval(s, A, "TOMBSTONE-CANARY")).items.length > 0);

  f.home.leave(leave.id);
  encrypted.putState("m.room.encryption", "", { algorithm: "m.megolm.v1.aes-sha2" });
  tombstoned.putState("m.room.tombstone", "", { body: "upgraded", replacement_room: "!new:matrix.test" });
  await collectUntilComplete(f.collector, s, A, f.home);
  assert.equal((await retrieval(s, A, "LEAVE-CANARY")).items.length, 0);
  assert.equal((await retrieval(s, A, "ENCRYPT-CANARY")).items.length, 0);
  assert.equal((await retrieval(s, A, "TOMBSTONE-CANARY")).items.length, 0);
  assert.ok(s.journal.data.some((record) => record.type === "withdraw"));
  await s.close();
});

test("agent rooms use the projection's agent principal and never ingest an unbound assistant room", async () => {
  const agent = new TestRoom("!agent:matrix.test", OWNER_A, "agent", 2);
  agent.message(AGENT_USER, "AGENT-ROOM-CANARY");
  const unbound = new TestRoom("!unbound-agent:matrix.test", OWNER_A, "agent", 2);
  unbound.message(AGENT_USER, "UNBOUND-AGENT-CANARY");
  const f = fixture(A, [agent, unbound], { [agent.id]: AGENT_A });
  const s = await space(A);
  await collectUntilComplete(f.collector, s, A, f.home);
  const recalled = await retrieval(s, A, "AGENT-ROOM-CANARY");
  assert.ok(recalled.items.some((item: any) => item.source.kind === "assistant_chat"
    && item.source.id === agent.id && item.source.agentPrincipal === AGENT_A));
  assert.ok(!JSON.stringify(await retrieval(s, A, "UNBOUND-AGENT-CANARY")).includes("UNBOUND-AGENT-CANARY"));
  assert.equal(accepted(s.journal, unbound.id), 0);
  await s.close();
});

test("Off fences collection and On resumes; Forget denies collection and in-flight work cannot commit", async () => {
  const room = new TestRoom("!off:matrix.test", OWNER_A, "person");
  room.message(OWNER_A, "OFF-CANARY");
  const f = fixture(A, [room]);
  const s = await space(A);
  await s.pool.setMemory(A, "off");
  await assert.rejects(f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A)),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_off");
  await s.pool.setMemory(A, "on");
  room.message(OWNER_A, "ON-CANARY");
  await collectUntilComplete(f.collector, s, A, f.home);
  assert.ok((await retrieval(s, A, "ON-CANARY")).items.length > 0);

  const release = f.home.hold();
  const pending = f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A));
  await new Promise((resolve) => setTimeout(resolve, 10));
  await s.pool.setMemory(A, "off");
  await assert.rejects(pending, (error: any) => error instanceof MatrixCollectorError && error.code === "aborted");
  release();
  await s.pool.setMemory(A, "forget");
  await assert.rejects(f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A)),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_off");
  await s.close();
});

test("a control revision change fences the checkpoint even without an abort notification", async () => {
  const room = new TestRoom("!revision:matrix.test", OWNER_A, "person");
  room.message(OWNER_A, "REVISION-CANARY");
  const f = fixture(A, [room]);
  const s = await space(A);
  let reads = 0;
  const runtime = {
    control: { async read() { reads += 1; return reads === 1 ? { state: "on", revision: 1 } : { state: "on", revision: 2 }; } },
    pool: { async use(_owner: string, work: (brain: any, signal: AbortSignal) => Promise<unknown>) {
      return work(s.brain, new AbortController().signal);
    } },
  };
  await assert.rejects(f.collector.collect(runtime as any, owner(A, OWNER_A)),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_off");
  assert.equal(s.journal.checkpoints.size, 0, "a revised account state cannot commit the stale page");
  await s.close();
});

test("concurrent readers cannot advance the same cursor twice, and another account's cursor is refused", async () => {
  const room = new TestRoom("!cas:matrix.test", OWNER_A, "person");
  room.message(OWNER_A, "CAS-CANARY");
  const f = fixture(A, [room]);
  const s = await space(A);
  const results = await Promise.allSettled([
    f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A)),
    f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A)),
  ]);
  const rejected = results.filter((result): result is PromiseRejectedResult => result.status === "rejected");
  assert.equal(rejected.length, 1);
  assert.equal((rejected[0] as PromiseRejectedResult).reason.code, "checkpoint_conflict");
  const row = s.journal.checkpoints.get(MATRIX_COLLECTOR_LIMITS.checkpointSource);
  assert.ok(row && row.revision >= 1);

  const journalB = new TestJournal();
  journalB.checkpoints.set(MATRIX_COLLECTOR_LIMITS.checkpointSource, { ...row! });
  const sB = await space(B, journalB);
  const fB = fixture(B, [new TestRoom("!b:matrix.test", OWNER_B, "person")]);
  await assert.rejects(fB.collector.collect({ control: sB.control, pool: sB.pool }, owner(B, OWNER_B)),
    (error: any) => error instanceof MatrixCollectorError
      && (error.code === "stale_checkpoint" || error.code === "invalid_checkpoint"));
  await s.close();
  await sB.close();
});

test("two accounts keep separate journals, checkpoints and recall", async () => {
  const roomA = new TestRoom("!account-a:matrix.test", OWNER_A, "person");
  roomA.message(OWNER_A, "ACCOUNT-A-CANARY");
  const roomB = new TestRoom("!account-b:matrix.test", OWNER_B, "person");
  roomB.message(OWNER_B, "ACCOUNT-B-CANARY");
  const fa = fixture(A, [roomA]);
  const fb = fixture(B, [roomB]);
  const a = await space(A);
  const b = await space(B);
  await collectUntilComplete(fa.collector, a, A, fa.home);
  await collectUntilComplete(fb.collector, b, B, fb.home);
  assert.ok((await retrieval(a, A, "ACCOUNT-A-CANARY")).items.length > 0);
  assert.ok((await retrieval(b, B, "ACCOUNT-B-CANARY")).items.length > 0);
  assert.ok(!JSON.stringify(await retrieval(a, A, "ACCOUNT-B-CANARY")).includes("ACCOUNT-B-CANARY"));
  assert.throws(() => b.brain.handle({ principal: A, kind: "owner", agentPrincipal: AGENT_A,
    audience: { class: "private_owner" } }, "retrieve", retrievalRequest({ class: "private_owner" }, "ACCOUNT-B-CANARY")),
  /unauthorized/);
  await a.close();
  await b.close();
});

test("the collector-only sync-since capability never widens the UI reader", () => {
  const sync = { set_presence: "offline", since: "s1" };
  assert.equal(isReadOnlyMatrixRequest("GET", "/_matrix/client/v3/sync", sync), false);
  assert.equal(isReadOnlyMatrixRequest("GET", "/_matrix/client/v3/sync", sync, { sinceSync: true }), true);
});

const checkpointState = (journal: TestJournal) => {
  const row = journal.checkpoints.get(SOURCE);
  return row ? JSON.parse(row.cursor) : null;
};

test("a poisoned room is quarantined with its original cursor while healthy rooms continue", async () => {
  const healthy = new TestRoom("!healthy:matrix.test", OWNER_A, "person");
  healthy.message(OWNER_A, "HEALTHYUNIQUE777");
  const badBackfill = new TestRoom("!bad-backfill:matrix.test", OWNER_A, "person");
  badBackfill.message(OWNER_A, "BACKFILLUNIQUE888");
  const badForward = new TestRoom("!bad-forward:matrix.test", OWNER_A, "person");
  badForward.message(OWNER_A, "FORWARDUNIQUE999");
  const f = fixture(A, [healthy, badBackfill, badForward]);
  f.home.badBackfill.add(badBackfill.id);
  const s = await space(A);
  await collectUntilComplete(f.collector, s, A, f.home);
  assert.ok(accepted(s.journal, healthy.id) >= 1);
  assert.equal(accepted(s.journal, badBackfill.id), 0);
  assert.ok(accepted(s.journal, badForward.id) >= 1);

  f.home.badForward.set(badForward.id, "t1");
  const result = await collectUntilComplete(f.collector, s, A, f.home);
  assert.ok(result.poisoned.some((entry: any) => entry.roomId === badBackfill.id
    && entry.surface === "backfill" && entry.status === 400 && entry.reason === "invalid_cursor"));
  assert.ok(result.poisoned.some((entry: any) => entry.roomId === badForward.id
    && entry.surface === "forward" && entry.status === 400));
  const state = checkpointState(s.journal);
  assert.equal(state.rooms[badBackfill.id].backfill, "pending");
  assert.equal(state.rooms[badBackfill.id].poison.cursor, null);
  assert.equal(state.rooms[badForward.id].forward, "t1");
  assert.equal(state.rooms[badForward.id].poison.cursor, "t1");
  assert.ok(JSON.stringify([...s.engine.pages]).includes("HEALTHYUNIQUE777"));
  assert.ok(!JSON.stringify([...s.engine.pages]).includes("BACKFILLUNIQUE888"));

  await s.close();
  const journal = new TestJournal();
  journal.data = structuredClone(s.journal.data);
  journal.checkpoints = new Map([...s.journal.checkpoints].map(([key, value]) => [key, { ...value }]));
  const engine = new TestEngine();
  engine.pages = new Map(s.engine.pages);
  const restarted = await space(A, journal, engine);
  const callsBefore = f.home.calls.filter((call) => call.path.includes(badBackfill.id) && call.path.endsWith("/messages")).length;
  const restartedResult = await collectUntilComplete(f.collector, restarted, A, f.home);
  assert.ok(restartedResult.poisoned.some((entry: any) => entry.roomId === badBackfill.id));
  const callsAfter = f.home.calls.filter((call) => call.path.includes(badBackfill.id) && call.path.endsWith("/messages")).length;
  assert.equal(callsAfter, callsBefore, "a persisted poison is not retried automatically");

  await Promise.allSettled([
    f.collector.collect({ control: restarted.control, pool: restarted.pool }, owner(A, OWNER_A)),
    f.collector.collect({ control: restarted.control, pool: restarted.pool }, owner(A, OWNER_A)),
  ]);
  const callsConcurrent = f.home.calls.filter((call) => call.path.includes(badBackfill.id) && call.path.endsWith("/messages")).length;
  assert.equal(callsConcurrent, callsAfter, "concurrent collectors cannot bypass the persisted poison");

  f.home.badBackfill.delete(badBackfill.id);
  const rearmed = await f.collector.rearmPoisonedRoom({ control: restarted.control, pool: restarted.pool },
    owner(A, OWNER_A), badBackfill.id);
  assert.equal(rearmed.rearmed, true);
  assert.equal(rearmed.prior?.surface, "backfill");
  await collectUntilComplete(f.collector, restarted, A, f.home);
  assert.ok(accepted(restarted.journal, badBackfill.id) >= 1, "rearm retries the original cursor instead of skipping history");

  f.home.badForward.delete(badForward.id);
  const rearmedForward = await f.collector.rearmPoisonedRoom({ control: restarted.control, pool: restarted.pool },
    owner(A, OWNER_A), badForward.id);
  assert.equal(rearmedForward.rearmed, true);
  badForward.message(OWNER_A, "FORWARDNEW555");
  await collectUntilComplete(f.collector, restarted, A, f.home);
  assert.ok((await retrieval(restarted, A, "FORWARDNEW555")).items.length > 0);
  await restarted.close();
});

test("leaving a poisoned room clears its diagnosis instead of leaving a phantom poison", async () => {
  const healthy = new TestRoom("!poison-leave-healthy:matrix.test", OWNER_A, "person");
  healthy.message(OWNER_A, "POISONLEAVEHEALTHY");
  const bad = new TestRoom("!poison-leave-bad:matrix.test", OWNER_A, "person");
  bad.message(OWNER_A, "POISONLEAVEBAD");
  const f = fixture(A, [healthy, bad]);
  f.home.badBackfill.add(bad.id);
  const s = await space(A);
  const first = await collectUntilComplete(f.collector, s, A, f.home);
  assert.ok(first.poisoned.some((entry: any) => entry.roomId === bad.id));

  f.home.leave(bad.id);
  const after = await collectUntilComplete(f.collector, s, A, f.home);
  assert.ok(!after.poisoned.some((entry: any) => entry.roomId === bad.id), "a left room is no longer reported as poisoned");
  const state = checkpointState(s.journal);
  assert.equal(state.rooms[bad.id].state, "left");
  assert.equal(state.rooms[bad.id].poison, null);
  const info = await f.collector.inspect({ control: s.control, pool: s.pool }, owner(A, OWNER_A));
  assert.equal(info.poisoned, 0);
  await s.close();
});

test("the account Google fence is persisted before the page even with no eligible message", async () => {
  const googleOnly = new TestRoom("!fence-google:matrix.test", OWNER_A, "person");
  googleOnly.message(OWNER_A, "GOOGLE-ONLY-CANARY", BASE + 1, { "io.atum.provenance": { v: 1, google: true } });
  const f = fixture(A, [googleOnly]);
  f.home.fence = BASE + 5_000;
  const s = await space(A);
  const result = await collectUntilComplete(f.collector, s, A, f.home);
  assert.equal(result.fence.active, true);
  assert.equal(result.fence.since, BASE + 5_000);
  assert.equal(s.brain.state.fence.active, true);
  assert.equal(s.brain.state.fence.since, BASE + 5_000);
  assert.equal(s.journal.data.filter((record) => record.type === "fence").length, 1);
  assert.equal((await retrieval(s, A, "GOOGLE-ONLY-CANARY")).items.length, 0);

  await collectUntilComplete(f.collector, s, A, f.home);
  assert.equal(s.journal.data.filter((record) => record.type === "fence").length, 1, "a duplicate notice appends nothing");
  await s.close();

  const journal = new TestJournal();
  journal.data = structuredClone(s.journal.data);
  journal.checkpoints = new Map([...s.journal.checkpoints].map(([key, value]) => [key, { ...value }]));
  const engine = new TestEngine();
  engine.pages = new Map(s.engine.pages);
  const restarted = await space(A, journal, engine);
  assert.equal(restarted.brain.state.fence.active, true);
  assert.equal(restarted.brain.state.fence.since, BASE + 5_000);
  await restarted.close();
});

test("the fence notice is sent for empty and withdrawal-only pages", async () => {
  const empty = fixture(A, []);
  empty.home.fence = BASE + 8_000;
  const emptySpace = await space(A);
  const emptyResult = await collectUntilComplete(empty.collector, emptySpace, A, empty.home);
  assert.equal(emptyResult.complete, true);
  assert.equal(emptySpace.brain.state.fence.active, true);
  assert.equal(emptySpace.journal.data.filter((record) => record.type === "fence").length, 1);
  await emptySpace.close();

  const room = new TestRoom("!fence-withdraw:matrix.test", OWNER_A, "person");
  room.message(OWNER_A, "FENCE-WITHDRAW-CANARY");
  const f = fixture(A, [room]);
  const s = await space(A);
  await collectUntilComplete(f.collector, s, A, f.home);
  f.home.fence = BASE + 9_000;
  f.home.leave(room.id);
  await collectUntilComplete(f.collector, s, A, f.home);
  assert.equal(s.brain.state.fence.active, true);
  assert.equal(s.journal.data.filter((record) => record.type === "fence").length, 1);
  const fenceIndex = s.journal.data.findIndex((record) => record.type === "fence");
  const withdrawIndex = s.journal.data.findIndex((record) => record.type === "withdraw");
  assert.ok(fenceIndex >= 0 && withdrawIndex > fenceIndex, "the fence is durable before the withdrawal page acknowledgement");
  await s.close();
});

test("a fence append failure blocks the checkpoint and succeeds on restart", async () => {
  const room = new TestRoom("!fence-fail:matrix.test", OWNER_A, "person");
  room.message(OWNER_A, "FENCE-FAIL-GOOGLE", BASE + 1, { "io.atum.provenance": { v: 1, google: true } });
  const f = fixture(A, [room]);
  f.home.fence = BASE + 7_000;
  const s = await space(A);
  s.journal.failAppend = 1;
  await assert.rejects(collectUntilComplete(f.collector, s, A, f.home),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_unavailable");
  assert.equal(s.journal.checkpoints.size, 0);
  assert.equal(s.journal.data.filter((record) => record.type === "fence").length, 0);
  await s.close();

  const journal = new TestJournal();
  journal.data = structuredClone(s.journal.data);
  journal.checkpoints = new Map([...s.journal.checkpoints].map(([key, value]) => [key, { ...value }]));
  const engine = new TestEngine();
  engine.pages = new Map(s.engine.pages);
  const restarted = await space(A, journal, engine);
  await collectUntilComplete(f.collector, restarted, A, f.home);
  assert.equal(restarted.brain.state.fence.active, true);
  assert.equal(restarted.journal.data.filter((record) => record.type === "fence").length, 1);
  await restarted.close();
});

test("an unproven assistant Matrix user never labels guests as agents", async () => {
  const room = new TestRoom("!ambiguous:matrix.test", OWNER_A, "agent", 3);
  room.message(OWNER_A, "OWNERUNIQUE111");
  room.message(AGENT_USER, "AGENTUNIQUE222");
  room.message("@person2:matrix.test", "GUESTUNIQUE333");
  const projection = [
    { roomId: room.id, agentPrincipal: AGENT_A, matrixUser: null },
    { agentPrincipal: AGENT_B, matrixUser: AGENT_USER },
  ];
  const f = fixture(A, [room], {}, projection);
  const s = await space(A);
  const result = await collectUntilComplete(f.collector, s, A, f.home);
  assert.equal(accepted(s.journal, room.id), 2, "owner and proven agent are ingested; the guest is not");
  const ownerRecall = await retrieval(s, A, "OWNERUNIQUE111");
  const agentRecall = await retrieval(s, A, "AGENTUNIQUE222");
  assert.equal(ownerRecall.items[0]?.author.kind, "owner");
  assert.equal(agentRecall.items[0]?.author.kind, "agent");
  assert.ok(JSON.stringify([...s.engine.pages]).includes("OWNERUNIQUE111"));
  assert.ok(JSON.stringify([...s.engine.pages]).includes("AGENTUNIQUE222"));
  assert.ok(!JSON.stringify([...s.engine.pages]).includes("GUESTUNIQUE333"));
  const unresolved = result.unresolvedAttribution.find((entry: any) => entry.roomId === room.id);
  assert.equal(unresolved?.count, 1);
  assert.equal(unresolved?.senders.length, 1);
  assert.equal(unresolved?.senders[0]?.length, 16);
  await s.close();
});

test("connection rotation is explicit, revision-bound, withdraws old sources and starts the new connection", async () => {
  const room = new TestRoom("!rotate:matrix.test", OWNER_A, "person");
  room.message(OWNER_A, "ROTATE-OLD-CANARY");
  const f = fixture(A, [room]);
  const s = await space(A);
  await collectUntilComplete(f.collector, s, A, f.home);
  const previous = owner(A, OWNER_A);
  const next = { ...previous, masUser: "OWNER_A2" };
  await assert.rejects(f.collector.collect({ control: s.control, pool: s.pool }, next),
    (error: any) => error instanceof MatrixCollectorError && error.code === "stale_checkpoint");

  const info = await f.collector.inspect({ control: s.control, pool: s.pool }, next);
  assert.equal(info.present, true);
  assert.equal(info.stale, true);
  assert.equal(info.ownerMatches, true);
  assert.ok(info.revision && info.revision >= 1);
  await assert.rejects(f.collector.rotateConnection({ control: s.control, pool: s.pool }, next,
    { expectedRevision: info.revision! + 1 }),
  (error: any) => error instanceof MatrixCollectorError && error.code === "checkpoint_conflict");

  const rotated = await f.collector.rotateConnection({ control: s.control, pool: s.pool }, next,
    { expectedRevision: info.revision! });
  assert.equal(rotated.rotated, true);
  assert.equal(rotated.withdrawn, 1);
  assert.notEqual(rotated.previousConnection, rotated.connection);
  assert.ok(s.journal.data.some((record) => record.type === "withdraw" && record.reason === "revoked"
    && (record.scope as any)?.source?.id === room.id && record.policyEpoch === 1));
  const state = checkpointState(s.journal);
  assert.equal(state.owner, A);
  assert.equal(state.connection, rotated.connection);
  assert.equal(state.rooms[room.id].state, "left");
  assert.equal(state.rooms[room.id].backfill, null);
  assert.equal(state.rooms[room.id].forward, null);
  assert.equal(state.rooms[room.id].epoch, 1);

  await assert.rejects(f.collector.collect({ control: s.control, pool: s.pool }, previous),
    (error: any) => error instanceof MatrixCollectorError && error.code === "stale_checkpoint");
  await collectUntilComplete(f.collector, s, A, f.home, next);
  assert.equal((await retrieval(s, A, "ROTATE-OLD-CANARY")).items.length, 0);
  room.message(OWNER_A, "ROTATE-NEW-CANARY");
  await collectUntilComplete(f.collector, s, A, f.home, next);
  const fresh = await retrieval(s, A, "ROTATE-NEW-CANARY");
  assert.ok(fresh.items.some((item: any) => String(item.content).includes("ROTATE-NEW-CANARY")));
  const rotatedState = checkpointState(s.journal);
  assert.equal(rotatedState.rooms[room.id].epoch, 2);
  await s.close();
});

test("the private one-shot operator composition runs the same collector through the configured runtime shape", async () => {
  const room = new TestRoom("!operator:matrix.test", OWNER_A, "person");
  room.message(OWNER_A, "OPERATOR-CANARY");
  const f = fixture(A, [room]);
  const s = await space(A);
  const operator = matrixCollectorOperator({
    rpc: f.rpc, mas: f.mas, homeserverUrl: "https://matrix.test", fetch: f.home.fetch,
    now: () => BASE + 100, pageSize: 25, maxPages: 20,
    runtime: { control: s.control, pool: s.pool },
  });
  let result = await operator.collectOnce(owner(A, OWNER_A));
  for (let guard = 0; !result.complete && guard < 10; guard += 1) {
    result = await operator.collectOnce(owner(A, OWNER_A));
  }
  assert.ok((await retrieval(s, A, "OPERATOR-CANARY")).items.length > 0);
  const info = await operator.inspect(owner(A, OWNER_A));
  assert.equal(info.present, true);
  assert.equal(info.valid, true);
  assert.ok(info.revision && info.revision >= 1);
  await s.close();
});

test("Owner Decision #2: indexes all 4 owner-visible room kinds by default while skipping encrypted rooms and Google-marked events", async () => {
  const assistant = new TestRoom("!default-agent:matrix.test", OWNER_A, "agent");
  const appRoom = new TestRoom("!default-app:matrix.test", OWNER_A, "app");
  const dm = new TestRoom("!default-dm:matrix.test", OWNER_A, "person");
  const group = new TestRoom("!default-group:matrix.test", OWNER_A, "group");
  const encrypted = new TestRoom("!default-enc:matrix.test", OWNER_A, "group");
  encrypted.putState("m.room.encryption", "", { algorithm: "m.megolm.v1.aes-sha2" });

  assistant.message(AGENT_USER, "DEFAULT-ON-AGENT-CANARY");
  appRoom.message("@appbot:matrix.test", "DEFAULT-ON-APP-CANARY");
  dm.message("@person1:matrix.test", "DEFAULT-ON-DM-CANARY");
  group.message("@person2:matrix.test", "DEFAULT-ON-GROUP-CANARY");
  group.message(OWNER_A, "GOOGLE-DERIVED-LEAK-CANARY", BASE + 50, {
    "io.atum.provenance": { google: true },
  });
  const normalMsg = group.message(OWNER_A, "NORMAL-BEFORE-GOOGLE-EDIT", BASE + 60);
  group.message(OWNER_A, "* GOOGLE-EDIT-LEAK", BASE + 70, {
    "m.new_content": {
      msgtype: "m.text",
      body: "GOOGLE-EDIT-LEAK-CANARY",
      "io.atum.provenance": { google: true },
    },
    "m.relates_to": { rel_type: "m.replace", event_id: normalMsg.event_id },
  });
  encrypted.message("@person1:matrix.test", "ENCRYPTED-ROOM-SECRET-CANARY");

  const f = fixture(A, [assistant, appRoom, dm, group, encrypted], { [assistant.id]: AGENT_A });
  const s = await space(A);
  await collectUntilComplete(f.collector, s, A, f.home);

  const allRecall = await retrieval(s, A, "CANARY");
  assert.equal(allRecall.items.length, 5);
  for (const token of ["DEFAULT-ON-AGENT-CANARY", "DEFAULT-ON-APP-CANARY", "DEFAULT-ON-DM-CANARY", "DEFAULT-ON-GROUP-CANARY", "NORMAL-BEFORE-GOOGLE-EDIT"]) {
    assert.ok(allRecall.items.some((item: any) => String(item.content).includes(token)), `expected recall for ${token}`);
  }
  for (const forbidden of ["GOOGLE-DERIVED-LEAK-CANARY", "GOOGLE-EDIT-LEAK-CANARY", "ENCRYPTED-ROOM-SECRET-CANARY"]) {
    assert.ok(!allRecall.items.some((item: any) => String(item.content).includes(forbidden)), `unexpected recall for ${forbidden}`);
  }
  assert.ok(!f.home.calls.some((call) => call.path.includes(encodeURIComponent(encrypted.id))), "encrypted room must never be read");
  await s.close();
});

test("Owner Decision #2: 1-tap per-room opt-out excludes and withdraws only the opted-out room without affecting other rooms", async () => {
  const assistant = new TestRoom("!opt-agent:matrix.test", OWNER_A, "agent");
  const appRoom = new TestRoom("!opt-app:matrix.test", OWNER_A, "app");
  const dm = new TestRoom("!opt-dm:matrix.test", OWNER_A, "person");
  const group = new TestRoom("!opt-group:matrix.test", OWNER_A, "group");
  const preOptOut = new TestRoom("!opt-pre:matrix.test", OWNER_A, "group");

  assistant.message(AGENT_USER, "OPT-SURVIVE-AGENT");
  appRoom.message("@appbot:matrix.test", "OPT-SURVIVE-APP");
  dm.message("@person1:matrix.test", "OPT-SURVIVE-DM");
  group.message("@person2:matrix.test", "OPT-WITHDRAW-GROUP");
  preOptOut.message("@person1:matrix.test", "OPT-NEVER-INGESTED");

  const optedOut = new Set<string>([preOptOut.id]);
  const f = fixture(A, [assistant, appRoom, dm, group, preOptOut], { [assistant.id]: AGENT_A });
  let clock = BASE;
  const collector = matrixCollector({
    rpc: f.rpc,
    mas: f.mas,
    homeserverUrl: "https://matrix.test",
    fetch: f.home.fetch,
    now: () => (clock += 1),
    pageSize: 25,
    maxPages: 20,
    optedOutRooms: async (roomId) => optedOut.has(roomId),
  });
  const s = await space(A);
  await collectUntilComplete(collector, s, A, f.home);

  // Pre-opted-out room was never read or indexed; the 4 active rooms are all indexed.
  const before = await retrieval(s, A, "OPT");
  assert.equal(before.items.length, 4);
  assert.ok(!before.items.some((item: any) => String(item.content).includes("OPT-NEVER-INGESTED")));
  assert.ok(!f.home.calls.some((call) => call.path.includes(encodeURIComponent(preOptOut.id))));
  for (const token of ["OPT-WITHDRAW-GROUP", "OPT-SURVIVE-AGENT", "OPT-SURVIVE-APP", "OPT-SURVIVE-DM"]) {
    assert.ok(before.items.some((item: any) => String(item.content).includes(token)), `expected ${token}`);
  }

  // 1-tap opt-out of the human group room withdraws ONLY that room.
  optedOut.add(group.id);
  await collectUntilComplete(collector, s, A, f.home);

  const afterOptOut = await retrieval(s, A, "OPT");
  assert.equal(afterOptOut.items.length, 3);
  assert.ok(!afterOptOut.items.some((item: any) => String(item.content).includes("OPT-WITHDRAW-GROUP")),
    "opted-out room must be withdrawn from recall");
  assert.ok(s.journal.data.some((record) => record.type === "withdraw" && record.reason === "exclude"
    && (record.scope as any)?.source?.id === group.id));
  const state = checkpointState(s.journal);
  assert.equal(state.rooms[group.id].state, "opted_out");
  assert.equal(state.rooms[preOptOut.id].state, "opted_out");

  // All other 3 rooms remain intact and recallable, and new messages in them still flow.
  dm.message("@person1:matrix.test", "OPT-SURVIVE-DM-AFTER");
  group.message("@person2:matrix.test", "OPT-BLOCKED-GROUP-AFTER");
  await collectUntilComplete(collector, s, A, f.home);

  const finalRecall = await retrieval(s, A, "OPT");
  assert.equal(finalRecall.items.length, 4);
  assert.ok(!finalRecall.items.some((item: any) => String(item.content).includes("OPT-BLOCKED-GROUP-AFTER")));
  for (const token of ["OPT-SURVIVE-AGENT", "OPT-SURVIVE-APP", "OPT-SURVIVE-DM", "OPT-SURVIVE-DM-AFTER"]) {
    assert.ok(finalRecall.items.some((item: any) => String(item.content).includes(token)), `expected ${token}`);
  }
  await s.close();
});

test("Sol R1 P1 #3: live account-bound sink delivers validated envelopes to account brain before checkpoint commit and fails closed on 403", async () => {
  const room = new TestRoom("!sink-room:matrix.test", OWNER_A, "group");
  room.message("@person1:matrix.test", "LIVE-SINK-CANARY-1");
  const f = fixture(A, [room]);
  const s = await space(A);

  const delivered: Array<{ url: string; auth: string | null; redirect: string | undefined; body: any }> = [];
  let sinkStatus = 200;
  let sinkError = "";
  let sinkRawResponse: Response | null = null;
  const sink = createAccountBrainMatrixSink({
    baseUrl: "http://127.0.0.1:49999",
    ingestToken: "sink-secret-token",
    fetch: async (input, init) => {
      const headers = new Headers(init?.headers);
      const body = JSON.parse(String(init?.body ?? "{}"));
      delivered.push({ url: String(input), auth: headers.get("authorization"), redirect: init?.redirect, body });
      if (sinkRawResponse) {
        const resp = sinkRawResponse;
        sinkRawResponse = null;
        return resp;
      }
      if (sinkStatus !== 200) {
        return new Response(JSON.stringify({ ok: false, error: sinkError }), { status: sinkStatus });
      }
      return new Response(
        JSON.stringify({
          ok: true,
          owner: body.owner,
          sourceId: "matrix",
          revision: 1,
          activePages: 1,
          counts: {
            ingested: 1,
            edited: 0,
            redacted: 0,
            suppressed: 0,
            skippedGoogle: 0,
            skippedOther: 0,
            staleEpoch: 0,
          },
        }),
        { status: 200 },
      );
    },
  });

  // First attempt: sink refuses with 403 memory_off -> collect fails closed and checkpoint NEVER advances!
  sinkStatus = 403;
  sinkError = "memory_off";
  await assert.rejects(
    f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A), { sink }),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_off",
  );
  assert.equal(s.journal.checkpoints.size, 0, "checkpoint must NOT advance when account brain sink rejects");

  // Sol R3 P1 #3: A 200 HTML/fallback page without a valid owner-bound JSON receipt MUST fail closed!
  sinkRawResponse = new Response("<html>login</html>", { status: 200, headers: { "content-type": "text/html" } });
  await assert.rejects(
    f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A), { sink }),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_unavailable",
  );
  assert.equal(s.journal.checkpoints.size, 0, "checkpoint must NOT advance on non-receipt 200 HTML response");

  // Sol R4 P1 #3: An incomplete JSON receipt missing counts/activePages MUST fail closed!
  sinkRawResponse = new Response(JSON.stringify({ ok: true, owner: A, sourceId: "matrix", revision: 1 }), { status: 200 });
  await assert.rejects(
    f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A), { sink }),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_unavailable",
  );
  assert.equal(s.journal.checkpoints.size, 0, "checkpoint must NOT advance on incomplete receipt missing counts/activePages");

  // Sol R3 P1 #3: A 200 JSON receipt for a DIFFERENT owner MUST fail closed with memory_denied!
  sinkRawResponse = new Response(JSON.stringify({ ok: true, owner: B, sourceId: "matrix", revision: 1 }), { status: 200 });
  await assert.rejects(
    f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A), { sink }),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_denied",
  );
  assert.equal(s.journal.checkpoints.size, 0, "checkpoint must NOT advance on mismatched owner receipt");

  // Sol R2 P1 #4: 409 revision_mismatch fails closed as memory_off with ZERO checkpoint advance!
  sinkRawResponse = new Response(JSON.stringify({ ok: false, error: "revision_mismatch" }), { status: 409 });
  await assert.rejects(
    f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A), { sink }),
    (error: any) => error instanceof MatrixCollectorError && error.code === "memory_off",
  );
  assert.equal(s.journal.checkpoints.size, 0, "checkpoint must NOT advance on 409 revision_mismatch");

  // Second attempt: sink accepts with valid owner-bound receipt -> checkpoint advances!
  sinkStatus = 200;
  let res = await f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A), { sink });
  for (let guard = 0; !res.complete && guard < 20; guard += 1) {
    res = await f.collector.collect({ control: s.control, pool: s.pool }, owner(A, OWNER_A), { sink });
  }
  assert.equal(res.complete, true);
  assert.ok(s.journal.checkpoints.size > 0);
  const lastDelivery = delivered[delivered.length - 1]!;
  assert.equal(lastDelivery.url, "http://127.0.0.1:49999/_internal/matrix/ingest");
  assert.equal(lastDelivery.auth, "Bearer sink-secret-token");
  assert.equal(lastDelivery.redirect, "error");
  assert.equal(lastDelivery.body.owner, A);
  assert.equal(lastDelivery.body.accountId, A);
  assert.equal(lastDelivery.body.principalId, A);
  assert.equal(lastDelivery.body.expectedRevision, 1);
  assert.ok(lastDelivery.body.items.some((item: any) => item.envelope?.content?.text === "LIVE-SINK-CANARY-1"));
  await s.close();
});
