import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { chmod, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { run } from './memory-collector-once.mjs';

const OWNER = '64200000-0000-4000-8000-000000000041';
const AGENT = '64200000-0000-4000-8000-000000000042';
const ISSUER = 'https://mas.test/';
const OWNER_MATRIX = '@owner:matrix.test';
const AGENT_MATRIX = '@assistant:matrix.test';
const ROOM_ID = '!assistant-seam:matrix.test';
const DEVICE = 'ATUMCV0123456789ABCDEF';
const BASE_TS = 1_797_159_600_000;

async function tempRecord() {
  const dir = await mkdtemp(join(tmpdir(), 'chat-memory-collector-once-'));
  const path = join(dir, 'job.json');
  await writeFile(path, JSON.stringify({ version: 1, owner: OWNER }), { mode: 0o600 });
  await chmod(path, 0o600);
  return { path, cleanup: () => rm(dir, { recursive: true, force: true }) };
}

test('memory-collector-once end-to-end HTTP sink seam: mandatory expectedRevision, purgeVerified -> chat_memory_purge_ack, and OFF boundary enforcement', async () => {
  const record = await tempRecord();
  const sinkBatches = [];
  const purgeAcks = [];
  const checkpoints = new Map();
  let controlRevision = 2;

  // Simulated SQL state: room was turned ON (purgeDue=1, purged=null) and then OFF (included at pos 20, token t2-20)
  // with zero passes between (T1.4 + T2.1 + T2.8 through the real CLI runner & HTTP sink!)
  const sqlRoom = {
    roomId: ROOM_ID,
    state: 'included',
    generation: 3,
    resumeToken: 't2-20',
    resumePosition: 20,
    resumedAtMs: BASE_TS + 200,
    purgeDue: 1,
    purged: null,
    sinkEpoch: null,
  };

  // Start a real loopback HTTP server standing in for drive-brain `POST /_internal/matrix/ingest`
  let sinkEpoch = 1;
  const sinkServer = createServer(async (req, res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    sinkBatches.push(body);

    assert.equal(req.headers.authorization, 'Bearer seam-sink-token');
    assert.equal(body.owner, OWNER);
    assert.equal(body.expectedRevision, controlRevision);

    const hasWithdrawal = body.items.some((item) => item.withdrawal);
    if (hasWithdrawal) {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({
        ok: true,
        owner: OWNER,
        sourceId: 'matrix',
        revision: controlRevision,
        activePages: 0,
        counts: { ingested: 0, edited: 0, redacted: 0, suppressed: 1, skippedGoogle: 0, skippedOther: 0, staleEpoch: 0 },
        purgeVerified: true,
        sinkEpoch,
        sink_epoch: sinkEpoch,
        roomPurges: {
          [ROOM_ID]: { roomId: ROOM_ID, purgeVerified: true, sinkEpoch, sink_epoch: sinkEpoch, tombstoned: false },
        },
      }));
      return;
    }

    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({
      ok: true,
      owner: OWNER,
      sourceId: 'matrix',
      revision: controlRevision,
      activePages: body.items.length,
      counts: { ingested: body.items.length, edited: 0, redacted: 0, suppressed: 0, skippedGoogle: 0, skippedOther: 0, staleEpoch: 0 },
    }));
  });

  await new Promise((resolve) => sinkServer.listen(0, '127.0.0.1', resolve));
  const address = sinkServer.address();
  const sinkUrl = `http://127.0.0.1:${address.port}`;

  const events = [
    { event_id: '$x1', room_id: ROOM_ID, type: 'm.room.message', sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 10, content: { msgtype: 'm.text', body: 'EXCLUDED-X1' }, pos: 10 },
    { event_id: '$x2', room_id: ROOM_ID, type: 'm.room.message', sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 20, content: { msgtype: 'm.text', body: 'EXCLUDED-X2' }, pos: 20 },
    { event_id: '$preOnForward', room_id: ROOM_ID, type: 'm.room.message', sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 25, content: { msgtype: 'm.text', body: 'PRE-CUT-ON-FORWARD' }, pos: 19 },
    { event_id: '$y1', room_id: ROOM_ID, type: 'm.room.message', sender: OWNER_MATRIX, origin_server_ts: BASE_TS + 30, content: { msgtype: 'm.text', body: '> <@owner:matrix.test> EXCLUDED-X1\n\nPOST-CUT-Y1' }, pos: 30 },
  ];

  const service = {
    schema(name) {
      assert.equal(name, 'atum');
      return {
        from(table) {
          return {
            select() {
              return {
                eq() {
                  return {
                    async maybeSingle() {
                      if (table === 'principals') return { data: { state: 'active', kind: 'human' }, error: null };
                      if (table === 'principal_identities') return { data: { issuer: ISSUER, subject: 'OWNER' }, error: null };
                      return { data: null, error: null };
                    },
                  };
                },
              };
            },
          };
        },
        async rpc(rpcName, args) {
          if (rpcName === 'chat_view_begin') return { data: { action: 'create', operationId: randomUUID(), deviceId: DEVICE, sessionId: null }, error: null };
          if (rpcName === 'chat_view_finish' || rpcName === 'chat_view_abandon') return { data: true, error: null };
          if (rpcName === 'matrix_agents_projection') return { data: [{ roomId: ROOM_ID, agentPrincipal: AGENT, matrixUser: AGENT_MATRIX }], error: null };
          if (rpcName === 'chat_memory_list') {
            const purgeOwed = sqlRoom.purgeDue !== null && sqlRoom.purgeDue > (sqlRoom.purged ?? 0);
            return {
              data: {
                v: 1,
                revision: sqlRoom.generation,
                rooms: [{
                  roomId: ROOM_ID,
                  eligible: true,
                  capability: { enforced: true },
                  state: sqlRoom.state,
                  generation: sqlRoom.generation,
                  enforcement: 'confirmed',
                  resumedAtMs: sqlRoom.resumedAtMs,
                  knowledgeBase: purgeOwed ? 'reconciling' : 'purged',
                }],
                collectorRooms: [{ ...sqlRoom, purgeOwed }],
              },
              error: null,
            };
          }
          if (rpcName === 'chat_memory_purge_ack') {
            purgeAcks.push({ ...args });
            sqlRoom.purged = args.p_generation;
            sqlRoom.sinkEpoch = args.p_sink_epoch;
            return { data: { outcome: 'ok', roomId: ROOM_ID, purgeDue: sqlRoom.purgeDue, purged: sqlRoom.purged, sinkEpoch: sqlRoom.sinkEpoch, knowledgeBase: 'purged' }, error: null };
          }
          return { data: null, error: { message: `unexpected_rpc_${rpcName}` } };
        },
      };
    },
  };

  const mas = {
    async userMatrixId() { return OWNER_MATRIX; },
    async session() {
      return { data: { id: 'SES1', attributes: { access_token: 'TOK1', expires_at: new Date(Date.now() + 3_600_000).toISOString() } } };
    },
  };

  const brain = {
    async readCollectionCheckpoint(source) { return checkpoints.get(source) ?? null; },
    async compareAndSetCollectionCheckpoint({ source, expectedCursor, expectedRevision, nextCursor }) {
      const row = checkpoints.get(source);
      if (expectedRevision === null) {
        if (row) return null;
        const next = { cursor: nextCursor, revision: 1 };
        checkpoints.set(source, next);
        return next;
      }
      if (!row || row.cursor !== expectedCursor || row.revision !== expectedRevision) return null;
      const next = { cursor: nextCursor, revision: row.revision + 1 };
      checkpoints.set(source, next);
      return next;
    },
    async fenceNotice() { return { active: true, since: 1 }; },
    async handle(_ctx, method, payload) {
      if (method === 'withdraw') {
        return {
          withdrawalId: payload.withdrawalId,
          state: 'recorded',
          recordedAt: BASE_TS,
          purgeBy: BASE_TS + 60_000,
          suppressionIds: [randomUUID()],
        };
      }
      if (method === 'ingest') {
        return {
          operationId: payload.operationId,
          source: payload.source,
          object: payload.object,
          state: 'accepted',
          acceptedRevision: payload.object.revision,
        };
      }
      throw new Error(`unexpected handle ${method}`);
    },
  };

  const runtime = {
    control: { async read() { return { state: 'on', revision: controlRevision }; } },
    pool: { async use(_owner, work, opts = {}) { return work(brain, opts.signal ?? new AbortController().signal); } },
    async close() {},
  };

  const customFetch = async (input, init) => {
    const url = new URL(String(input));
    if (url.origin === sinkUrl) {
      return fetch(input, init);
    }
    const path = decodeURIComponent(url.pathname);
    if (path === '/_matrix/client/v3/sync') {
      return Response.json({
        next_batch: 's4',
        rooms: {
          join: {
            [ROOM_ID]: {
              summary: { 'm.joined_member_count': 2 },
              state: {
                events: [
                  { event_id: '$c', type: 'm.room.create', state_key: '', sender: OWNER_MATRIX, origin_server_ts: BASE_TS, content: { room_version: '11', type: 'io.atum.assistant' } },
                  { event_id: '$h', type: 'm.room.history_visibility', state_key: '', sender: OWNER_MATRIX, origin_server_ts: BASE_TS, content: { history_visibility: 'joined' } },
                  { event_id: '$m1', type: 'm.room.member', state_key: OWNER_MATRIX, sender: OWNER_MATRIX, origin_server_ts: BASE_TS, content: { membership: 'join' } },
                  { event_id: '$m2', type: 'm.room.member', state_key: AGENT_MATRIX, sender: AGENT_MATRIX, origin_server_ts: BASE_TS, content: { membership: 'join' } },
                ],
              },
              timeline: { events: [] },
            },
          },
        },
        account_data: { events: [] },
      });
    }
    const ctxMatch = /^\/_matrix\/client\/v3\/rooms\/(.+)\/context\/(.+)$/u.exec(path);
    if (ctxMatch) {
      const ev = events.find((e) => e.event_id === ctxMatch[2]);
      if (!ev) return Response.json({ errcode: 'M_NOT_FOUND' }, { status: 404 });
      return Response.json({ start: `s${ev.pos}_0`, end: `s${ev.pos}_0`, event: ev });
    }
    if (path.endsWith('/messages')) {
      const from = url.searchParams.get('from');
      assert.equal(url.searchParams.get('dir'), 'f', 'must only page forward from resume_token');
      const idx = from ? Number(/^t(\d+)-/u.exec(from)?.[1] ?? 0) : 0;
      const slice = events.slice(idx);
      return Response.json({ start: from ?? 't0-0', end: `t${events.length}-30`, chunk: slice });
    }
    return Response.json({ errcode: 'M_NOT_FOUND' }, { status: 404 });
  };

  try {
    const lines = [];
    const code = await run({
      argv: ['--record', record.path, '--execute'],
      env: {
        ATUM_MATRIX_BRAIN_INGEST_URL: sinkUrl,
        ATUM_MATRIX_BRAIN_INGEST_TOKEN: 'seam-sink-token',
        ATUM_MATRIX_BRAIN_INGEST_OWNER: OWNER,
      },
      out: (line) => lines.push(line),
      deps: {
        createService: async () => service,
        loadRuntime: async () => runtime,
        matrixConfig: async () => ({ mas, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        fetch: customFetch,
      },
    });

    assert.equal(code, 0, `expected exit 0, got lines=${JSON.stringify(lines)}`);
    assert.equal(purgeAcks.length, 1);
    assert.deepEqual(purgeAcks[0], {
      p_owner: OWNER,
      p_room_id: ROOM_ID,
      p_generation: 1,
      p_sink_epoch: 1,
    });
    // Batch 1 is the dedicated purge withdrawal batch; Batch 2 is the post-cut ingest batch at epoch = sink_epoch + 1 = 2!
    assert.equal(sinkBatches.length, 2);
    assert.equal(sinkBatches[0].items.length, 1);
    assert.ok(sinkBatches[0].items[0].withdrawal);
    assert.equal(sinkBatches[1].items.length, 1);
    const ingestedEnv = sinkBatches[1].items[0].envelope;
    assert.equal(ingestedEnv.policy.epoch, 2);
    assert.equal(ingestedEnv.object.id, '$y1');
    assert.equal(ingestedEnv.content.text, 'POST-CUT-Y1');
  } finally {
    await new Promise((resolve) => sinkServer.close(resolve));
    await record.cleanup();
  }
});
