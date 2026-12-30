import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { chmod, mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { matrixCollectorOperator } from '../../apps/shell/src/lib/matrix-collector-operator.ts';
import { run } from './memory-collector-once.mjs';

const OWNER = '3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b';
const ISSUER = 'https://mas.test/';
const OWNER_MATRIX = '@owner:matrix.test';
const ROOM_ID = '!room:matrix.test';
const OTHER_MATRIX = '@person:matrix.test';
const DEVICE = 'ATUMCV0123456789ABCDEF';

async function tempRecord() {
  const dir = await mkdtemp(join(tmpdir(), 'memory-collector-integration-'));
  const path = join(dir, 'job.json');
  await writeFile(path, JSON.stringify({ version: 1, owner: OWNER }), { mode: 0o600 });
  await chmod(path, 0o600);
  return { path, cleanup: () => rm(dir, { recursive: true, force: true }) };
}

function serviceFixture({ subject = 'OWNER', issuer = ISSUER } = {}) {
  const calls = [];
  const schema = {
    from(table) {
      return {
        select(columns) {
          return {
            eq(column, value) {
              return {
                async maybeSingle() {
                  calls.push({ table, columns, column, value });
                  if (table === 'principals') return { data: { state: 'active', kind: 'human' }, error: null };
                  if (table === 'principal_identities') return { data: { issuer, subject }, error: null };
                  return { data: null, error: null };
                },
              };
            },
          };
        },
      };
    },
    async rpc(name, args) {
      calls.push({ rpc: name, args });
      if (name === 'chat_view_begin') return { data: {
        action: 'create', operationId: randomUUID(), deviceId: DEVICE, sessionId: null,
      }, error: null };
      if (name === 'chat_view_finish' || name === 'chat_view_abandon') return { data: true, error: null };
      if (name === 'chat_memory_list') return { data: { v: 1, revision: 0, rooms: [], collectorRooms: [] }, error: null };
      if (name === 'matrix_agents_projection') return { data: [], error: null };
      return { data: null, error: { message: 'unexpected_rpc' } };
    },
  };
  return { calls, schema: () => schema };
}

function masFixture() {
  let sessions = 0;
  return {
    async userMatrixId() { return OWNER_MATRIX; },
    async session(action) {
      sessions += 1;
      if (action !== 'create') throw new Error('unexpected_session_action');
      return { data: { id: 'SESSION1', attributes: {
        access_token: 'TESTTOKEN', expires_at: new Date(Date.now() + 3_600_000).toISOString(),
      } } };
    },
    get sessions() { return sessions; },
  };
}

function roomState(at = Date.now() - 2_000) {
  return {
    summary: { 'm.joined_member_count': 2 },
    state: { events: [
      { event_id: '$create', type: 'm.room.create', state_key: '', sender: OWNER_MATRIX,
        origin_server_ts: at, content: { room_version: '11' } },
      { event_id: '$history', type: 'm.room.history_visibility', state_key: '', sender: OWNER_MATRIX,
        origin_server_ts: at + 1, content: { history_visibility: 'joined' } },
      { event_id: '$owner-member', type: 'm.room.member', state_key: OWNER_MATRIX, sender: OWNER_MATRIX,
        origin_server_ts: at + 2, content: { membership: 'join' } },
      { event_id: '$other-member', type: 'm.room.member', state_key: OTHER_MATRIX, sender: OTHER_MATRIX,
        origin_server_ts: at + 3, content: { membership: 'join' } },
    ] },
    timeline: { events: [], prev_batch: 't1' },
    unread_notifications: {},
  };
}

function homeserverFixture() {
  const calls = [];
  const at = Date.now() - 1_000;
  const message = { event_id: '$message', type: 'm.room.message', sender: OWNER_MATRIX,
    origin_server_ts: at, content: { msgtype: 'm.text', body: 'INTEGRATION-CANARY' } };
  return {
    calls,
    fetch: async (input) => {
      const url = new URL(String(input));
      const path = decodeURIComponent(url.pathname);
      calls.push({ path, query: Object.fromEntries(url.searchParams.entries()) });
      if (path === '/_matrix/client/v3/sync') {
        return new Response(JSON.stringify({
          next_batch: 's1', rooms: { join: { [ROOM_ID]: roomState(at) } }, account_data: { events: [] },
        }), { status: 200, headers: { 'content-type': 'application/json' } });
      }
      if (path === `/_matrix/client/v3/rooms/${ROOM_ID}/messages`) {
        if (url.searchParams.get('dir') === 'b') {
          return new Response(JSON.stringify({ chunk: [message], start: 't1', end: null }),
            { status: 200, headers: { 'content-type': 'application/json' } });
        }
        return new Response(JSON.stringify({ chunk: [], end: null }),
          { status: 200, headers: { 'content-type': 'application/json' } });
      }
      return new Response(JSON.stringify({ errcode: 'M_NOT_FOUND' }), { status: 404 });
    },
  };
}

function runtimeFixture({ state = 'on', revision = 1, gate = false } = {}) {
  const checkpoints = new Map();
  let closeCalls = 0;
  let releaseHandle;
  let markHandleStarted;
  const handleStarted = new Promise((resolve) => { markHandleStarted = resolve; });
  const handleGate = new Promise((resolve) => { releaseHandle = resolve; });
  const brain = {
    async readCollectionCheckpoint(source) {
      const row = checkpoints.get(source);
      return row ? { ...row } : null;
    },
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
    async handle(_context, method, payload) {
      if (method !== 'ingest') throw new Error('unexpected_handle_method');
      markHandleStarted();
      if (gate) await handleGate;
      return {
        operationId: payload.operationId,
        source: payload.source,
        object: payload.object,
        state: 'accepted',
        acceptedRevision: payload.object.revision,
      };
    },
  };
  return {
    control: {
      async read(principal) { return principal === OWNER ? { state, revision } : null; },
    },
    pool: {
      async use(principal, work, options = {}) {
        if (principal !== OWNER) throw Object.assign(new Error('memory_not_bound'), { code: 'memory_not_bound' });
        options.signal?.throwIfAborted?.();
        return work(brain, options.signal ?? new AbortController().signal);
      },
    },
    async close() { closeCalls += 1; },
    get closeCalls() { return closeCalls; },
    checkpoints,
    handleStarted,
    releaseHandle: () => releaseHandle(),
  };
}

async function execute({ runtime, service, mas, home, signal } = {}) {
  const record = await tempRecord();
  const lines = [];
  let collectCalls = 0;
  const compose = ({ rpc, mas: authorityMas, homeserverUrl, runtime: authorityRuntime }) => {
    const operator = matrixCollectorOperator({
      rpc, mas: authorityMas, homeserverUrl, runtime: authorityRuntime,
      fetch: home.fetch, now: () => Date.now(),
    });
    return {
      ...operator,
      collectOnce: (...args) => { collectCalls += 1; return operator.collectOnce(...args); },
    };
  };
  const code = await run({
    argv: ['--record', record.path, '--execute'],
    env: {},
    out: (line) => lines.push(line),
    deps: {
      createService: async () => service,
      loadRuntime: async () => runtime,
      matrixConfig: async () => ({ mas, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
      compose,
      ...(signal ? { signal } : {}),
    },
  });
  return { code, lines, collectCalls, record };
}

test('the real operator composition receives the exact canonical owner and runs one bounded pass', async () => {
  const runtime = runtimeFixture();
  const service = serviceFixture();
  const mas = masFixture();
  const home = homeserverFixture();
  const { code, lines, collectCalls, record } = await execute({ runtime, service, mas, home });
  try {
    assert.equal(code, 0);
    assert.equal(collectCalls, 1);
    assert.equal(lines.length, 1);
    assert.match(lines[0], /^COLLECT /u);
    const value = JSON.parse(lines[0].slice('COLLECT '.length));
    assert.equal(value.complete, true);
    assert.equal(value.records, 1);
    assert.equal(value.accepted, 1);
    assert.equal(value.poisoned, 0);
    assert.equal(value.unresolved, 0);
    assert.equal(runtime.closeCalls, 1);
    assert.equal(runtime.checkpoints.size, 1);
    assert.equal(mas.sessions, 1);
    assert.doesNotMatch(lines[0], /3f9a1c7e|mas\.test|OWNER|TESTTOKEN|INTEGRATION-CANARY|!room|SECRET/u);

    const begin = service.calls.find((call) => call.rpc === 'chat_view_begin');
    assert.deepEqual(begin?.args, { p_owner: OWNER, p_issuer: ISSUER, p_subject: 'OWNER' });
    const projection = service.calls.find((call) => call.rpc === 'matrix_agents_projection');
    assert.deepEqual(projection?.args, { p_owner: OWNER });
    assert.ok(home.calls.some((call) => call.path === '/_matrix/client/v3/sync'));
    assert.ok(home.calls.some((call) => call.path.endsWith('/messages') && call.query.dir === 'b'));
  } finally { await record.cleanup(); }
});

test('a changed canonical identity is refused as stale_checkpoint without a new commit', async () => {
  const runtime = runtimeFixture();
  const mas = masFixture();
  const home = homeserverFixture();
  const first = await execute({ runtime, service: serviceFixture(), mas, home });
  try { assert.equal(first.code, 0); } finally { await first.record.cleanup(); }
  const before = runtime.checkpoints.get('matrix-events.v1');
  const second = await execute({ runtime, service: serviceFixture({ subject: 'OWNER2' }), mas, home });
  try {
    assert.equal(second.code, 1);
    assert.deepEqual(second.lines, ['ERROR stale_checkpoint']);
    assert.equal(second.collectCalls, 1);
    assert.equal(runtime.checkpoints.get('matrix-events.v1')?.revision, before?.revision);
    assert.equal(runtime.closeCalls, 2);
  } finally { await second.record.cleanup(); }
});

test('Off and Forgotten control states skip cleanly with exit 0 before any collector, Matrix or MAS work', async () => {
  for (const state of ['off', 'forgotten']) {
    const runtime = runtimeFixture({ state });
    const service = serviceFixture();
    const mas = masFixture();
    const home = homeserverFixture();
    const { code, lines, collectCalls, record } = await execute({ runtime, service, mas, home });
    try {
      assert.equal(code, 0);
      assert.deepEqual(lines, ['SKIP memory_off']);
      assert.equal(collectCalls, 0);
      assert.equal(runtime.closeCalls, 1);
      assert.equal(mas.sessions, 0);
      assert.equal(home.calls.length, 0);
    } finally { await record.cleanup(); }
  }
});

test('daemon forgets MAS sessions across consent changes and retries rejected credentials with the real operator', async () => {
  const record = await tempRecord();
  const service = serviceFixture();
  const controller = new AbortController();
  const mas = masFixture();
  const home = homeserverFixture();
  const lines = [];
  const sessions = [];
  const states = ['on', 'on', 'off', 'forgotten', 'on', 'on', 'on', 'on', 'on', 'on'];
  const revisions = [1, 1, 2, 3, 4, 6, 6, 6, 6, 6];
  let cycle = 0;
  let compositions = 0;
  try {
    const code = await run({
      argv: ['--record', record.path, '--daemon'],
      env: {},
      out: (line) => lines.push(line),
      deps: {
        signal: controller.signal,
        installSignalHandlers: false,
        createService: async () => service,
        loadRuntime: async () => ({
          ...runtimeFixture(),
          control: { async read() { return { state: states[cycle], revision: revisions[cycle] }; } },
        }),
        matrixConfig: async () => ({ mas, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        compose: (deps) => {
          compositions += 1;
          return matrixCollectorOperator({
            ...deps,
            fetch: async (...args) => {
              if (cycle === 6 || cycle === 7) return Response.json({}, { status: cycle === 6 ? 401 : 403 });
              return home.fetch(...args);
            },
          });
        },
        sleep: async () => {
          sessions.push(mas.sessions);
          if (cycle === 8) service.schema = serviceFixture({ subject: 'REBIND' }).schema;
          if (++cycle === states.length) controller.abort();
        },
      },
    });
    assert.equal(code, 0);
    assert.deepEqual(sessions, [1, 1, 1, 1, 2, 3, 4, 5, 6, 6]);
    assert.equal(compositions, 6);
    assert.deepEqual(lines.filter((line) => line.startsWith('ERROR')), [
      'ERROR homeserver_rejected', 'ERROR homeserver_rejected', 'ERROR stale_checkpoint',
    ]);
    assert.doesNotMatch(lines.join('\n'), /TESTTOKEN|INTEGRATION-CANARY|3f9a1c7e|mas\.test/);
  } finally { await record.cleanup(); }
});

test('cancellation stops before the checkpoint commit and closes the runtime', async () => {
  const runtime = runtimeFixture({ gate: true });
  const service = serviceFixture();
  const mas = masFixture();
  const home = homeserverFixture();
  const controller = new AbortController();
  const pending = execute({ runtime, service, mas, home, signal: controller.signal });
  await runtime.handleStarted;
  controller.abort();
  runtime.releaseHandle();
  const { code, lines, collectCalls, record } = await pending;
  try {
    assert.equal(code, 1);
    assert.deepEqual(lines, ['ERROR aborted']);
    assert.equal(collectCalls, 1);
    assert.equal(runtime.closeCalls, 1);
    assert.equal(runtime.checkpoints.size, 0);
  } finally { await record.cleanup(); }
});
