import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { test } from "node:test";
// @ts-expect-error test-only in-memory brain harness backed by local-brain BrainState.
import { TestBrain, TestBrainPool } from "./__tests__/brain-test-harness.mjs";
import {
  createAccountBrainMatrixSink,
  matrixCollector,
  MatrixCollectorError,
  MATRIX_COLLECTOR_LIMITS,
  type MatrixAccountBrainBatch,
  type MatrixCollectorSink,
  type MatrixSinkBatchResult,
} from "./matrix-collector.ts";
import type { Rpc } from "./matrix-authority.ts";

const OWNER = "64200000-0000-4000-8000-000000000021";
const AGENT = "64200000-0000-4000-8000-000000000022";
const OWNER_MATRIX = "@owner:matrix.test";
const AGENT_MATRIX = "@assistant:matrix.test";
const ROOM = "!assistant1:matrix.test";
const DEVICE = "ATUMCV0123456789ABCDEF";
const BASE_TS = 1_797_159_600_000;

interface StreamEvent {
  event_id: string;
  room_id: string;
  type: string;
  sender: string;
  origin_server_ts: number;
  content: Record<string, unknown>;
  redacts?: string;
  pos: number;
}

class CollectorTestHomeserver {
  readonly events: StreamEvent[] = [];
  tombstoned = false;
  rejectForwardToken: string | null = null;
  onForwardRequest: ((from: string | null) => Promise<void> | void) | null = null;
  readonly calls: Array<{ path: string; query: Record<string, string> }> = [];
  private seq = 0;

  pushMessage(sender: string, body: string, pos: number, at = BASE_TS + pos * 10, extra: Record<string, unknown> = {}) {
    this.seq += 1;
    const ev: StreamEvent = {
      event_id: `$ev_${this.seq}`,
      room_id: ROOM,
      type: "m.room.message",
      sender,
      origin_server_ts: at,
      content: { msgtype: "m.text", body, ...extra },
      pos,
    };
    this.events.push(ev);
    return ev;
  }

  pushEdit(sender: string, targetId: string, body: string, pos: number, at = BASE_TS + pos * 10) {
    return this.pushMessage(sender, `* ${body}`, pos, at, {
      "m.new_content": { msgtype: "m.text", body },
      "m.relates_to": { rel_type: "m.replace", event_id: targetId },
    });
  }

  pushRedaction(sender: string, targetId: string, pos: number, at = BASE_TS + pos * 10) {
    this.seq += 1;
    const ev: StreamEvent = {
      event_id: `$red_${this.seq}`,
      room_id: ROOM,
      type: "m.room.redaction",
      sender,
      origin_server_ts: at,
      redacts: targetId,
      content: {},
      pos,
    };
    this.events.push(ev);
    return ev;
  }

  /**
   * Append an event into forward-page order even if its stream position is <= a previous cut
   * (tests T2.4 & T2.13).
   */
  pushOutOfOrderMessage(sender: string, body: string, pos: number, at: number) {
    return this.pushMessage(sender, body, pos, at);
  }

