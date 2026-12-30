import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { chmod, mkdir, mkdtemp, readFile, realpath, rm, stat, symlink, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { test } from 'node:test';
import {
  closedCollectResult,
  closedError,
  parseJobRecord,
  readJobRecord,
  recordError,
  resolveOwnerRecord,
} from './memory-collector-record.mjs';
import {
  DAEMON_DEFAULTS,
  accountBrainSinkFromEnv,
  classifyCollectOutcome,
  compose,
  loadRuntime,
  nextDaemonSchedule,
  parseArgs,
  run,
} from './memory-collector-once.mjs';

const OWNER = '3f9a1c7e-5b2d-4e8f-9a1b-2c3d4e5f6a7b';
const ISSUER = 'https://mas.test/';
const ROOT = resolve(import.meta.dirname, '../..');
const CLI = resolve(import.meta.dirname, 'memory-collector-once.mjs');

async function tempRecord({ value = { version: 1, owner: OWNER }, mode = 0o600, name = 'job.json' } = {}) {
  const dir = await mkdtemp(join(tmpdir(), 'memory-collector-once-'));
  const path = join(dir, name);
  await writeFile(path, typeof value === 'string' ? value : JSON.stringify(value), { mode });
  await chmod(path, mode);
  return { dir, path, cleanup: () => rm(dir, { recursive: true, force: true }) };
}

function serviceFixture({ principal = 'active', identity = 'present', issuer = ISSUER, principalError = false, identityError = false } = {}) {
  const calls = [];
  return {
    calls,
    schema(name) {
      assert.equal(name, 'atum');
      return {
        from(table) {
          return {
            select(columns) {
              return {
                eq(column, value) {
                  return {
                    abortSignal(signal) { signal.throwIfAborted(); return this; },
                    async maybeSingle() {
                      calls.push({ table, columns, column, value });
                      if (table === 'principals') {
                        if (principalError) return { data: null, error: { message: 'boom' } };
                        if (principal === 'missing') return { data: null, error: null };
                        if (principal === 'suspended') return { data: { state: 'suspended', kind: 'human' }, error: null };
                        if (principal === 'agent') return { data: { state: 'active', kind: 'agent' }, error: null };
                        return { data: { state: 'active', kind: 'human' }, error: null };
                      }
                      if (table === 'principal_identities') {
                        if (identityError) return { data: null, error: { message: 'boom' } };
                        if (identity === 'missing') return { data: null, error: null };
                        if (identity === 'bad-issuer') return { data: { issuer: '', subject: 'OWNER' }, error: null };
                        if (identity === 'bad-subject') return { data: { issuer, subject: '' }, error: null };
                        return { data: { issuer, subject: 'OWNER' }, error: null };
                      }
                      return { data: null, error: null };
                    },
                  };
                },
              };
            },
          };
        },
      };
    },
  };
}

function runtimeFixture({ state = 'on', revision = 1, binding = 'ok', closeError = false } = {}) {
  let closeCalls = 0;
  return {
    control: {
      async read(principal) { return principal === OWNER ? { state, revision } : null; },
    },
    pool: {
      async use(principal, work, options = {}) {
        if (principal !== OWNER) throw Object.assign(new Error('memory_not_bound'), { code: 'memory_not_bound' });
        if (binding === 'missing') throw Object.assign(new Error('memory_not_bound'), { code: 'memory_not_bound' });
        if (state !== 'on') throw Object.assign(new Error('memory_unavailable'), { code: 'memory_unavailable' });
        return work({}, options.signal ?? new AbortController().signal);
      },
    },
    async close() { closeCalls += 1; if (closeError) throw new Error('close failed'); },
    get closeCalls() { return closeCalls; },
  };
}

function operatorFixture(result = {
  complete: true, cursor: 'SECRET-CURSOR', pages: 1, records: 2, accepted: 2, duplicate: 0,
  superseded: 0, withdrawn: 0, skipped: 0,
  poisoned: [{ roomId: '!secret:matrix.test' }],
  unresolvedAttribution: [{ roomId: '!secret:matrix.test', count: 1, senders: ['0123456789abcdef'] }],
  fence: { active: true, since: 1234 },
}) {
  const calls = [];
  return {
    calls,
    async collectOnce(owner, options) { calls.push({ owner, options }); return result; },
  };
}

async function executeRun({ runtime = runtimeFixture(), operator = operatorFixture(), service = serviceFixture(), env = {}, signal } = {}) {
  const lines = [];
  const result = await run({
    argv: ['--record', awaitRecord.path, '--execute'],
    env,
    out: (line) => lines.push(line),
    deps: {
      createService: async () => service,
      loadRuntime: async () => runtime,
      matrixConfig: async () => ({ mas: {}, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
      compose: async () => operator,
      ...(signal ? { signal } : {}),
    },
  });
  return { result, lines, runtime, operator, service };
}

let awaitRecord;

test('parses only the closed record/execute vocabulary', () => {
  assert.deepEqual(parseArgs(['--record', '/tmp/job.json']), { record: '/tmp/job.json', execute: false });
  assert.deepEqual(parseArgs(['--record', '/tmp/job.json', '--execute']), { record: '/tmp/job.json', execute: true });
  for (const argv of [[], ['--execute'], ['--record'], ['--record', '/tmp/a', '--record', '/tmp/b'],
    ['--record', '/tmp/a', '--execute', '--execute'], ['--record', '/tmp/a', '--other']]) {
    assert.throws(() => parseArgs(argv), (error) => error.code === 'invalid_usage', JSON.stringify(argv));
  }
});

test('reads exactly one version/owner record and refuses everything else', async () => {
  const valid = await tempRecord();
  try {
    assert.deepEqual(await readJobRecord(valid.path), { principal: OWNER });
    await assert.rejects(readJobRecord('relative.json'), (error) => error.code === 'invalid_record_path');
    await assert.rejects(readJobRecord(join(valid.dir, 'missing.json')), (error) => error.code === 'invalid_record_path');

    const link = join(valid.dir, 'link.json');
    await symlink(valid.path, link);
    await assert.rejects(readJobRecord(link), (error) => error.code === 'invalid_record_file');

    const openMode = await tempRecord({ mode: 0o644 });
    try { await assert.rejects(readJobRecord(openMode.path), (error) => error.code === 'invalid_record_file'); }
    finally { await openMode.cleanup(); }

    const tooLarge = await tempRecord({ value: 'x'.repeat(5_000) });
    try { await assert.rejects(readJobRecord(tooLarge.path), (error) => error.code === 'invalid_record_file'); }
    finally { await tooLarge.cleanup(); }

    for (const [value, code] of [
      ['not json', 'invalid_record_json'],
      [{ version: 1 }, 'invalid_record_shape'],
      [{ version: 1, owner: OWNER, extra: true }, 'invalid_record_shape'],
      [{ version: 2, owner: OWNER }, 'invalid_record_shape'],
      [{ version: 1, owner: 'not-a-uuid' }, 'invalid_record_shape'],
      [{ version: 1, owner: OWNER, issuer: ISSUER }, 'invalid_record_shape'],
    ]) {
      const record = await tempRecord({ value });
      try { await assert.rejects(readJobRecord(record.path), (error) => error.code === code, String(value)); }
      finally { await record.cleanup(); }
    }
    assert.deepEqual(parseJobRecord({ version: 1, owner: OWNER }), { principal: OWNER });
  } finally { await valid.cleanup(); }
});

test('resolves the exact canonical owner from the existing service-role rows', async () => {
  const service = serviceFixture();
  assert.deepEqual(await resolveOwnerRecord(service, OWNER), { principal: OWNER, issuer: ISSUER, masUser: 'OWNER' });
  assert.deepEqual(service.calls.map((call) => [call.table, call.column, call.value]), [
    ['principals', 'id', OWNER],
    ['principal_identities', 'principal', OWNER],
  ]);

  for (const fixture of [
    { principal: 'missing' }, { principal: 'suspended' }, { principal: 'agent' },
    { principalError: true }, { identity: 'missing' }, { identity: 'bad-issuer' },
    { identity: 'bad-subject' }, { identityError: true },
  ]) {
    assert.equal(await resolveOwnerRecord(serviceFixture(fixture), OWNER), null, JSON.stringify(fixture));
  }
  const untouched = serviceFixture();
  assert.equal(await resolveOwnerRecord(untouched, 'not-a-uuid'), null);
  assert.deepEqual(untouched.calls, []);
});

test('closed collect output keeps counts only and never the cursor or ids', () => {
  const closed = closedCollectResult({
    complete: false, cursor: 'SECRET-CURSOR', pages: 1, records: 2, accepted: 1, duplicate: 1,
    superseded: 0, withdrawn: 0, skipped: 0,
    poisoned: [{ roomId: '!secret:matrix.test' }],
    unresolvedAttribution: [{ roomId: '!secret:matrix.test', count: 1, senders: ['0123456789abcdef'] }],
    fence: { active: true, since: 1234 },
  });
  assert.deepEqual(closed, {
    complete: false, pages: 1, records: 2, accepted: 1, duplicate: 1, superseded: 0,
    withdrawn: 0, skipped: 0, poisoned: 1, unresolved: 1, fence: { active: true, since: 1234 },
  });
  const text = JSON.stringify(closed);
  assert.doesNotMatch(text, /SECRET-CURSOR|secret:matrix|0123456789abcdef|owner|issuer|masUser/iu);
  assert.throws(() => closedCollectResult(null), (error) => error.code === 'invalid_result');
});

test('maps unknown collection failures to a closed category', () => {
  assert.equal(closedError({ code: 'stale_checkpoint' }), 'stale_checkpoint');
  assert.equal(closedError({ code: 'aborted' }), 'aborted');
  assert.equal(closedError(new Error('boom')), 'memory_unavailable');
  assert.equal(closedError({ code: 'something_new' }), 'memory_unavailable');
});

test('the default invocation is a side-effect-free plan', async () => {
  const record = await tempRecord();
  awaitRecord = record;
  let touched = 0;
  const lines = [];
  try {
    const code = await run({
      argv: ['--record', record.path], env: {}, out: (line) => lines.push(line),
      deps: {
        createService: () => { touched += 1; throw new Error('service'); },
        loadRuntime: () => { touched += 1; throw new Error('runtime'); },
        matrixConfig: () => { touched += 1; throw new Error('config'); },
        compose: () => { touched += 1; throw new Error('compose'); },
      },
    });
    assert.equal(code, 0);
    assert.equal(touched, 0);
    assert.deepEqual(lines, ['PLAN record_valid=true execute=false']);
    assert.doesNotMatch(lines[0], new RegExp(OWNER, 'u'));
    assert.doesNotMatch(lines[0], /job\.json/u);
  } finally { await record.cleanup(); }
});

test('execute passes the exact canonical owner to one collector call and closes the runtime', async () => {
  const record = await tempRecord();
  awaitRecord = record;
  try {
    const { result, lines, runtime, operator } = await executeRun();
    assert.equal(result, 0);
    assert.equal(operator.calls.length, 1);
    assert.deepEqual(operator.calls[0].owner, { principal: OWNER, issuer: ISSUER, masUser: 'OWNER' });
    assert.equal(runtime.closeCalls, 1);
    assert.equal(lines.length, 1);
    assert.match(lines[0], /^COLLECT /u);
    const value = JSON.parse(lines[0].slice('COLLECT '.length));
    assert.equal(value.complete, true);
    assert.equal(value.poisoned, 1);
    assert.equal(value.unresolved, 1);
    assert.doesNotMatch(lines[0], /SECRET-CURSOR|secret:matrix|0123456789abcdef|3f9a1c7e|mas\.test|OWNER/u);
  } finally { await record.cleanup(); }
});

test('Off and Forget skip cleanly with exit 0 before any collector or pool call', async () => {
  for (const state of ['off', 'forgotten']) {
    const record = await tempRecord();
    awaitRecord = record;
    let poolUseCalls = 0;
    const baseRuntime = runtimeFixture({ state });
    const runtime = {
      ...baseRuntime,
      pool: {
        async use(...args) {
          poolUseCalls += 1;
          return baseRuntime.pool.use(...args);
        },
      },
    };
    try {
      const { result, lines, operator } = await executeRun({ runtime });
      assert.equal(result, 0);
      assert.deepEqual(lines, ['SKIP memory_off']);
      assert.equal(poolUseCalls, 0);
      assert.equal(operator.calls.length, 0);
      assert.equal(baseRuntime.closeCalls, 1);
    } finally { await record.cleanup(); }
  }
});

test('a missing configured account is refused before the collector', async () => {
  const record = await tempRecord();
  awaitRecord = record;
  try {
    const { result, lines, runtime, operator } = await executeRun({ runtime: runtimeFixture({ binding: 'missing' }) });
    assert.equal(result, 1);
    assert.deepEqual(lines, ['ERROR owner_not_bound']);
    assert.equal(operator.calls.length, 0);
    assert.equal(runtime.closeCalls, 1);
  } finally { await record.cleanup(); }
});

test('an owner issuer that is not the configured MAS issuer is refused before the collector', async () => {
  const record = await tempRecord();
  awaitRecord = record;
  try {
    const { result, lines, runtime, operator } = await executeRun({
      service: serviceFixture({ issuer: 'https://other-mas.test/' }),
    });
    assert.equal(result, 1);
    assert.deepEqual(lines, ['ERROR owner_record_unavailable']);
    assert.equal(operator.calls.length, 0);
    assert.equal(runtime.closeCalls, 1);
  } finally { await record.cleanup(); }
});

test('collector cancellation and unknown errors stay closed and still close the runtime', async () => {
  for (const [error, expected] of [
    [{ code: 'aborted' }, 'aborted'],
    [new Error('boom'), 'memory_unavailable'],
  ]) {
    const record = await tempRecord();
    awaitRecord = record;
    const operator = { calls: 0, async collectOnce() { this.calls += 1; throw error; } };
    try {
      const { result, lines, runtime } = await executeRun({ operator });
      assert.equal(result, 1);
      assert.deepEqual(lines, [`ERROR ${expected}`]);
      assert.equal(operator.calls, 1);
      assert.equal(runtime.closeCalls, 1);
    } finally { await record.cleanup(); }
  }
});

test('a runtime close failure is surfaced as a closed error', async () => {
  const record = await tempRecord();
  awaitRecord = record;
  try {
    const { result, lines, runtime } = await executeRun({ runtime: runtimeFixture({ closeError: true }) });
    assert.equal(result, 1);
    assert.match(lines[0], /^COLLECT /u);
    assert.equal(lines.at(-1), 'ERROR close_failed');
    assert.equal(runtime.closeCalls, 1);
  } finally { await record.cleanup(); }
});

test('the actual CLI imports and runs the plan path without environment or network', async () => {
  const record = await tempRecord();
  try {
    const child = spawnSync(process.execPath, [
      '--experimental-strip-types', '--no-warnings', CLI, '--record', record.path,
    ], {
      cwd: ROOT,
      env: { PATH: process.env.PATH ?? '', HOME: process.env.HOME ?? '' },
      encoding: 'utf8',
      timeout: 15_000,
    });
    assert.equal(child.status, 0, child.stderr);
    assert.equal(child.stdout.trim(), 'PLAN record_valid=true execute=false');
    assert.doesNotMatch(`${child.stdout}\n${child.stderr}`, new RegExp(OWNER, 'u'));
    assert.doesNotMatch(`${child.stdout}\n${child.stderr}`, /job\.json/u);
  } finally { await record.cleanup(); }
});

test('the actual CLI refuses a malformed job record without printing it', async () => {
  const record = await tempRecord({ value: { version: 1, owner: OWNER, issuer: ISSUER } });
  try {
    const child = spawnSync(process.execPath, [
      '--experimental-strip-types', '--no-warnings', CLI, '--record', record.path,
    ], {
      cwd: ROOT,
      env: { PATH: process.env.PATH ?? '', HOME: process.env.HOME ?? '' },
      encoding: 'utf8',
      timeout: 15_000,
    });
    assert.equal(child.status, 1);
    assert.equal(child.stdout.trim(), 'ERROR invalid_record_shape');
    assert.doesNotMatch(`${child.stdout}\n${child.stderr}`, new RegExp(OWNER, 'u'));
    assert.doesNotMatch(`${child.stdout}\n${child.stderr}`, /issuer|mas\.test/iu);
  } finally { await record.cleanup(); }
});

test('recordError keeps a closed code and no message payload', () => {
  const error = recordError('invalid_usage');
  assert.equal(error.code, 'invalid_usage');
  assert.equal(error.message, 'invalid_usage');
});

test('Sol R2 P1 #5: shipped one-shot collector wires accountBrainSinkFromEnv (default-off, fail-closed on partial/wrong-owner, delivers owner-bound batch before checkpoint commit)', async () => {
  const ownerObj = { principal: OWNER, issuer: ISSUER, masUser: 'OWNER' };
  assert.equal(await accountBrainSinkFromEnv({}, ownerObj), null, 'unconfigured env must stay default-off');
  await assert.rejects(
    accountBrainSinkFromEnv({ ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:41234' }, ownerObj),
    err => err.code === 'not_configured',
  );
  await assert.rejects(
    accountBrainSinkFromEnv({
      ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:41234',
      ATUM_MATRIX_BRAIN_INGEST_TOKEN: 'tok',
      ATUM_MATRIX_BRAIN_INGEST_OWNER: '00000000-0000-4000-8000-000000000099',
    }, ownerObj),
    err => err.code === 'owner_not_bound',
  );

  // Full real `compose` + `run --execute` test using real MatrixCollectorOperator -> createAccountBrainMatrixSink!
  const { TestBrain, TestBrainPool, ProviderError } = await import('../../apps/shell/src/lib/__tests__/brain-test-harness.mjs');

  const checkpoints = new Map();
  const journalData = [];
  const journal = {
    async open() { return structuredClone(journalData); },
    assertAvailable() {},
    async records() { return structuredClone(journalData); },
    async append(recs) { journalData.push(...structuredClone(recs)); },
    async close() {},
    async readCollectionCheckpoint(src) { const r = checkpoints.get(src); return r ? { ...r } : null; },
    async compareAndSetCollectionCheckpoint(change) {
      const r = checkpoints.get(change.source);
      if (change.expectedRevision === null) {
        if (r) return null;
        const next = { cursor: change.nextCursor, revision: 1 };
        checkpoints.set(change.source, next);
        return next;
      }
      if (!r || r.cursor !== change.expectedCursor || r.revision !== change.expectedRevision) return null;
      const next = { cursor: change.nextCursor, revision: r.revision + 1 };
      checkpoints.set(change.source, next);
      return next;
    },
  };
  const pages = new Map();
  const engine = {
    async start() {},
    async stop() {},
    cancel() {},
    async call(method, args) {
      if (method === 'get_page') { if (!pages.has(args.slug)) throw new ProviderError('not_found'); return { compiled_truth: pages.get(args.slug) }; }
      if (method === 'put_page') { pages.set(args.slug, args.content); return {}; }
      if (method === 'delete_page') { pages.delete(args.slug); return {}; }
      if (method === 'purge_deleted_pages') return {};
      if (method === 'search') return [...pages].map(([slug, chunk_text]) => ({ slug, chunk_text }));
      throw new Error(`unexpected ${method}`);
    },
  };
  const control = {
    async read(principal) { return principal === OWNER ? { state: 'on', revision: 1 } : null; },
    subscribe() { return () => {}; },
  };
  const pool = new TestBrainPool({
    control,
    createAccount: async () => ({ brain: new TestBrain({ principal: OWNER, journal, engine }), engine }),
    forgetAccount: async () => ({ status: 'partial' }),
    maxAccounts: 1,
  });

  const delivered = [];
  let ingestStatus = 403;
  const fakeFetch = async (input, init) => {
    const url = String(input);
    if (url.endsWith('/_internal/matrix/ingest')) {
      const headers = new Headers(init?.headers);
      const body = JSON.parse(String(init?.body ?? '{}'));
      delivered.push({ url, auth: headers.get('authorization'), body });
      if (ingestStatus !== 200) {
        return new Response(JSON.stringify({ ok: false, error: 'memory_off' }), { status: ingestStatus });
      }
      return new Response(
        JSON.stringify({
          ok: true,
          owner: body.owner,
          sourceId: 'matrix',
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
    }
    const parsed = new URL(url);
    if (parsed.pathname === '/_matrix/client/v3/sync') {
      return new Response(JSON.stringify({
        next_batch: 's1',
        account_data: { events: [] },
        rooms: {
          join: {
            '!once-room:matrix.test': {
              summary: { 'm.joined_member_count': 2 },
              state: {
                events: [
                  { event_id: '$st1', type: 'm.room.create', state_key: '', sender: '@owner:matrix.test', origin_server_ts: 1_795_000_000_000, content: { room_version: '11' } },
                  { event_id: '$st2', type: 'm.room.member', state_key: '@owner:matrix.test', sender: '@owner:matrix.test', origin_server_ts: 1_795_000_000_000, content: { membership: 'join' } },
                  { event_id: '$st3', type: 'm.room.member', state_key: '@peer:matrix.test', sender: '@peer:matrix.test', origin_server_ts: 1_795_000_000_000, content: { membership: 'join' } },
                ],
              },
              timeline: { events: [], prev_batch: 't1' },
            },
          },
          leave: {},
        },
      }), { status: 200 });
    }
    if (parsed.pathname.endsWith('/messages')) {
      const dir = parsed.searchParams.get('dir');
      if (dir === 'b') {
        return new Response(JSON.stringify({
          start: 't1',
          end: null,
          chunk: [{
            event_id: '$evt-once-1',
            type: 'm.room.message',
            sender: '@peer:matrix.test',
            origin_server_ts: 1_795_000_000_100,
            content: { msgtype: 'm.text', body: 'ONCE-RUNNER-SINK-CANARY' },
          }],
        }), { status: 200 });
      }
      return new Response(JSON.stringify({ start: 't1', end: 't1', chunk: [] }), { status: 200 });
    }
    return new Response(JSON.stringify({ errcode: 'M_NOT_FOUND' }), { status: 404 });
  };

  const rpc = async (name) => {
    if (name === 'chat_view_begin') return { action: 'create', operationId: '10000000-0000-4000-8000-000000000001', deviceId: 'ATUMCV0123456789ABCDEF', sessionId: null };
    if (name === 'chat_view_finish' || name === 'chat_view_abandon') return true;
    if (name === 'chat_memory_list') return { v: 1, revision: 0, rooms: [], collectorRooms: [] };
    if (name === 'matrix_agents_projection') return [];
    throw new Error(`unexpected rpc ${name}`);
  };
  const mas = {
    session: async (action) => action === 'revoke' ? null : ({ data: { id: 'MS1', attributes: { access_token: 'tok-mas', expires_at: new Date(Date.now() + 3_600_000).toISOString() } } }),
    userMatrixId: async () => '@owner:matrix.test',
  };

  const record = await tempRecord();
  const sinkEnv = {
    ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:41234',
    ATUM_MATRIX_BRAIN_INGEST_TOKEN: 'once-sink-token',
    ATUM_MATRIX_BRAIN_INGEST_OWNER: OWNER,
  };
  try {
    // 1) Ingest endpoint refuses 403 memory_off -> runner exits 1 with ERROR memory_off and ZERO checkpoint advance!
    const failLines = [];
    const failCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: sinkEnv,
      out: line => failLines.push(line),
      deps: {
        createService: async () => serviceFixture(),
        loadRuntime: async () => ({ control, pool, close: async () => {} }),
        matrixConfig: async () => ({ mas, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        rpc: () => rpc,
        fetch: fakeFetch,
        compose,
      },
    });
    assert.equal(failCode, 1);
    assert.deepEqual(failLines, ['ERROR memory_off']);
    assert.equal(checkpoints.size, 0, 'checkpoint must NEVER advance when account brain ingest fails');

    // 2) Ingest endpoint returns 200 -> runner delivers owner-bound batch BEFORE checkpoint commit and exits 0!
    ingestStatus = 200;
    const okLines = [];
    const okCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: sinkEnv,
      out: line => okLines.push(line),
      deps: {
        createService: async () => serviceFixture(),
        loadRuntime: async () => ({ control, pool, close: async () => {} }),
        matrixConfig: async () => ({ mas, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        rpc: () => rpc,
        fetch: fakeFetch,
        compose,
      },
    });
    assert.equal(okCode, 0);
    assert.match(okLines[0], /^COLLECT /u);
    assert.ok(checkpoints.size > 0);
    const last = delivered[delivered.length - 1];
    assert.equal(last.url, 'http://127.0.0.1:41234/_internal/matrix/ingest');
    assert.equal(last.auth, 'Bearer once-sink-token');
    assert.equal(last.body.owner, OWNER);
    assert.equal(last.body.accountId, OWNER);
    assert.equal(last.body.principalId, OWNER);
    assert.ok(last.body.items.some(item => item.envelope?.content?.text === 'ONCE-RUNNER-SINK-CANARY'));
  } finally {
    await pool.close();
    await record.cleanup();
  }
});

test('Sol R1 P1: default runtime loader (no injected deps.loadRuntime) delivers to live Drive Brain CLI sink and persists checkpoints', async () => {
  const received = [];
  let mode = 'memory_off';

  const workDir = await realpath(await mkdtemp(join(tmpdir(), 'memory-collector-default-runtime-')));
  const stateDir = join(workDir, 'state');
  await mkdir(stateDir, { mode: 0o700 });
  await chmod(stateDir, 0o700);
  const brainConfigPath = join(workDir, 'brain.json');
  await writeFile(brainConfigPath, JSON.stringify({ matrix: { owner: OWNER, enabled: true } }), { mode: 0o600 });
  const fakeCliPath = join(workDir, 'fake-drive-brain-cli.mjs');
  const record = await tempRecord();

  const execFileImpl = async (_nodePath, args) => {
    const command = args[1];
    if (command === 'matrix-control') {
      received.push({ command: 'matrix-control', args: args.slice(1) });
      if (mode === 'memory_off') {
        return {
          stdout: JSON.stringify({
            event: 'drive_brain_matrix_control',
            action: 'status',
            owner: OWNER,
            state: 'off',
            revision: 3,
          }),
          stderr: '',
        };
      }
      if (mode === 'account_mismatch') {
        return {
          stdout: JSON.stringify({
            event: 'drive_brain_matrix_control',
            action: 'status',
            owner: '00000000-0000-4000-8000-000000000099',
            state: 'on',
            revision: 3,
          }),
          stderr: '',
        };
      }
      return {
        stdout: JSON.stringify({
          event: 'drive_brain_matrix_control',
          action: 'status',
          owner: OWNER,
          state: 'on',
          revision: 3,
        }),
        stderr: '',
      };
    }
    if (command === 'matrix-ingest') {
      const batchFileIdx = args.indexOf('--batch-file');
      const body = JSON.parse(await readFile(args[batchFileIdx + 1], 'utf8'));
      received.push({ command: 'matrix-ingest', body });
      if (mode === 'memory_off') {
        throw Object.assign(new Error('memory_off'), { stderr: JSON.stringify({ code: 'memory_off' }) });
      }
      return {
        stdout: JSON.stringify({
          event: 'drive_brain_matrix_synced',
          owner: body.owner,
          sourceId: 'matrix',
          revision: 3,
        }),
        stderr: '',
      };
    }
    throw new Error(`unexpected cli command ${command}`);
  };

  const matrixCalls = [];
  let roomLeft = false;
  const routedFetch = async (input) => {
    const parsed = new URL(String(input));
    matrixCalls.push({ path: parsed.pathname, dir: parsed.searchParams.get('dir') });
    if (parsed.pathname === '/_matrix/client/v3/sync') {
      const roomPayload = {
        summary: { 'm.joined_member_count': 2 },
        state: {
          events: [
            { event_id: '$dl1', type: 'm.room.create', state_key: '', sender: '@owner:matrix.test', origin_server_ts: 1_795_000_000_000, content: { room_version: '11' } },
            { event_id: '$dl2', type: 'm.room.member', state_key: '@owner:matrix.test', sender: '@owner:matrix.test', origin_server_ts: 1_795_000_000_000, content: { membership: roomLeft ? 'leave' : 'join' } },
            { event_id: '$dl3', type: 'm.room.member', state_key: '@peer:matrix.test', sender: '@peer:matrix.test', origin_server_ts: 1_795_000_000_000, content: { membership: 'join' } },
          ],
        },
        timeline: { events: [], prev_batch: 't-dl-1' },
      };
      return new Response(JSON.stringify({
        next_batch: roomLeft ? 's-default-2' : 's-default-1',
        account_data: { events: [] },
        rooms: roomLeft
          ? { join: {}, leave: { '!default-loader-room:matrix.test': roomPayload } }
          : { join: { '!default-loader-room:matrix.test': roomPayload }, leave: {} },
      }), { status: 200, headers: { 'content-type': 'application/json' } });
    }
    if (parsed.pathname.endsWith('/messages')) {
      if (parsed.searchParams.get('dir') === 'b') {
        return new Response(JSON.stringify({
          start: 't-dl-1',
          end: null,
          chunk: [{
            event_id: '$evt-default-loader-1',
            type: 'm.room.message',
            sender: '@peer:matrix.test',
            origin_server_ts: 1_795_000_000_200,
            content: { msgtype: 'm.text', body: 'DEFAULT-LOADER-DRIVE-BRAIN-CANARY' },
          }],
        }), { status: 200, headers: { 'content-type': 'application/json' } });
      }
      return new Response(JSON.stringify({ start: 't-dl-1', end: 't-dl-1', chunk: [] }), { status: 200, headers: { 'content-type': 'application/json' } });
    }
    return new Response(JSON.stringify({ errcode: 'M_NOT_FOUND' }), { status: 404 });
  };

  const rpc = async (name) => {
    if (name === 'chat_view_begin') return { action: 'create', operationId: '20000000-0000-4000-8000-000000000001', deviceId: 'ATUMCV0123456789ABCDEF', sessionId: null };
    if (name === 'chat_view_finish' || name === 'chat_view_abandon') return true;
    if (name === 'chat_memory_list') return { v: 1, revision: 0, rooms: [], collectorRooms: [] };
    if (name === 'matrix_agents_projection') return [];
    throw new Error(`unexpected rpc ${name}`);
  };
  const mas = {
    session: async (action) => action === 'revoke' ? null : ({ data: { id: 'MSDL1', attributes: { access_token: 'tok-mas', expires_at: new Date(Date.now() + 3_600_000).toISOString() } } }),
    userMatrixId: async () => '@owner:matrix.test',
  };

  const sinkEnv = {
    ATUM_MATRIX_BRAIN_CONFIG: brainConfigPath,
    ATUM_MATRIX_BRAIN_CLI: fakeCliPath,
    ATUM_MATRIX_BRAIN_INGEST_OWNER: OWNER,
    ATUM_MATRIX_COLLECTOR_STATE_DIR: stateDir,
  };

  // NOTE: Intentionally NO `deps.loadRuntime` and NO `deps.compose` — exercises the runner's default loader!
  const defaultDeps = {
    createService: async () => serviceFixture(),
    matrixConfig: async () => ({ mas, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
    rpc: () => rpc,
    fetch: routedFetch,
    execFile: execFileImpl,
  };

  try {
    // 1) Drive Brain reports 0259 off -> exits cleanly (0) with SKIP memory_off before any Matrix call.
    const offLines = [];
    const offCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: sinkEnv,
      out: (line) => offLines.push(line),
      deps: defaultDeps,
    });
    assert.equal(offCode, 0);
    assert.deepEqual(offLines, ['SKIP memory_off']);
    assert.equal(matrixCalls.length, 0);

    // 2) Drive Brain reports wrong owner -> fails closed before any Matrix call.
    mode = 'account_mismatch';
    const mismatchLines = [];
    const mismatchCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: sinkEnv,
      out: (line) => mismatchLines.push(line),
      deps: defaultDeps,
    });
    assert.equal(mismatchCode, 1);
    assert.deepEqual(mismatchLines, ['ERROR memory_unavailable']);
    assert.equal(matrixCalls.length, 0);

    // 3) Drive Brain 0259 is on -> default runtime loader reaches Drive Brain CLI sink, delivers batch, persists 0600 checkpoint.
    mode = 'on';
    const okLines = [];
    const okCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: sinkEnv,
      out: (line) => okLines.push(line),
      deps: defaultDeps,
    });
    assert.equal(okCode, 0, okLines.join('\n'));
    assert.equal(okLines.length, 1);
    assert.match(okLines[0], /^COLLECT /u);
    const summary = JSON.parse(okLines[0].slice('COLLECT '.length));
    assert.equal(summary.complete, true);
    assert.equal(summary.accepted, 1);

    const nonEmptyBatches = received.filter((req) => req.command === 'matrix-ingest' && Array.isArray(req.body?.items) && req.body.items.length > 0);
    assert.equal(nonEmptyBatches.length, 1);
    assert.equal(nonEmptyBatches[0].body.owner, OWNER);
    assert.equal(nonEmptyBatches[0].body.accountId, OWNER);
    assert.equal(nonEmptyBatches[0].body.principalId, OWNER);
    assert.equal(nonEmptyBatches[0].body.expectedRevision, 3);
    assert.ok(nonEmptyBatches[0].body.items.some((item) => item.envelope?.content?.text === 'DEFAULT-LOADER-DRIVE-BRAIN-CANARY'));
    assert.equal(
      received.filter((req) => req.command === 'matrix-ingest' && Array.isArray(req.body?.items) && req.body.items.length === 0).length,
      0,
    );

    const checkpointPath = join(stateDir, `${OWNER}.collector-state.json`);
    const st = await stat(checkpointPath);
    assert.equal(st.mode & 0o077, 0);
    const persisted = JSON.parse(await readFile(checkpointPath, 'utf8'));
    assert.equal(persisted.principal, OWNER);
    assert.ok(persisted.checkpoints['matrix-events.v1']?.revision >= 1);

    // 4) Second run resumes from the persisted checkpoint (no backfill dir='b' repeat).
    const beforeBackfills = matrixCalls.filter((call) => call.dir === 'b').length;
    const secondLines = [];
    const secondCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: sinkEnv,
      out: (line) => secondLines.push(line),
      deps: defaultDeps,
    });
    assert.equal(secondCode, 0, secondLines.join('\n'));
    assert.equal(matrixCalls.filter((call) => call.dir === 'b').length, beforeBackfills);

    // 5) Sol R2 P1 #1: Owner leaves the room -> third run reads durable checkpoint and emits withdrawal to Drive Brain CLI sink!
    roomLeft = true;
    const leaveLines = [];
    const leaveCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: sinkEnv,
      out: (line) => leaveLines.push(line),
      deps: defaultDeps,
    });
    assert.equal(leaveCode, 0, leaveLines.join('\n'));
    const withdrawalBatches = received.filter(
      (req) => req.command === 'matrix-ingest'
        && Array.isArray(req.body?.items)
        && req.body.items.some((item) => item.withdrawal?.scope?.source?.id === '!default-loader-room:matrix.test' && item.withdrawal?.reason === 'left_room'),
    );
    assert.equal(withdrawalBatches.length, 1, 'leaving a previously indexed room must emit a durable withdrawal');
    assert.equal(withdrawalBatches[0].body.expectedRevision, 3);
  } finally {
    await rm(workDir, { recursive: true, force: true });
    await record.cleanup();
  }
});