  fetch = (async (input: URL | string) => {
    const url = new URL(String(input));
    const path = decodeURIComponent(url.pathname);
    const query = Object.fromEntries(url.searchParams.entries());
    this.calls.push({ path, query });

    if (path === "/_matrix/client/v3/sync") {
      const stateEvents: Array<Record<string, unknown>> = [
        { event_id: "$create", type: "m.room.create", state_key: "", sender: OWNER_MATRIX, origin_server_ts: BASE_TS, content: { room_version: "11", type: "io.atum.assistant" } },
        { event_id: "$hv", type: "m.room.history_visibility", state_key: "", sender: OWNER_MATRIX, origin_server_ts: BASE_TS, content: { history_visibility: "joined" } },
        { event_id: "$m1", type: "m.room.member", state_key: OWNER_MATRIX, sender: OWNER_MATRIX, origin_server_ts: BASE_TS, content: { membership: "join" } },
        { event_id: "$m2", type: "m.room.member", state_key: AGENT_MATRIX, sender: AGENT_MATRIX, origin_server_ts: BASE_TS, content: { membership: "join" } },
      ];
      if (this.tombstoned) {
        stateEvents.push({
          event_id: "$tomb", type: "m.room.tombstone", state_key: "", sender: OWNER_MATRIX,
          origin_server_ts: BASE_TS + 9999, content: { replacement_room: "!next:matrix.test" },
        });
      }
      return Response.json({
        next_batch: `s${this.events.length}_0`,
        rooms: { join: { [ROOM]: { state: { events: stateEvents }, timeline: { events: [] }, summary: { "m.joined_member_count": 2 } } } },
        account_data: { events: [] },
      });
    }

    const ctxMatch = /^\/_matrix\/client\/v3\/rooms\/(.+)\/context\/(.+)$/u.exec(path);
    if (ctxMatch) {
      assert.equal(query.limit, "0");
      const ev = this.events.find((e) => e.event_id === ctxMatch[2]);
      if (!ev) return Response.json({ errcode: "M_NOT_FOUND" }, { status: 404 });
      return Response.json({ start: `s${ev.pos}_0`, end: `s${ev.pos}_0`, event: ev });
    }

    const msgMatch = /^\/_matrix\/client\/v3\/rooms\/(.+)\/messages$/u.exec(path);
    if (msgMatch) {
      const limit = Math.max(1, Number(query.limit ?? 50));
      if (query.dir === "b") {
        const endIdx = query.from ? Number(/^t(\d+)-/u.exec(query.from)?.[1] ?? this.events.length) : this.events.length;
        const startIdx = Math.max(0, endIdx - limit);
        const topPos = this.events[endIdx - 1]?.pos ?? 0;
        return Response.json({
          start: `t${endIdx}-${topPos}`,
          end: startIdx > 0 ? `t${startIdx}-${this.events[startIdx - 1]?.pos ?? 0}` : null,
          chunk: this.events.slice(startIdx, endIdx).reverse(),
        });
      }
      if (query.dir === "f") {
        if (this.onForwardRequest) await this.onForwardRequest(query.from ?? null);
        if (this.rejectForwardToken && query.from === this.rejectForwardToken) {
          return Response.json({ errcode: "M_UNKNOWN_POS" }, { status: 400 });
        }
        const fromIdx = query.from ? Number(/^t(\d+)-/u.exec(query.from)?.[1] ?? 0) : 0;
        const toIdx = Math.min(this.events.length, fromIdx + limit);
        const endPos = this.events[toIdx - 1]?.pos ?? 0;
        return Response.json({
          start: `t${fromIdx}-0`,
          end: `t${toIdx}-${endPos}`,
          chunk: this.events.slice(fromIdx, toIdx),
        });
      }
    }

    return Response.json({ errcode: "M_NOT_FOUND" }, { status: 404 });
  }) as typeof fetch;
}

/**
 * In-memory faithful drive-brain sink matching G1 semantics (mandatory expectedRevision,
 * revision_mismatch on stale revision, sticky tombstone, epoch suppression & lift at epoch > sinkEpoch,
 * prefix-verified purgeVerified + sinkEpoch).
 */
class FaithfulDriveBrainSink implements MatrixCollectorSink {
  readonly batches: MatrixAccountBrainBatch[] = [];
  readonly rooms = new Map<string, { policyEpoch: number; suppressed: boolean; tombstoned: boolean; texts: Map<string, string> }>();
  forcePurgeUnverified = false;
  getRevision: () => { state: string; revision: number };

  constructor(getRevision: () => { state: string; revision: number }) {
    this.getRevision = getRevision;
  }

  async writeBatch(batch: MatrixAccountBrainBatch): Promise<MatrixSinkBatchResult> {
    this.batches.push(structuredClone(batch));
    if (!Number.isSafeInteger(batch.expectedRevision) || (batch.expectedRevision ?? 0) < 1) {
      throw new MatrixCollectorError("invalid_request");
    }
    const ctrl = this.getRevision();
    if (ctrl.state !== "on" || ctrl.revision !== batch.expectedRevision) {
      throw new MatrixCollectorError("memory_off");
    }

    const roomPurges: Record<string, { roomId: string; purgeVerified: boolean; sinkEpoch: number; tombstoned: boolean }> = {};
    for (const item of batch.items) {
      if ("withdrawal" in item) {
        const w = item.withdrawal as any;
        const roomId = w.scope.source.id as string;
        const existing = this.rooms.get(roomId) ?? { policyEpoch: 1, suppressed: false, tombstoned: false, texts: new Map() };
        const nextEpoch = Math.max(existing.policyEpoch, Number(w.policyEpoch ?? 1));
        existing.policyEpoch = nextEpoch;
        existing.suppressed = true;
        existing.tombstoned = existing.tombstoned || w.reason === "delete";
        existing.texts.clear();
        this.rooms.set(roomId, existing);
        roomPurges[roomId] = {
          roomId,
          purgeVerified: !this.forcePurgeUnverified,
          sinkEpoch: existing.policyEpoch,
          tombstoned: existing.tombstoned,
        };
      } else if ("envelope" in item) {
        const env = item.envelope as any;
        const roomId = env.source.id as string;
        const existing = this.rooms.get(roomId) ?? { policyEpoch: env.policy.epoch, suppressed: false, tombstoned: false, texts: new Map() };
        this.rooms.set(roomId, existing);
        if (existing.tombstoned) continue;
        if (existing.suppressed) {
          if (env.policy.epoch <= existing.policyEpoch) continue;
          existing.suppressed = false;
          existing.policyEpoch = env.policy.epoch;
        } else if (env.policy.epoch > existing.policyEpoch) {
          existing.policyEpoch = env.policy.epoch;
        }
        if (env.object.kind === "redaction") {
          existing.texts.delete(env.object.replaces);
        } else if (env.object.kind === "edit") {
          existing.texts.set(env.object.replaces, env.content.text);
        } else {
          existing.texts.set(env.object.id, env.content.text);
        }
      }
    }

    const list = Object.values(roomPurges);
    return {
      ok: true,
      owner: batch.owner,
      sourceId: "matrix",
      revision: ctrl.revision,
      purgeVerified: list.length > 0 && list.every((p) => p.purgeVerified),
      sinkEpoch: list.length === 1 ? list[0]!.sinkEpoch : null,
      ...(list.length > 0 ? { roomPurges } : {}),
    };
  }

  allTexts(roomId = ROOM): string[] {
    return [...(this.rooms.get(roomId)?.texts.values() ?? [])];
  }
}