test('Sol R1 P1: default runtime loader fails closed when genuinely unconfigured or misconfigured', async () => {
  const record = await tempRecord();
  const workDir = await realpath(await mkdtemp(join(tmpdir(), 'memory-collector-unconfigured-')));
  const openDir = join(workDir, 'open-state');
  await mkdir(openDir, { mode: 0o755 });
  await chmod(openDir, 0o755);
  const privateDir = join(workDir, 'private-state');
  await mkdir(privateDir, { mode: 0o700 });
  await chmod(privateDir, 0o700);
  const pgRoot = join(workDir, 'pg-root');
  await mkdir(pgRoot, { mode: 0o700 });
  await chmod(pgRoot, 0o700);
  const validPgCfg = join(workDir, 'pg-only.json');
  await writeFile(validPgCfg, JSON.stringify({
    version: 1,
    root: pgRoot,
    controlDatabaseUrl: 'postgres://atum:pass@127.0.0.1:55322/control',
    accounts: { [OWNER]: { databaseUrl: 'postgres://atum:pass@127.0.0.1:55322/acct' } },
  }), { mode: 0o600 });
  await chmod(validPgCfg, 0o600);

  const defaultDeps = {
    createService: async () => serviceFixture(),
    matrixConfig: async () => ({ mas: {}, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
  };

  try {
    // 1) Completely unconfigured -> ERROR not_configured.
    const emptyLines = [];
    assert.equal(await run({ argv: ['--record', record.path, '--execute'], env: {}, out: (line) => emptyLines.push(line), deps: defaultDeps }), 1);
    assert.deepEqual(emptyLines, ['ERROR not_configured']);

    // 2) Partial Drive Brain sink config (URL without token) -> ERROR not_configured.
    const partialLines = [];
    assert.equal(await run({
      argv: ['--record', record.path, '--execute'],
      env: { ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:41234' },
      out: (line) => partialLines.push(line),
      deps: defaultDeps,
    }), 1);
    assert.deepEqual(partialLines, ['ERROR not_configured']);

    // 2b) Sol R2 P1 #1: HTTP sink WITHOUT durable checkpoint store (no ATUM_MATRIX_COLLECTOR_STATE_DIR) -> ERROR not_configured!
    let noStateFetchCalls = 0;
    const noStateDirLines = [];
    assert.equal(await run({
      argv: ['--record', record.path, '--execute'],
      env: {
        ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:41234',
        ATUM_MATRIX_BRAIN_INGEST_TOKEN: 'tok',
        ATUM_MATRIX_BRAIN_INGEST_OWNER: OWNER,
      },
      out: (line) => noStateDirLines.push(line),
      deps: { ...defaultDeps, fetch: async () => { noStateFetchCalls += 1; throw new Error('unexpected_fetch'); } },
    }), 1);
    assert.deepEqual(noStateDirLines, ['ERROR not_configured']);
    assert.equal(noStateFetchCalls, 0);

    // 2c) Sol R2 P1 #2: Postgres-only config WITHOUT Drive Brain HTTP sink -> ERROR not_configured with ZERO checkpoint advance!
    const pgOnlyLines = [];
    assert.equal(await run({
      argv: ['--record', record.path, '--execute'],
      env: { ATUM_MANAGED_BRAIN_CONFIG: validPgCfg },
      out: (line) => pgOnlyLines.push(line),
      deps: defaultDeps,
    }), 1);
    assert.deepEqual(pgOnlyLines, ['ERROR not_configured']);

    // 2d) Sol R2 P1 #2 defense-in-depth: even with an injected Postgres runtime, default compose refuses --execute without a sink!
    let injectedCheckpoints = 0;
    const injectedPgRuntime = {
      control: { async read() { return { state: 'on', revision: 1 }; } },
      pool: {
        async use(_owner, work) {
          return work({
            async readCollectionCheckpoint() { return null; },
            async compareAndSetCollectionCheckpoint() { injectedCheckpoints += 1; return { cursor: 'c', revision: 1 }; },
            async fenceNotice() { return { active: true, since: 1 }; },
            async handle() { throw new Error('must_not_ingest_without_sink'); },
          }, new AbortController().signal);
        },
      },
      async close() {},
    };
    const pgNoSinkLines = [];
    assert.equal(await run({
      argv: ['--record', record.path, '--execute'],
      env: { ATUM_MANAGED_BRAIN_CONFIG: validPgCfg },
      out: (line) => pgNoSinkLines.push(line),
      deps: {
        ...defaultDeps,
        loadRuntime: async () => injectedPgRuntime,
        rpc: () => async () => { throw new Error('must_not_call_rpc'); },
      },
    }), 1);
    assert.deepEqual(pgNoSinkLines, ['ERROR not_configured']);
    assert.equal(injectedCheckpoints, 0);

    // 3) World-readable state dir -> ERROR not_configured.
    const openDirLines = [];
    assert.equal(await run({
      argv: ['--record', record.path, '--execute'],
      env: {
        ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:41234',
        ATUM_MATRIX_BRAIN_INGEST_TOKEN: 'tok',
        ATUM_MATRIX_COLLECTOR_STATE_DIR: openDir,
      },
      out: (line) => openDirLines.push(line),
      deps: defaultDeps,
    }), 1);
    assert.deepEqual(openDirLines, ['ERROR not_configured']);

    // 4) Wrong brain config owner -> ERROR owner_not_bound without hitting network.
    const wrongOwnerBrainCfg = join(workDir, 'wrong-owner-brain.json');
    await writeFile(wrongOwnerBrainCfg, JSON.stringify({
      matrix: { owner: '00000000-0000-4000-8000-000000000099', enabled: true },
    }), { mode: 0o600 });
    let fetchCalled = 0;
    const wrongOwnerLines = [];
    assert.equal(await run({
      argv: ['--record', record.path, '--execute'],
      env: {
        ATUM_MATRIX_BRAIN_CONFIG: wrongOwnerBrainCfg,
        ATUM_MATRIX_COLLECTOR_STATE_DIR: privateDir,
      },
      out: (line) => wrongOwnerLines.push(line),
      deps: { ...defaultDeps, fetch: async () => { fetchCalled += 1; throw new Error('unexpected_fetch'); } },
    }), 1);
    assert.deepEqual(wrongOwnerLines, ['ERROR owner_not_bound']);
    assert.equal(fetchCalled, 0);

    // 5) Explicit invalid ATUM_MANAGED_BRAIN_CONFIG fails closed (never silently falls back to HTTP sink).
    const badCfgLines = [];
    assert.equal(await run({
      argv: ['--record', record.path, '--execute'],
      env: {
        ATUM_MANAGED_BRAIN_CONFIG: 'relative/config.json',
        ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:41234',
        ATUM_MATRIX_BRAIN_INGEST_TOKEN: 'tok',
      },
      out: (line) => badCfgLines.push(line),
      deps: defaultDeps,
    }), 1);
    assert.deepEqual(badCfgLines, ['ERROR not_configured']);
  } finally {
    await rm(workDir, { recursive: true, force: true });
    await record.cleanup();
  }
});

test('Wave 1B CLI matrix-ingest end-to-end: Off->On revision bump (3 -> 5) rejects batch AT THE SINK with zero accepted events, refuses checkpoint commit, and delivers via cli.mjs matrix-ingest --batch-file', async () => {
  const { MatrixMemoryControl } = await import('../../packages/drive-brain/src/control.mjs');
  const { MatrixBrainIndexer } = await import('../../packages/drive-brain/src/matrix-index.mjs');
  const { CollectorBrain, FileCollectorJournal } = await import('../../packages/drive-brain/src/collector-runtime.mjs');

  const workDir = await realpath(await mkdtemp(join(tmpdir(), 'memory-collector-rev-bump-')));
  const controlStateDir = join(workDir, 'control-state');
  const stageDir = join(workDir, 'stage');
  const collectorStateDir = join(workDir, 'collector-state');
  await mkdir(controlStateDir, { mode: 0o700 });
  await mkdir(stageDir, { mode: 0o700 });
  await mkdir(collectorStateDir, { mode: 0o700 });
  await chmod(collectorStateDir, 0o700);
  const serviceConfigPath = join(workDir, 'drive-brain.config.json');
  await writeFile(serviceConfigPath, JSON.stringify({ matrix: { owner: OWNER } }), { mode: 0o600 });
  const record = await tempRecord();

  let currentControl = { state: 'on', revision: 3 };
  const controlPort = {
    async read(principal) { return principal === OWNER ? { owner: OWNER, ...currentControl } : null; },
  };
  const bumpControl = (next) => {
    currentControl = { ...next };
  };

  const control = new MatrixMemoryControl({
    owner: OWNER,
    stateDir: controlStateDir,
    control: controlPort,
  });
  await control.open();

  let nativeImportCalls = 0;
  const gbrain = {
    async ensureMatrixStageOwnership() {},
    async importStagedMatrixSource() {
      nativeImportCalls += 1;
      return { imported: true };
    },
    async purgeMatrixSource() { return { purged: true }; },
  };
  let optedOutRooms = new Set();
  const indexer = new MatrixBrainIndexer({
    owner: OWNER,
    stageRoot: stageDir,
    stateDir: controlStateDir,
    control,
    gbrain,
    optedOutRooms: (roomId) => optedOutRooms.has(roomId),
  });

  // Wire CLI matrix-ingest executor: verifies exact Wave 1A CLI args (`cli.mjs matrix-ingest --batch-file <0600-path> <config>`),
  // executes real MatrixBrainIndexer.applyBatch() with verifyFresh=true, and returns exact cli.mjs stdout/stderr JSON format.
  const cliInvocations = [];
  const execFileMock = async (_nodePath, args) => {
    assert.equal(args[1], 'matrix-ingest');
    assert.equal(args[2], '--batch-file');
    const batchFile = args[3];
    assert.equal(args[4], serviceConfigPath);
    const st = await stat(batchFile);
    assert.equal(st.mode & 0o077, 0, 'batch file must be 0600 private');
    const sent = JSON.parse(await readFile(batchFile, 'utf8'));
    try {
      const result = await indexer.applyBatch(sent, {
        requireExplicitOwner: true,
        verifyFresh: true,
        expectedRevision: sent.expectedRevision ?? null,
      });
      const outLine = JSON.stringify({
        event: 'drive_brain_matrix_synced',
        mode: 'postgres',
        owner: result.owner,
        sourceId: result.sourceId,
        revision: result.revision,
        counts: result.counts,
        activePages: result.activePages,
        redactedSlugs: result.redactedSlugs,
        removedSlugs: result.removedSlugs,
      });
      cliInvocations.push({ args, sent, ok: true, result });
      return { stdout: `${outLine}\n`, stderr: '' };
    } catch (error) {
      const code = error?.code ?? error?.message ?? 'internal_error';
      cliInvocations.push({ args, sent, ok: false, code });
      const err = new Error(`cli failed: ${code}`);
      err.stderr = `${JSON.stringify({ event: 'drive_brain_service_failed', code })}\n`;
      throw err;
    }
  };

  let shouldBumpDuringMessages = true;
  const routedFetch = async (input) => {
    const parsed = new URL(String(input));
    if (parsed.pathname === '/_matrix/client/v3/sync') {
      return new Response(JSON.stringify({
        next_batch: 's-rev-1',
        account_data: { events: [] },
        rooms: {
          join: {
            '!rev-room:matrix.test': {
              summary: { 'm.joined_member_count': 2 },
              state: {
                events: [
                  { event_id: '$rv1', type: 'm.room.create', state_key: '', sender: '@owner:matrix.test', origin_server_ts: 1_795_000_000_000, content: { room_version: '11' } },
                  { event_id: '$rv2', type: 'm.room.member', state_key: '@owner:matrix.test', sender: '@owner:matrix.test', origin_server_ts: 1_795_000_000_000, content: { membership: 'join' } },
                  { event_id: '$rv3', type: 'm.room.member', state_key: '@peer:matrix.test', sender: '@peer:matrix.test', origin_server_ts: 1_795_000_000_000, content: { membership: 'join' } },
                ],
              },
              timeline: { events: [], prev_batch: 't-rev-1' },
            },
          },
          leave: {},
        },
      }), { status: 200, headers: { 'content-type': 'application/json' } });
    }
    if (parsed.pathname.endsWith('/messages')) {
      if (parsed.searchParams.get('dir') === 'b') {
        if (shouldBumpDuringMessages) {
          shouldBumpDuringMessages = false;
          // Off -> On transition bumps revision 3 -> 4 -> 5 mid-collection BEFORE CLI sink delivery!
          bumpControl({ state: 'off', revision: 4 });
          bumpControl({ state: 'on', revision: 5 });
        }
        return new Response(JSON.stringify({
          start: 't-rev-1',
          end: null,
          chunk: [{
            event_id: '$evt-rev-bump-1',
            type: 'm.room.message',
            sender: '@peer:matrix.test',
            origin_server_ts: 1_795_000_000_300,
            content: { msgtype: 'm.text', body: 'REV-BUMP-CANARY-SECRET' },
          }],
        }), { status: 200, headers: { 'content-type': 'application/json' } });
      }
      return new Response(JSON.stringify({ start: 't-rev-1', end: 't-rev-1', chunk: [] }), { status: 200, headers: { 'content-type': 'application/json' } });
    }
    return new Response(JSON.stringify({ errcode: 'M_NOT_FOUND' }), { status: 404 });
  };

  const rpc = async (name) => {
    if (name === 'chat_view_begin') return { action: 'create', operationId: '30000000-0000-4000-8000-000000000001', deviceId: 'ATUMCV0123456789ABCDEF', sessionId: null };
    if (name === 'chat_view_finish' || name === 'chat_view_abandon') return true;
    if (name === 'chat_memory_list') return { v: 1, revision: 0, rooms: [], collectorRooms: [] };
    if (name === 'matrix_agents_projection') return [];
    throw new Error(`unexpected rpc ${name}`);
  };
  const mas = {
    session: async (action) => action === 'revoke' ? null : ({ data: { id: 'MSRV1', attributes: { access_token: 'tok-mas', expires_at: new Date(Date.now() + 3_600_000).toISOString() } } }),
    userMatrixId: async () => '@owner:matrix.test',
  };

  const loadLocalRuntime = async () => {
    const journal = new FileCollectorJournal({ principal: OWNER, stateDir: collectorStateDir });
    const brain = new CollectorBrain({ principal: OWNER, journal });
    await brain.start();
    return {
      control: { read: (principal) => controlPort.read(principal) },
      pool: {
        async use(principal, work, opts = {}) {
          if (principal !== OWNER) throw Object.assign(new Error('memory_not_bound'), { code: 'memory_not_bound' });
          return work(brain, opts.signal ?? new AbortController().signal);
        },
      },
      close: () => brain.stop(),
    };
  };

  const env = {
    ATUM_MATRIX_BRAIN_CONFIG: serviceConfigPath,
    ATUM_MATRIX_BRAIN_INGEST_OWNER: OWNER,
  };
  const deps = {
    createService: async () => serviceFixture(),
    loadRuntime: loadLocalRuntime,
    matrixConfig: async () => ({ mas, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
    rpc: () => rpc,
    fetch: routedFetch,
    execFile: execFileMock,
  };

  try {
    // Run 1: Admitted at rev 3, bumped Off(4)->On(5) mid-flight -> rejected AT THE CLI SINK with stale_control_revision, zero accepted events, no checkpoint!
    const failLines = [];
    const failCode = await run({
      argv: ['--record', record.path, '--execute'],
      env,
      out: (line) => failLines.push(line),
      deps,
    });
    assert.equal(failCode, 1);
    assert.deepEqual(failLines, ['ERROR memory_off']);
    assert.equal(cliInvocations.length, 1);
    assert.equal(cliInvocations[0].sent.expectedRevision, 3);
    assert.equal(cliInvocations[0].ok, false);
    assert.equal(cliInvocations[0].code, 'stale_control_revision');
    assert.equal(nativeImportCalls, 0, 'CLI sink must reject revoked revision BEFORE importing any event');
    const stateAfterRefusal = await indexer.readState();
    assert.deepEqual(stateAfterRefusal.rooms, {}, 'indexer state must remain empty after revision refusal');
    await assert.rejects(stat(join(collectorStateDir, `${OWNER}.collector-state.json`)), (err) => err?.code === 'ENOENT');

    // Run 2: Fresh admission at rev 5 succeeds via CLI matrix-ingest --batch-file, delivers with expectedRevision=5, and commits durable checkpoint!
    const okLines = [];
    const okCode = await run({
      argv: ['--record', record.path, '--execute'],
      env,
      out: (line) => okLines.push(line),
      deps,
    });
    assert.equal(okCode, 0, okLines.join('\n'));
    assert.equal(cliInvocations.length, 2);
    assert.equal(cliInvocations[1].sent.expectedRevision, 5);
    assert.equal(cliInvocations[1].ok, true);
    assert.equal(nativeImportCalls, 1);
    const stateAfterOk = await indexer.readState();
    assert.ok(stateAfterOk.rooms['!rev-room:matrix.test']?.messages['$evt-rev-bump-1']);
    await stat(join(collectorStateDir, `${OWNER}.collector-state.json`));

    // Run 3: Opt out quiet room in Drive Brain and run an idle collection (0 new events, 0 withdrawals).
    // Idle collection delivers one revision-fenced reconciliation batch via CLI so Drive Brain suppresses the quiet room!
    optedOutRooms = new Set(['!rev-room:matrix.test']);
    const idleLines = [];
    const idleCode = await run({
      argv: ['--record', record.path, '--execute'],
      env,
      out: (line) => idleLines.push(line),
      deps,
    });
    assert.equal(idleCode, 0, idleLines.join('\n'));
    assert.equal(cliInvocations.length, 3, 'idle collection must send exactly one reconciliation batch');
    assert.equal(cliInvocations[2].ok, true);
    assert.equal(cliInvocations[2].sent.expectedRevision, 5);
    assert.deepEqual(cliInvocations[2].sent.items, []);
    const stateAfterOptOut = await indexer.readState();
    assert.equal(stateAfterOptOut.rooms['!rev-room:matrix.test']?.suppressed, true);
    assert.equal(stateAfterOptOut.rooms['!rev-room:matrix.test']?.suppressionCause, 'opted_out');
    assert.deepEqual(stateAfterOptOut.rooms['!rev-room:matrix.test']?.messages, {});
  } finally {
    await control.close();
    await rm(workDir, { recursive: true, force: true });
    await record.cleanup();
  }
});

test('P0-GB5: single pool.use() per cycle, fail-closed non-zero exit on real DB/control errors, and aligned systemd units', async () => {
  const record = await tempRecord();
  awaitRecord = record;
  try {
    // 1) Full execute calls underlying runtime.pool.use() EXACTLY ONCE even when operator invokes runtime.pool.use()!
    let poolUseCalls = 0;
    const baseRuntime = runtimeFixture();
    const countedRuntime = {
      control: baseRuntime.control,
      pool: {
        async use(principal, work, options) {
          poolUseCalls += 1;
          return baseRuntime.pool.use(principal, work, options);
        },
      },
      close: () => baseRuntime.close(),
      get closeCalls() { return baseRuntime.closeCalls; },
    };
    const lines = [];
    const code = await run({
      argv: ['--record', record.path, '--execute'],
      env: {},
      out: (line) => lines.push(line),
      deps: {
        createService: async () => serviceFixture(),
        loadRuntime: async () => countedRuntime,
        matrixConfig: async () => ({ mas: {}, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        compose: async ({ runtime: scoped }) => ({
          async collectOnce(owner, options) {
            await scoped.pool.use(owner.principal, async () => undefined, options);
            return {
              complete: true, cursor: 'c', pages: 1, records: 0, accepted: 0, duplicate: 0,
              superseded: 0, withdrawn: 0, skipped: 0, poisoned: [], unresolvedAttribution: [],
              fence: { active: true, since: 1 },
            };
          },
        }),
      },
    });
    assert.equal(code, 0);
    assert.equal(poolUseCalls, 1, 'execute MUST call underlying runtime.pool.use() only ONCE');
    assert.equal(countedRuntime.closeCalls, 1);

    // 2) Real DB / control transport failure STILL exits non-zero (1)!
    const dbFailLines = [];
    const dbFailCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: {},
      out: (line) => dbFailLines.push(line),
      deps: {
        createService: async () => serviceFixture(),
        loadRuntime: async () => ({
          control: { async read() { throw Object.assign(new Error('db_down'), { code: 'memory_unavailable' }); } },
          pool: { async use() { throw new Error('must_not_run'); } },
          async close() {},
        }),
      },
    });
    assert.equal(dbFailCode, 1);
    assert.deepEqual(dbFailLines, ['ERROR memory_unavailable']);

    // 3) Close failure even after SKIP memory_off still fails closed with exit 1!
    const closeFailLines = [];
    const closeFailCode = await run({
      argv: ['--record', record.path, '--execute'],
      env: {},
      out: (line) => closeFailLines.push(line),
      deps: {
        createService: async () => serviceFixture(),
        loadRuntime: async () => runtimeFixture({ state: 'off', closeError: true }),
      },
    });
    assert.equal(closeFailCode, 1);
    assert.deepEqual(closeFailLines, ['SKIP memory_off', 'ERROR close_failed']);

    // 4) Systemd service & deprecated timer units reflect P0-GB5 long-lived Type=simple daemon.
    const timer = await readFile(resolve(ROOT, 'deploy/managed-brain/atum-memory-collector@.timer'), 'utf8');
    const serviceUnit = await readFile(resolve(ROOT, 'deploy/managed-brain/atum-memory-collector@.service'), 'utf8');
    assert.match(serviceUnit, /^Type=simple$/mu);
    assert.doesNotMatch(serviceUnit, /^Type=oneshot$/mu);
    assert.doesNotMatch(serviceUnit, /^TimeoutStartSec=/mu);
    assert.match(serviceUnit, /^StartLimitIntervalSec=0$/mu);
    assert.match(serviceUnit, /^ExecStart=.*memory-collector-once\.mjs --record \/etc\/atum\/memory-collector\/%i\.json --daemon$/mu);
    assert.match(serviceUnit, /^Restart=on-failure$/mu);
    assert.match(serviceUnit, /^RestartSec=15$/mu);
    assert.match(serviceUnit, /^RestartSteps=5$/mu);
    assert.match(serviceUnit, /^RestartMaxDelaySec=120$/mu);
    assert.match(serviceUnit, /^TimeoutStopSec=30$/mu);
    assert.match(serviceUnit, /^WantedBy=multi-user\.target$/mu);
    assert.match(timer, /DEPRECATED/u);
    assert.match(timer, /^OnUnitInactiveSec=300s$/mu);
    assert.match(timer, /^RandomizedDelaySec=\d+s$/mu);
    assert.match(timer, /^Unit=atum-memory-collector@%i\.service$/mu);
  } finally {
    await record.cleanup();
  }
});

test('P0-GB5: only absence or a valid bound off/forgotten gate can skip', async () => {
  const record = await tempRecord();
  awaitRecord = record;
  try {
    for (const gate of [null, false, { state: 'off', revision: 0 }, { state: 'forgotten', revision: 1, owner: 'other' }]) {
      const runtime = runtimeFixture();
      runtime.control.read = async () => gate;
      const { result, lines, operator } = await executeRun({ runtime });
      assert.equal(result, gate === null ? 0 : 1);
      assert.equal(lines[0].startsWith('SKIP '), gate === null);
      assert.equal(runtime.closeCalls, 1);
      assert.equal(operator.calls.length, 0);
    }
  } finally { await record.cleanup(); }
});

test('P0-GB5 daemon: parses closed --daemon CLI vocabulary and rejects invalid combinations', () => {
  assert.deepEqual(parseArgs(['--record', '/tmp/job.json', '--daemon']), {
    record: '/tmp/job.json',
    execute: false,
    daemon: true,
    activeIntervalMs: DAEMON_DEFAULTS.activeIntervalMs,
    catchupIntervalMs: DAEMON_DEFAULTS.catchupIntervalMs,
    idleMaxMs: DAEMON_DEFAULTS.idleMaxMs,
    cycleTimeoutMs: DAEMON_DEFAULTS.cycleTimeoutMs,
  });
  assert.deepEqual(
    parseArgs([
      '--record', '/tmp/job.json', '--daemon',
      '--active-interval-ms', '10000',
      '--idle-max-ms', '120000',
      '--catchup-interval-ms', '2000',
      '--cycle-timeout-ms', '45000',
    ]),
    {
      record: '/tmp/job.json',
      execute: false,
      daemon: true,
      activeIntervalMs: 10_000,
      catchupIntervalMs: 2_000,
      idleMaxMs: 120_000,
      cycleTimeoutMs: 45_000,
    },
  );
  // Small active interval clamps default catchup <= active automatically.
  assert.equal(
    parseArgs(['--record', '/tmp/job.json', '--daemon', '--active-interval-ms', '1000']).catchupIntervalMs,
    1_000,
  );
  for (const argv of [
    ['--daemon'],
    ['--record', '/tmp/job.json', '--execute', '--daemon'],
    ['--record', '/tmp/job.json', '--daemon', '--daemon'],
    ['--record', '/tmp/job.json', '--active-interval-ms', '30000'],
    ['--record', '/tmp/job.json', '--execute', '--idle-max-ms', '300000'],
    ['--record', '/tmp/job.json', '--daemon', '--active-interval-ms', '60000', '--idle-max-ms', '30000'],
    ['--record', '/tmp/job.json', '--daemon', '--active-interval-ms', '1000', '--catchup-interval-ms', '2000'],
    ['--record', '/tmp/job.json', '--daemon', '--active-interval-ms', '0'],
    ['--record', '/tmp/job.json', '--daemon', '--active-interval-ms', '30s'],
    ['--record', '/tmp/job.json', '--daemon', '--active-interval-ms', '-100'],
    ['--record', '/tmp/job.json', '--daemon', '--cycle-timeout-ms', '50'],
    ['--record', '/tmp/job.json', '--daemon', '--active-interval-ms', '1000', '--active-interval-ms', '2000'],
  ]) {
    assert.throws(() => parseArgs(argv), (error) => error.code === 'invalid_usage', JSON.stringify(argv));
  }
});

test('P0-GB5 daemon: pure adaptive cadence schedules catch-up, active, idle/memory_off, and error backoff', () => {
  assert.equal(classifyCollectOutcome({ complete: false, records: 0, accepted: 0, withdrawn: 0, superseded: 0 }), 'catchup');
  assert.equal(classifyCollectOutcome({ complete: true, records: 3, accepted: 3, withdrawn: 0, superseded: 0 }), 'active');
  assert.equal(classifyCollectOutcome({ complete: true, records: 0, accepted: 0, withdrawn: 1, superseded: 0 }), 'active');
  assert.equal(classifyCollectOutcome({ complete: true, records: 0, accepted: 0, withdrawn: 0, superseded: 0 }), 'idle');

  let state = { idleStreak: 0, errorStreak: 0 };
  const sCatchup = nextDaemonSchedule(state, 'catchup');
  assert.equal(sCatchup.delayMs, 5_000);
  const sActive = nextDaemonSchedule(sCatchup, 'active');
  assert.equal(sActive.delayMs, 30_000);

  // Idle smooth backoff: 60s -> 120s -> 300s -> 300s
  const idleDelays = [];
  state = sActive;
  for (let i = 0; i < 4; i += 1) {
    state = nextDaemonSchedule(state, 'idle');
    idleDelays.push(state.delayMs);
  }
  assert.deepEqual(idleDelays, [60_000, 120_000, 300_000, 300_000]);

  // Active snaps back immediately to 30s and resets idleStreak
  state = nextDaemonSchedule(state, 'active');
  assert.equal(state.delayMs, 30_000);
  assert.equal(state.idleStreak, 0);

  // memory_off smooth backoff: 60s -> 120s -> 300s
  const offDelays = [];
  for (let i = 0; i < 3; i += 1) {
    state = nextDaemonSchedule(state, 'memory_off');
    offDelays.push(state.delayMs);
  }
  assert.deepEqual(offDelays, [60_000, 120_000, 300_000]);

  // Error exponential backoff: 15s -> 30s -> 60s -> 120s -> 240s -> 300s -> 300s
  const errDelays = [];
  for (let i = 0; i < 7; i += 1) {
    state = nextDaemonSchedule(state, 'error');
    errDelays.push(state.delayMs);
  }
  assert.deepEqual(errDelays, [15_000, 30_000, 60_000, 120_000, 240_000, 300_000, 300_000]);

  // Catch-up resets errorStreak immediately
  state = nextDaemonSchedule(state, 'catchup');
  assert.equal(state.delayMs, 5_000);
  assert.equal(state.errorStreak, 0);
});

test('P0-GB5 daemon: reuses warm runtime/operator, enforces single pool.use() per cycle, and adapts cadence across catch-up/active/idle', async () => {
  const record = await tempRecord();
  try {
    const controller = new AbortController();
    const sleeps = [];
    const lines = [];
    let createServiceCalls = 0;
    let loadRuntimeCalls = 0;
    let matrixConfigCalls = 0;
    let composeCalls = 0;
    let poolUseCalls = 0;
    let resolveOwnerCalls = 0;

    const baseRuntime = runtimeFixture();
    const countedRuntime = {
      control: baseRuntime.control,
      pool: {
        async use(principal, work, options) {
          poolUseCalls += 1;
          return baseRuntime.pool.use(principal, work, options);
        },
      },
      close: () => baseRuntime.close(),
      get closeCalls() { return baseRuntime.closeCalls; },
    };

    const scriptedResults = [
      { complete: false, records: 5, accepted: 5 }, // catchup -> 5s
      { complete: true, records: 2, accepted: 2 },  // active  -> 30s
      { complete: true, records: 0, accepted: 0 },  // idle 1  -> 60s
      { complete: true, records: 0, accepted: 0 },  // idle 2  -> 120s
      { complete: true, records: 0, accepted: 0 },  // idle 3  -> 300s
      { complete: true, records: 0, accepted: 0 },  // idle 4  -> 300s
      { complete: true, records: 1, accepted: 1 },  // active  -> 30s (snaps back!)
    ];
    let passIndex = 0;

    const code = await run({
      argv: ['--record', record.path, '--daemon'],
      env: {},
      out: (line) => lines.push(line),
      deps: {
        signal: controller.signal,
        installSignalHandlers: false,
        createService: async () => { createServiceCalls += 1; return serviceFixture(); },
        resolveOwner: async (_service, principal) => {
          resolveOwnerCalls += 1;
          return { principal, issuer: ISSUER, masUser: 'OWNER' };
        },
        loadRuntime: async () => { loadRuntimeCalls += 1; return countedRuntime; },
        matrixConfig: async () => { matrixConfigCalls += 1; return { mas: {}, homeserverUrl: 'https://matrix.test', issuer: ISSUER }; },
        compose: async ({ runtime: scoped }) => {
          composeCalls += 1;
          return {
            async collectOnce(owner, options) {
              await scoped.pool.use(owner.principal, async () => undefined, options);
              const next = scriptedResults[passIndex];
              passIndex += 1;
              return {
                complete: next.complete,
                cursor: 'SECRET-CURSOR-DAEMON',
                pages: 1,
                records: next.records,
                accepted: next.accepted,
                duplicate: 0,
                superseded: 0,
                withdrawn: 0,
                skipped: 0,
                poisoned: [],
                unresolvedAttribution: [],
                fence: { active: true, since: 10 },
              };
            },
          };
        },
        sleep: async (ms) => {
          sleeps.push(ms);
          if (sleeps.length >= scriptedResults.length) {
            controller.abort();
          }
        },
      },
    });

    assert.equal(code, 0);
    assert.deepEqual(sleeps, [5_000, 30_000, 60_000, 120_000, 300_000, 300_000, 30_000]);
    assert.equal(createServiceCalls, 1, 'daemon must reuse Supabase service client across cycles');
    assert.equal(loadRuntimeCalls, 1, 'daemon must reuse warm collector runtime across healthy cycles');
    assert.equal(matrixConfigCalls, 1, 'daemon must reuse authority config across healthy cycles');
    assert.equal(composeCalls, 1, 'daemon must reuse warm operator/MAS session cache across healthy cycles');
    assert.equal(resolveOwnerCalls, 7, 'daemon must re-verify canonical owner status on every cycle');
    assert.equal(poolUseCalls, 7, 'daemon must call underlying runtime.pool.use() EXACTLY ONCE per cycle');
    assert.equal(countedRuntime.closeCalls, 1, 'daemon must close runtime cleanly once on shutdown');

    const collectLines = lines.filter((l) => l.startsWith('COLLECT '));
    const heartbeatLines = lines.filter((l) => l.startsWith('HEARTBEAT '));
    assert.equal(collectLines.length, 7);
    assert.equal(heartbeatLines.length, 7);
    assert.equal(lines[0], 'DAEMON start activeIntervalMs=30000 catchupIntervalMs=5000 idleMaxMs=300000 cycleTimeoutMs=120000');
    assert.equal(lines.at(-1), 'DAEMON stop reason=aborted');
    assert.doesNotMatch(lines.join('\n'), new RegExp(`${OWNER}|SECRET-CURSOR-DAEMON|mas\\.test|job\\.json`, 'u'));
  } finally {
    await record.cleanup();
  }
});

test('P0-GB5 daemon: memory_off / forgotten backs off smoothly without exiting 1 and recovers when turned on', async () => {
  const record = await tempRecord();
  try {
    const controller = new AbortController();
    const sleeps = [];
    const lines = [];
    const controlStates = [
      { state: 'off', revision: 1 },
      { state: 'forgotten', revision: 2 },
      { state: 'off', revision: 3 },
      { state: 'on', revision: 4 },
    ];
    let stateIdx = 0;
    let poolUseCalls = 0;
    let closeCalls = 0;

    const runtime = {
      control: {
        async read() {
          const current = controlStates[Math.min(stateIdx, controlStates.length - 1)];
          stateIdx += 1;
          return current;
        },
      },
      pool: {
        async use(principal, work, options = {}) {
          poolUseCalls += 1;
          return work({}, options.signal ?? new AbortController().signal);
        },
      },
      async close() { closeCalls += 1; },
    };

    const code = await run({
      argv: ['--record', record.path, '--daemon'],
      env: {},
      out: (line) => lines.push(line),
      deps: {
        signal: controller.signal,
        installSignalHandlers: false,
        createService: async () => serviceFixture(),
        loadRuntime: async () => runtime,
        matrixConfig: async () => ({ mas: {}, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        compose: async () => ({
          async collectOnce() {
            return {
              complete: true, cursor: 'c', pages: 1, records: 2, accepted: 2, duplicate: 0,
              superseded: 0, withdrawn: 0, skipped: 0, poisoned: [], unresolvedAttribution: [],
              fence: { active: true, since: 1 },
            };
          },
        }),
        sleep: async (ms) => {
          sleeps.push(ms);
          if (sleeps.length >= 4) controller.abort();
        },
      },
    });

    assert.equal(code, 0);
    assert.deepEqual(sleeps, [60_000, 120_000, 300_000, 30_000]);
    assert.equal(poolUseCalls, 1, 'pool.use must NOT run during memory_off/forgotten cycles');
    assert.equal(closeCalls, 1);
    assert.equal(lines.filter((l) => l === 'SKIP memory_off').length, 3);
    assert.equal(lines.filter((l) => l.startsWith('COLLECT ')).length, 1);
    assert.equal(lines.filter((l) => l.startsWith('ERROR ')).length, 0);
  } finally {
    await record.cleanup();
  }
});

test('daemon timeout cancels a pending Supabase lookup and releases the previous warm runtime', { timeout: 3000 }, async () => {
  const record = await tempRecord();
  const controller = new AbortController();
  const runtime = runtimeFixture();
  const service = serviceFixture();
  const lines = [];
  let cycle = 0;
  let cancelled = false;
  try {
    const code = await run({
      argv: ['--record', record.path, '--daemon', '--cycle-timeout-ms', '100'],
      env: {},
      out: (line) => lines.push(line),
      deps: {
        signal: controller.signal,
        installSignalHandlers: false,
        createService: async () => service,
        loadRuntime: async () => runtime,
        matrixConfig: async () => ({ mas: {}, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        compose: async () => operatorFixture(),
        sleep: async () => {
          if (++cycle === 2) return controller.abort();
          service.schema = () => ({
            from() { return this; }, select() { return this; }, eq() { return this; },
            abortSignal(signal) { this.signal = signal; return this; },
            maybeSingle() {
              return new Promise((_, reject) => this.signal.addEventListener('abort', () => {
                cancelled = true;
                reject(this.signal.reason);
              }, { once: true }));
            },
          });
        },
      },
    });
    assert.equal(code, 0);
    assert.equal(cancelled, true);
    assert.equal(runtime.closeCalls, 1);
    assert.ok(lines.includes('ERROR aborted'));
  } finally { await record.cleanup(); }
});

test('P0-GB5 daemon: transient errors and per-cycle timeouts recycle runtime cleanly with exponential backoff and recover', async () => {
  const record = await tempRecord();
  try {
    const controller = new AbortController();
    const sleeps = [];
    const lines = [];
    let runtimeLoads = 0;
    let runtimeCloses = 0;
    let attempt = 0;

    const code = await run({
      argv: ['--record', record.path, '--daemon', '--cycle-timeout-ms', '100'],
      env: {},
      out: (line) => lines.push(line),
      deps: {
        signal: controller.signal,
        installSignalHandlers: false,
        createService: async () => serviceFixture(),
        loadRuntime: async () => {
          runtimeLoads += 1;
          return {
            control: { async read() { return { state: 'on', revision: 1 }; } },
            pool: {
              async use(_principal, work, options = {}) {
                return work({}, options.signal ?? new AbortController().signal);
              },
            },
            async close() { runtimeCloses += 1; },
          };
        },
        matrixConfig: async () => ({ mas: {}, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        compose: async () => ({
          async collectOnce(_owner, options) {
            attempt += 1;
            if (attempt === 1) throw Object.assign(new Error('503'), { code: 'homeserver_unavailable' });
            if (attempt === 2) throw new Error('unexpected leak https://secret.example/token=abc');
            if (attempt === 3) {
              // Hang until per-cycle timeout aborts the signal!
              await new Promise((_, reject) => {
                options.signal.addEventListener('abort', () => reject(Object.assign(new Error('aborted'), { code: 'aborted' })), { once: true });
              });
            }
            return {
              complete: true, cursor: 'c', pages: 1, records: 4, accepted: 4, duplicate: 0,
              superseded: 0, withdrawn: 0, skipped: 0, poisoned: [], unresolvedAttribution: [],
              fence: { active: true, since: 1 },
            };
          },
        }),
        sleep: async (ms) => {
          sleeps.push(ms);
          if (sleeps.length >= 4) controller.abort();
        },
      },
    });

    assert.equal(code, 0);
    assert.deepEqual(sleeps, [15_000, 30_000, 60_000, 30_000]);
    assert.equal(runtimeLoads, 4, 'each error recycles runtime so next attempt starts fresh');
    assert.equal(runtimeCloses, 4, 'every loaded runtime must be closed (3 on error recycle + 1 on shutdown)');
    assert.deepEqual(lines.filter((l) => l.startsWith('ERROR ')), [
      'ERROR homeserver_unavailable',
      'ERROR memory_unavailable',
      'ERROR aborted',
    ]);
    assert.equal(lines.filter((l) => l.startsWith('COLLECT ')).length, 1);
    assert.doesNotMatch(lines.join('\n'), /secret\.example|token=abc/u);
  } finally {
    await record.cleanup();
  }
});

test('P0-GB5 daemon: mid-cycle shutdown aborts in-flight work, closes pool cleanly, and exits 0 (and fails closed on close error)', async () => {
  const record = await tempRecord();
  try {
    // 1) Clean mid-cycle shutdown exits 0 with zero spurious ERROR lines.
    const controller = new AbortController();
    const lines = [];
    let closeCalls = 0;
    let sawAbort = false;
    let markStarted;
    const started = new Promise((resolve) => { markStarted = resolve; });

    const pending = run({
      argv: ['--record', record.path, '--daemon'],
      env: {},
      out: (line) => lines.push(line),
      deps: {
        signal: controller.signal,
        installSignalHandlers: false,
        createService: async () => serviceFixture(),
        loadRuntime: async () => ({
          control: { async read() { return { state: 'on', revision: 1 }; } },
          pool: {
            async use(_principal, work, options = {}) {
              return work({}, options.signal);
            },
          },
          async close() { closeCalls += 1; },
        }),
        matrixConfig: async () => ({ mas: {}, homeserverUrl: 'https://matrix.test', issuer: ISSUER }),
        compose: async () => ({
          async collectOnce(_owner, options) {
            markStarted();
            await new Promise((_, reject) => {
              options.signal.addEventListener('abort', () => {
                sawAbort = true;
                reject(Object.assign(new Error('aborted'), { code: 'aborted' }));
              }, { once: true });
            });
          },
        }),
      },
    });

    await started;
    controller.abort();
    const code = await pending;
    assert.equal(code, 0);
    assert.equal(sawAbort, true);
    assert.equal(closeCalls, 1);
    assert.equal(lines.filter((l) => l.startsWith('ERROR ')).length, 0);
    assert.equal(lines.at(-1), 'DAEMON stop reason=aborted');

    // 2) Pool close error on shutdown still fails closed with exit 1.
    const closeErrController = new AbortController();
    const closeErrLines = [];
    const closeErrCode = await run({
      argv: ['--record', record.path, '--daemon'],
      env: {},
      out: (line) => closeErrLines.push(line),
      deps: {
        signal: closeErrController.signal,
        installSignalHandlers: false,
        createService: async () => serviceFixture(),
        loadRuntime: async () => runtimeFixture({ state: 'off', closeError: true }),
        sleep: async () => { closeErrController.abort(); },
      },
    });
    assert.equal(closeErrCode, 1);
    assert.ok(closeErrLines.includes('ERROR close_failed'));
    assert.equal(closeErrLines.at(-1), 'DAEMON stop reason=aborted');
  } finally {
    await record.cleanup();
  }
});

test('P0-GB5 daemon: real CLI subprocess handles SIGTERM gracefully during idle backoff sleep and exits 0', async () => {
  const record = await tempRecord();
  try {
    const child = spawn(
      process.execPath,
      [
        '--experimental-strip-types', '--no-warnings', CLI,
        '--record', record.path,
        '--daemon',
        '--active-interval-ms', '500',
        '--idle-max-ms', '2000',
      ],
      {
        cwd: ROOT,
        env: { PATH: process.env.PATH ?? '', HOME: process.env.HOME ?? '' },
        stdio: ['ignore', 'pipe', 'pipe'],
      },
    );

    let stdout = '';
    let stderr = '';
    let sentSigterm = false;
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      stdout += chunk;
      if (!sentSigterm && stdout.includes('HEARTBEAT ')) {
        sentSigterm = true;
        child.kill('SIGTERM');
      }
    });
    child.stderr.on('data', (chunk) => { stderr += chunk; });

    const { exitCode, exitSignal } = await new Promise((resolvePromise, rejectPromise) => {
      const guard = setTimeout(() => {
        child.kill('SIGKILL');
        rejectPromise(new Error(`daemon subprocess timed out; stdout=${stdout} stderr=${stderr}`));
      }, 15_000);
      child.on('exit', (code, signal) => {
        clearTimeout(guard);
        resolvePromise({ exitCode: code, exitSignal: signal });
      });
      child.on('error', (err) => {
        clearTimeout(guard);
        rejectPromise(err);
      });
    });

    assert.equal(exitSignal, null, `expected clean exit without signal, stderr=${stderr}`);
    assert.equal(exitCode, 0, `expected exit 0 on SIGTERM, stdout=${stdout} stderr=${stderr}`);
    assert.match(stdout, /^DAEMON start activeIntervalMs=500 /mu);
    assert.match(stdout, /^HEARTBEAT /mu);
    assert.match(stdout, /^DAEMON stop reason=sigterm$/mu);
    assert.doesNotMatch(`${stdout}\n${stderr}`, new RegExp(`${OWNER}|job\\.json`, 'u'));
  } finally {
    await record.cleanup();
  }
});

test('CLI-only and rolling collector startup use owner-bound matrix-control, including off cycles', async t => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'collector-control-')));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const config = join(dir, 'brain.json');
  await writeFile(config, JSON.stringify({ matrix: { enabled: true, owner: OWNER } }), { mode: 0o600 });
  let state = 'on';
  const calls = [];
  const execFileImpl = async (_, args) => {
    calls.push(args.slice(1));
    return { stdout: JSON.stringify({ event: 'drive_brain_matrix_control', action: 'status',
      state, owner: OWNER, revision: state === 'on' ? 3 : 4 }) };
  };
  for (const legacy of [{}, { ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:9',
    ATUM_MATRIX_BRAIN_INGEST_TOKEN_FILE: join(dir, 'gone') }]) {
    state = 'on';
    const runtime = await loadRuntime({ ...legacy, ATUM_MATRIX_BRAIN_CONFIG: config,
      ATUM_MATRIX_COLLECTOR_STATE_DIR: dir }, { execFileImpl, fetchImpl: () => assert.fail('HTTP probe') });
    try {
      assert.equal((await runtime.control.read(OWNER)).revision, 3);
      await runtime.pool.use(OWNER, async () => {});
      state = 'off';
      assert.equal((await runtime.control.read(OWNER)).state, 'off');
      await assert.rejects(runtime.pool.use(OWNER, async () => assert.fail('off')), { code: 'memory_off' });
    } finally { await runtime.close(); }
  }
  assert.ok(calls.length >= 8);
  for (const args of calls) assert.deepEqual(args, ['matrix-control', config, '--action', 'status']);
});