class MemoryJournal {
  data: Array<Record<string, unknown>> = [];
  checkpoints = new Map<string, { cursor: string; revision: number }>();
  async open() { return structuredClone(this.data); }
  assertAvailable() {}
  async records() { return structuredClone(this.data); }
  async append(records: Array<Record<string, unknown>>) { this.data.push(...structuredClone(records)); }
  async close() {}
  async readCollectionCheckpoint(source: string) {
    const row = this.checkpoints.get(source);
    return row ? { ...row } : null;
  }
  async compareAndSetCollectionCheckpoint(change: { source: string; expectedCursor: string | null; expectedRevision: number | null; nextCursor: string }) {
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

class MemoryEngine {
  pages = new Map<string, string>();
  async start() {}
  async stop() {}
  cancel() {}
  async call(method: string, args: Record<string, any>) {
    if (method === "get_page") return { compiled_truth: this.pages.get(args.slug) ?? "" };
    if (method === "put_page") { this.pages.set(args.slug, args.content); return {}; }
    if (method === "delete_page") { this.pages.delete(args.slug); return {}; }
    if (method === "purge_deleted_pages") return {};
    if (method === "search") return [];
    return {};
  }
}

interface SqlRoomRow {
  roomId: string;
  state: "excluded" | "resuming" | "included";
  generation: number;
  resumeToken: string | null;
  resumePosition: number | null;
  resumedAtMs: number | null;
  purgeDue: number | null;
  purged: number | null;
  sinkEpoch: number | null;
}

async function createCollectorHarness(withSink = true) {
  const home = new CollectorTestHomeserver();
  const journal = new MemoryJournal();
  const engine = new MemoryEngine();
  let controlState = { state: "on", revision: 1 };
  let policyRevision = 0;
  let failListRpc = false;
  const sqlRooms = new Map<string, SqlRoomRow>();
  const purgeAckCalls: Array<Record<string, unknown>> = [];

  const control = {
    async read() { return { ...controlState }; },
    subscribe() { return () => {}; },
  };
  const pool = new TestBrainPool({
    control,
    createAccount: async () => {
      const brain = new TestBrain({ principal: OWNER, journal, engine });
      return { brain, engine };
    },
    forgetAccount: async () => ({ status: "partial" }),
    maxAccounts: 2,
  });
  await pool.use(OWNER, async () => undefined);

  const sink = new FaithfulDriveBrainSink(() => ({ ...controlState }));

  const rpc: Rpc = async (name, args) => {
    if (name === "chat_view_begin") return { action: "create", operationId: randomUUID(), deviceId: DEVICE, sessionId: null };
    if (name === "chat_view_finish" || name === "chat_view_abandon") return true;
    if (name === "matrix_agents_projection") return [{ roomId: ROOM, agentPrincipal: AGENT, matrixUser: AGENT_MATRIX }];
    if (name === "chat_memory_list") {
      if (failListRpc) throw new Error("sql_list_failed");
      const cr = [...sqlRooms.values()].map((r) => ({
        ...r,
        purgeOwed: r.purgeDue !== null && r.purgeDue > (r.purged ?? 0),
      }));
      const rooms = cr.map((r) => ({
        roomId: r.roomId,
        eligible: true,
        capability: { enforced: true },
        state: r.state,
        generation: r.generation,
        enforcement: "confirmed",
        ...(r.state === "included" && r.resumedAtMs ? { resumedAtMs: r.resumedAtMs } : {}),
        knowledgeBase: r.purgeDue === null ? "none" : r.purgeDue > (r.purged ?? 0) ? "reconciling" : "purged",
      }));
      return { v: 1, revision: policyRevision, rooms, collectorRooms: cr };
    }
    if (name === "chat_memory_purge_ack") {
      purgeAckCalls.push({ ...args });
      const row = sqlRooms.get(String(args.p_room_id));
      assert.ok(row, "purge_ack room must exist");
      row.purged = Math.max(row.purged ?? 0, Number(args.p_generation));
      row.sinkEpoch = Math.max(row.sinkEpoch ?? 0, Number(args.p_sink_epoch));
      return { outcome: "ok", roomId: row.roomId, purgeDue: row.purgeDue, purged: row.purged, sinkEpoch: row.sinkEpoch, knowledgeBase: "purged" };
    }
    throw new Error(`unexpected rpc ${name}`);
  };

  const mas = {
    async session(action: string) {
      return action === "revoke"
        ? null
        : { data: { id: "MASSESSION1", attributes: { access_token: "syt_col", expires_at: new Date(BASE_TS + 3_600_000).toISOString() } } };
    },
    async userMatrixId() { return OWNER_MATRIX; },
  };

  let clock = BASE_TS;
  const collector = matrixCollector({
    rpc,
    mas,
    homeserverUrl: "https://matrix.test",
    fetch: home.fetch,
    now: () => (clock += 10),
    pageSize: 50,
    maxPages: 20,
    ...(withSink ? { sink } : {}),
  });

  const owner = { principal: OWNER, issuer: "https://mas.test/", masUser: "OWNER" };
  const runToComplete = async () => {
    let res = await collector.collect({ control, pool }, owner);
    for (let guard = 0; !res.complete && guard < 10; guard += 1) {
      res = await collector.collect({ control, pool }, owner);
    }
    return res;
  };

  const turnOn = (roomId = ROOM) => {
    policyRevision += 1;
    controlState.revision += 1;
    const prev = sqlRooms.get(roomId);
    sqlRooms.set(roomId, {
      roomId,
      state: "excluded",
      generation: policyRevision,
      resumeToken: null,
      resumePosition: null,
      resumedAtMs: null,
      purgeDue: policyRevision,
      purged: prev?.purged ?? null,
      sinkEpoch: prev?.sinkEpoch ?? null,
    });
  };

  const turnOff = (resumeToken: string, resumePosition: number, roomId = ROOM) => {
    policyRevision += 2; // Phase 1 resuming + Phase 2 included
    controlState.revision += 2;
    const prev = sqlRooms.get(roomId)!;
    sqlRooms.set(roomId, {
      ...prev,
      state: "included",
      generation: policyRevision,
      resumeToken,
      resumePosition,
      resumedAtMs: BASE_TS + resumePosition * 10,
    });
  };

  const readCursor = () => {
    const raw = journal.checkpoints.get(MATRIX_COLLECTOR_LIMITS.checkpointSource)?.cursor;
    return raw ? JSON.parse(raw) : null;
  };

  return {
    home,
    journal,
    sink,
    control,
    pool,
    collector,
    owner,
    sqlRooms,
    purgeAckCalls,
    runToComplete,
    turnOn,
    turnOff,
    readCursor,
    setControl(state: string, revision: number) { controlState = { state, revision }; },
    getControl() { return { ...controlState }; },
    setFailListRpc(v: boolean) { failListRpc = v; },
    async close() { await pool.close(); },
  };
}

test("P2b T1.10 & T1.7: chat_memory_list failure aborts pass; sink refuses missing expectedRevision", async () => {
  const h = await createCollectorHarness();
  try {
    h.setFailListRpc(true);
    await assert.rejects(
      h.collector.collect({ control: h.control, pool: h.pool }, h.owner),
      (err: any) => err instanceof MatrixCollectorError && err.code === "memory_unavailable",
    );
    assert.equal(h.home.calls.length, 0, "must abort before any Matrix I/O");

    // T1.7: createAccountBrainMatrixSink enforces mandatory expectedRevision
    const httpSink = createAccountBrainMatrixSink({
      baseUrl: "http://127.0.0.1:49999",
      ingestToken: "tok",
      fetch: async () => new Response("{}", { status: 200 }),
    });
    await assert.rejects(
      // @ts-expect-error exercise an untyped caller missing the mandatory revision
      httpSink.writeBatch({ accountId: OWNER, principalId: OWNER, owner: OWNER, items: [] }),
      (err: any) => err instanceof MatrixCollectorError && err.code === "invalid_request",
    );
  } finally {
    await h.close();
  }
});

test("P2b T1.6: no sink or another room's purge proof cannot discharge debt", async () => {
  for (const withSink of [false, true]) {
    const h = await createCollectorHarness(withSink);
    try {
      h.turnOn();
      if (withSink) {
        const write = h.sink.writeBatch.bind(h.sink);
        h.sink.writeBatch = async (batch) => {
          const result = await write(batch);
          const other = "!other:matrix.test";
          return { ...result, roomPurges: { [other]: { roomId: other, purgeVerified: true, sinkEpoch: 5 } } };
        };
      }
      await assert.rejects(h.runToComplete(), { code: "memory_unavailable" });
      assert.equal(h.purgeAckCalls.length, 0);
      assert.equal(h.readCursor(), null);
      assert.equal(h.home.calls.length, 0);
    } finally {
      await h.close();
    }
  }
});

test("P2b T2.10: a tombstone received while already opted out is durable", async () => {
  const h = await createCollectorHarness();
  try {
    h.turnOn();
    await h.runToComplete();
    h.home.tombstoned = true;
    await h.runToComplete();
    assert.equal(h.readCursor().rooms[ROOM].state, "tombstoned");
    assert.equal(h.sink.rooms.get(ROOM)?.tombstoned, true);
  } finally {
    await h.close();
  }
});

test("P2b T1.1 & T1.2: pass paused after reading a forward page across ON fails closed without indexing X or advancing checkpoint", async () => {
  const h = await createCollectorHarness();
  try {
    h.home.pushMessage(OWNER_MATRIX, "INITIAL-BEFORE-ON", 10);
    await h.runToComplete();
    const checkpointBefore = h.journal.checkpoints.get(MATRIX_COLLECTOR_LIMITS.checkpointSource)!.cursor;
    assert.deepEqual(h.sink.allTexts(), ["INITIAL-BEFORE-ON"]);

    // Add X and pause right after reading the forward page, then turn ON mid-pass!
    h.home.pushMessage(OWNER_MATRIX, "SENSITIVE-X-MID-PASS", 20);
    h.home.onForwardRequest = () => {
      h.home.onForwardRequest = null;
      h.turnOn();
    };

    await assert.rejects(
      h.collector.collect({ control: h.control, pool: h.pool }, h.owner),
      (err: any) => err instanceof MatrixCollectorError && err.code === "memory_off",
    );

    assert.ok(!h.sink.allTexts().includes("SENSITIVE-X-MID-PASS"), "X must never reach sink");
    assert.equal(
      h.journal.checkpoints.get(MATRIX_COLLECTOR_LIMITS.checkpointSource)!.cursor,
      checkpointBefore,
      "checkpoint must NOT advance when ON races the pass",
    );
  } finally {
    await h.close();
  }
});

test("P2b T1.3, T1.4, T1.4a, T1.4b, T1.5, T1.6: purge discharge without cursor, ON->OFF zero passes between, crash after ack, stale cursor rebuild, failed purge stops pass", async () => {
  const h = await createCollectorHarness();
  try {
    // Index initial message X1
    h.home.pushMessage(OWNER_MATRIX, "INDEXED-X1", 10);
    await h.runToComplete();
    assert.deepEqual(h.sink.allTexts(), ["INDEXED-X1"]);

    // T1.3: Simulate crash before checkpoint commit by deleting checkpoint while sink still has INDEXED-X1!
    h.journal.checkpoints.clear();
    h.turnOn();
    // T1.6: If sink fails to verify purge -> pass stops, NO ack, NO ingest!
    h.sink.forcePurgeUnverified = true;
    await assert.rejects(
      h.collector.collect({ control: h.control, pool: h.pool }, h.owner),
      (err: any) => err instanceof MatrixCollectorError && err.code === "memory_unavailable",
    );
    assert.equal(h.purgeAckCalls.length, 0);
    h.sink.forcePurgeUnverified = false;

    // Now purge succeeds even with NO cursor record of ROOM!
    await h.runToComplete();
    assert.equal(h.purgeAckCalls.length, 1);
    assert.deepEqual(h.sink.allTexts(), []);
    assert.equal(h.sqlRooms.get(ROOM)!.purged, 1);
    assert.equal(h.sqlRooms.get(ROOM)!.sinkEpoch, 1);

    // T1.4a: Crash immediately after purge ack (clear checkpoint), OFF, then Y arrives ->
    // cursor rebuilt from SQL with epoch = sink_epoch + 1 = 2 and forward = resume_token!
    h.journal.checkpoints.clear();
    h.home.pushMessage(OWNER_MATRIX, "EXCLUDED-X2", 20);
    const cutIdx = h.home.events.length; // index 2 (after X2 at pos 20)
    h.turnOff(`t${cutIdx}-20`, 20);
    h.home.pushMessage(OWNER_MATRIX, "RESUMED-Y1", 30);

    await h.runToComplete();
    assert.deepEqual(h.sink.allTexts(), ["RESUMED-Y1"]);
    const cursorAfterY1 = h.readCursor();
    assert.equal(cursorAfterY1.rooms[ROOM].epoch, 2);
    assert.equal(cursorAfterY1.rooms[ROOM].policyGeneration, h.sqlRooms.get(ROOM)!.generation);

    // T1.4: Indexed room; ON; OFF; ZERO passes between -> old pages purged, then resumes at sink_epoch + 1!
    h.turnOn();
    h.home.pushMessage(OWNER_MATRIX, "EXCLUDED-X3-BETWEEN", 40);
    const cutIdx2 = h.home.events.length;
    h.turnOff(`t${cutIdx2}-40`, 40);
    h.home.pushMessage(OWNER_MATRIX, "RESUMED-Y2", 50);

    // T1.4b: Cursor is STILL intact from the older generation with a non-null forward token (`t3-30`)!
    const staleCursorBefore = h.readCursor();
    assert.ok(staleCursorBefore.rooms[ROOM].forward !== null);
    assert.notEqual(staleCursorBefore.rooms[ROOM].policyGeneration, h.sqlRooms.get(ROOM)!.generation);

    // T1.5: Simulate 0259 off then back on -> obligation discharges on first pass when on!
    const revNow = h.getControl().revision;
    h.setControl("off", revNow);
    await assert.rejects(
      h.collector.collect({ control: h.control, pool: h.pool }, h.owner),
      (err: any) => err instanceof MatrixCollectorError && err.code === "memory_off",
    );
    h.setControl("on", revNow + 1);

    await h.runToComplete();
    // Old Y1 purged, X3 skipped, ONLY Y2 present at epoch >= 3!
    assert.deepEqual(h.sink.allTexts(), ["RESUMED-Y2"]);
    assert.ok(h.readCursor().rooms[ROOM].epoch >= 3);
    assert.equal(h.readCursor().rooms[ROOM].policyGeneration, h.sqlRooms.get(ROOM)!.generation);
  } finally {
    await h.close();
  }
});

test("P2b T2.1, T2.3, T2.4, T2.5, T2.6, T2.7, T2.8, T2.9, T2.10, T2.11, T2.13: boundary stream positions, edits, redactions, reply quotes, deleted checkpoint, tombstone, poisoned token", async () => {
  const h = await createCollectorHarness();
  try {
    // Excluded phase: X1 (pos 10) and X_sameTs (pos 20, ts = T_SPLIT)
    const T_SPLIT = BASE_TS + 5000;
    const x1 = h.home.pushMessage(OWNER_MATRIX, "SECRET-X1", 10, BASE_TS + 1000);
    const xSameTs = h.home.pushMessage(OWNER_MATRIX, "SECRET-SAME-TS-BEFORE", 20, T_SPLIT);
    h.turnOn();
    await h.runToComplete();

    // OFF cut at index 2, position 20
    const cutIdx = h.home.events.length;
    h.turnOff(`t${cutIdx}-20`, 20);

    // T2.3: Event with SAME origin_server_ts = T_SPLIT right after cut (pos 21) -> admitted!
    const ySameTs = h.home.pushMessage(OWNER_MATRIX, "ALLOWED-SAME-TS-AFTER", 21, T_SPLIT);
    // T2.13 & T2.4: Ordinary message returned by forward page whose position is at/before cut (pos 19, old ts) -> NOT admitted!
    h.home.pushOutOfOrderMessage(OWNER_MATRIX, "OUT-OF-ORDER-PRE-CUT", 19, BASE_TS + 500);
    // T2.5: Edit of X1 delivered BEFORE Y and AFTER Y -> absent in both orders!
    h.home.pushEdit(OWNER_MATRIX, x1.event_id, "EDITED-X1-BEFORE-Y", 22);
    // T2.1 & T2.6: Y message + Edit of Y -> present with edited text!
    const yMain = h.home.pushMessage(OWNER_MATRIX, "MAIN-Y-ORIG", 23);
    h.home.pushEdit(OWNER_MATRIX, yMain.event_id, "MAIN-Y-EDITED", 24);
    h.home.pushEdit(OWNER_MATRIX, xSameTs.event_id, "EDITED-X-AFTER-Y", 25);
    // T2.7: Redaction of X1 before/after edit of X -> no text, no error!
    h.home.pushRedaction(OWNER_MATRIX, x1.event_id, 26);
    // T2.8: Reply to X1 with automatic Matrix `> ` quote fallback -> reply text present, quoted X1 stripped!
    h.home.pushMessage(
      OWNER_MATRIX,
      "> <@owner:matrix.test> SECRET-X1\n\nREPLY-BODY-Y-ONLY",
      27,
      BASE_TS + 9000,
      { "m.relates_to": { "m.in_reply_to": { event_id: x1.event_id } } },
    );

    // T2.9: Delete collector checkpoint after resume while sink is intact -> forward from stored token, ZERO backfill!
    h.journal.checkpoints.clear();
    await h.runToComplete();

    const texts = h.sink.allTexts();
    assert.ok(texts.includes("ALLOWED-SAME-TS-AFTER"), "T2.3 post-cut same-ts event must be present");
    assert.ok(texts.includes("MAIN-Y-EDITED"), "T2.6 edit of Y must be present");
    assert.ok(texts.includes("REPLY-BODY-Y-ONLY"), "T2.8 reply body must be present");
    for (const forbidden of [
      "SECRET-X1",
      "SECRET-SAME-TS-BEFORE",
      "OUT-OF-ORDER-PRE-CUT",
      "EDITED-X1-BEFORE-Y",
      "EDITED-X-AFTER-Y",
    ]) {
      assert.ok(!texts.some((t) => t.includes(forbidden)), `excluded content "${forbidden}" must be absent`);
    }

    // T2.11: Stored token rejected (400 M_UNKNOWN_POS) -> room poisoned, nothing ingested!
    h.turnOn();
    await h.runToComplete();
    const badTok = `t${h.home.events.length}-27`;
    h.turnOff(badTok, 27);
    h.home.rejectForwardToken = badTok;
    h.home.pushMessage(OWNER_MATRIX, "AFTER-BAD-TOKEN", 30);
    const poisonedRes = await h.runToComplete();
    assert.equal(poisonedRes.poisoned.length, 1);
    assert.equal(poisonedRes.poisoned[0]!.roomId, ROOM);
    assert.ok(!h.sink.allTexts().includes("AFTER-BAD-TOKEN"));
    h.home.rejectForwardToken = null;

    // T2.10: Tombstoned room -> never resumes even if SQL later shows included!
    h.home.tombstoned = true;
    await h.runToComplete();
    assert.equal(h.readCursor().rooms[ROOM].state, "tombstoned");
    // Incremental sync omits the old state event while the policy toggles again.
    h.home.tombstoned = false;
    h.turnOn();
    await h.runToComplete();
    assert.equal(h.readCursor().rooms[ROOM].state, "tombstoned");
    h.turnOff(`t${h.home.events.length}-30`, 30);
    h.home.pushMessage(OWNER_MATRIX, "AFTER-TOMBSTONE-NEVER", 40);
    await h.runToComplete();
    assert.equal(h.readCursor().rooms[ROOM].state, "tombstoned");
    assert.ok(!h.sink.allTexts().includes("AFTER-TOMBSTONE-NEVER"));
  } finally {
    await h.close();
  }
});
