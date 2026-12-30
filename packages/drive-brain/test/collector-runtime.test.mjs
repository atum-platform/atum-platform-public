import assert from 'node:assert/strict';
import { chmod, mkdir, mkdtemp, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import {
  CollectorBrain,
  FileCollectorJournal,
  createDriveBrainSinkCollectorRuntime,
  createPostgresCollectorRuntime,
  createStandaloneCollectorRuntime,
} from '../src/collector-runtime.mjs';
import { matrixEnvelope } from '../src/matrix-ingest.mjs';

const OWNER_A = '10000000-0000-4000-8000-000000000001';
const OWNER_B = '10000000-0000-4000-8000-000000000002';

function memoryJournalDouble() {
  let open = false;
  const checkpoints = new Map();
  const appended = [];
  return {
    appended,
    assertAvailable() { if (!open) throw Object.assign(new Error('journal_unavailable'), { code: 'journal_unavailable' }); },
    async open() { open = true; return []; },
    async append(records) { this.assertAvailable(); appended.push(...records); },
    async readCollectionCheckpoint(source) {
      this.assertAvailable();
      const row = checkpoints.get(source);
      return row ? { ...row } : null;
    },
    async compareAndSetCollectionCheckpoint({ source, expectedCursor, expectedRevision, nextCursor }) {
      this.assertAvailable();
      const row = checkpoints.get(source) ?? null;
      if (expectedRevision === null) {
        if (row) return null;
        const next = { cursor: nextCursor, revision: 1 };
        checkpoints.set(source, next);
        return { ...next };
      }
      if (!row || row.cursor !== expectedCursor || row.revision !== expectedRevision) return null;
      const next = { cursor: nextCursor, revision: row.revision + 1 };
      checkpoints.set(source, next);
      return { ...next };
    },
    async close() { open = false; },
  };
}

function fakeControlPort(initial = { state: 'on', revision: 1 }) {
  let current = { ...initial };
  const listeners = new Set();
  return {
    setCurrent(next) {
      current = { ...next };
      for (const fn of listeners) fn({ owner: OWNER_A, revision: current.revision });
    },
    async read(owner) {
      return owner === OWNER_A ? { owner: OWNER_A, ...current } : null;
    },
    subscribe(fn) {
      listeners.add(fn);
      return () => listeners.delete(fn);
    },
  };
}

test('CollectorBrain rejects retrieve, tracks ingest/dedup/fence without persisting undelivered events, and enforces CAS checkpoints', async () => {
  const journal = memoryJournalDouble();
  const brain = new CollectorBrain({ principal: OWNER_A, journal });
  await brain.start();
  try {
    await assert.rejects(
      async () => brain.handle({ principal: OWNER_A, kind: 'owner' }, 'retrieve', {}),
      (err) => err?.code === 'unsupported_method',
    );

    const envelope = matrixEnvelope(
      OWNER_A,
      {
        event: {
          event_id: '$e1',
          type: 'm.room.message',
          sender: '@peer:matrix.test',
          origin_server_ts: 1_795_000_000_000,
          content: { msgtype: 'm.text', body: 'hello collector' },
        },
      },
      {
        action: 'ingest',
        roomId: '!r1:matrix.test',
        roomKind: 'person',
        revision: 4,
        observedTime: 1_795_000_000_100,
        authorKind: 'human',
        policyEpoch: 1,
        visibility: 'joined',
        accountFence: false,
        googleDerived: false,
      },
    );
    const readerCtx = { principal: OWNER_A, kind: 'reader', sources: [envelope.source] };
    const first = await brain.handle(readerCtx, 'ingest', envelope);
    assert.equal(first.state, 'accepted');
    const second = await brain.handle(readerCtx, 'ingest', envelope);
    assert.equal(second.state, 'duplicate');

    const ack = await brain.fenceNotice({ v: 1, since: 5_000 });
    assert.deepEqual(ack, { active: true, since: 5_000 });
    assert.deepEqual(journal.appended, [{ type: 'fence', since: 5_000 }]);

    assert.equal(await brain.readCollectionCheckpoint('matrix-events.v1'), null);
    const c1 = await brain.compareAndSetCollectionCheckpoint({
      source: 'matrix-events.v1',
      expectedCursor: null,
      expectedRevision: null,
      nextCursor: 'cursor-1',
    });
    assert.deepEqual(c1, { cursor: 'cursor-1', revision: 1 });
    await assert.rejects(
      brain.compareAndSetCollectionCheckpoint({
        source: 'matrix-events.v1',
        expectedCursor: 'wrong',
        expectedRevision: 1,
        nextCursor: 'cursor-2',
      }),
      (err) => err?.code === 'checkpoint_conflict',
    );
  } finally {
    await brain.stop();
  }
});

test('FileCollectorJournal persists 0600 checkpoints across restarts and rejects wrong-owner or symlink files', async () => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'file-collector-journal-')));
  await chmod(dir, 0o700);
  try {
    const j1 = new FileCollectorJournal({ principal: OWNER_A, stateDir: dir });
    await j1.open();
    const c1 = await j1.compareAndSetCollectionCheckpoint({
      source: 'matrix-events.v1',
      expectedCursor: null,
      expectedRevision: null,
      nextCursor: 'c1',
    });
    assert.deepEqual(c1, { cursor: 'c1', revision: 1 });
    await j1.append([{ type: 'fence', since: 1234 }]);
    await j1.close();

    const j2 = new FileCollectorJournal({ principal: OWNER_A, stateDir: dir });
    const replayed = await j2.open();
    assert.deepEqual(replayed, [{ type: 'fence', since: 1234 }]);
    assert.deepEqual(await j2.readCollectionCheckpoint('matrix-events.v1'), { cursor: 'c1', revision: 1 });
    await j2.close();

    // Tampered owner mismatch fails closed
    const badPath = join(dir, `${OWNER_B}.collector-state.json`);
    await writeFile(badPath, JSON.stringify({ version: 1, principal: OWNER_A, checkpoints: {} }), { mode: 0o600 });
    await chmod(badPath, 0o600);
    const jWrong = new FileCollectorJournal({ principal: OWNER_B, stateDir: dir });
    await assert.rejects(jWrong.open(), (err) => err?.code === 'database_owner_mismatch');

    // Symlink state file fails closed
    const linkTarget = join(dir, 'target.json');
    await writeFile(linkTarget, '{}', { mode: 0o600 });
    await chmod(linkTarget, 0o600);
    const symOwner = '10000000-0000-4000-8000-000000000003';
    await symlink(linkTarget, join(dir, `${symOwner}.collector-state.json`));
    const jSym = new FileCollectorJournal({ principal: symOwner, stateDir: dir });
    await assert.rejects(jSym.open(), (err) => err?.code === 'journal_unavailable');
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});

test('createPostgresCollectorRuntime validates 0600 config, fences unbound accounts, and closes cleanly', async () => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'pg-collector-runtime-')));
  const root = join(dir, 'root');
  await mkdir(root, { mode: 0o700 });
  await chmod(root, 0o700);
  const cfgPath = join(dir, 'runtime.json');
  await writeFile(cfgPath, JSON.stringify({
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://atum:pass@127.0.0.1:55322/control',
    accounts: {
      [OWNER_A]: { databaseUrl: 'postgres://atum:pass@127.0.0.1:55322/acct_a' },
    },
  }), { mode: 0o600 });
  await chmod(cfgPath, 0o600);

  let controlClosed = 0;
  let journalClosed = 0;
  const runtime = await createPostgresCollectorRuntime(cfgPath, {
    controlFactory: () => ({
      async open() {},
      subscribe() { return () => {}; },
      async read(owner) { return owner === OWNER_A ? { state: 'on', revision: 2 } : { state: 'on', revision: 1 }; },
      async close() { controlClosed += 1; },
    }),
    journalFactory: () => {
      const mem = memoryJournalDouble();
      return {
        open: () => mem.open(),
        assertAvailable: () => mem.assertAvailable(),
        append: (recs) => mem.append(recs),
        readCollectionCheckpoint: (src) => mem.readCollectionCheckpoint(src),
        compareAndSetCollectionCheckpoint: (c) => mem.compareAndSetCollectionCheckpoint(c),
        close: async () => { journalClosed += 1; await mem.close(); },
      };
    },
  });

  try {
    await assert.rejects(
      runtime.control.read(OWNER_B),
      (err) => err?.code === 'owner_not_bound',
    );
    await assert.rejects(
      runtime.pool.use(OWNER_B, async () => undefined),
      (err) => err?.code === 'memory_not_bound',
    );
    const cp = await runtime.pool.use(OWNER_A, async (brain) => brain.compareAndSetCollectionCheckpoint({
      source: 'matrix-events.v1',
      expectedCursor: null,
      expectedRevision: null,
      nextCursor: 'pg-cursor-1',
    }));
    assert.deepEqual(cp, { cursor: 'pg-cursor-1', revision: 1 });
  } finally {
    await runtime.close();
    await rm(dir, { recursive: true, force: true });
  }
  assert.equal(controlClosed, 1);
  assert.equal(journalClosed, 1);
});

test('createPostgresCollectorRuntime defaults maxAccounts to 16 and collapses duplicate pre-start control reads while staying fail-closed', async () => {
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'pg-collector-hotpath10-')));
  const root = join(dir, 'root');
  await mkdir(root, { mode: 0o700 });
  await chmod(root, 0o700);
  const owners = [
    '10000000-0000-4000-8000-000000000011',
    '10000000-0000-4000-8000-000000000012',
    '10000000-0000-4000-8000-000000000013',
    '10000000-0000-4000-8000-000000000014',
  ];
  const cfgPath = join(dir, 'runtime.json');
  await writeFile(cfgPath, JSON.stringify({
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://atum:pass@127.0.0.1:55322/control',
    accounts: Object.fromEntries(owners.map((id, i) => [id, { databaseUrl: `postgres://atum:pass@127.0.0.1:55322/acct_${i}` }])),
  }), { mode: 0o600 });
  await chmod(cfgPath, 0o600);

  let controlReads = 0;
  let journalCloses = 0;
  const states = new Map(owners.map((id) => [id, { state: 'on', revision: 1 }]));
  const runtime = await createPostgresCollectorRuntime(cfgPath, {
    controlFactory: () => ({
      async open() {},
      subscribe() { return () => {}; },
      async read(owner) {
        controlReads += 1;
        return { ...states.get(owner) };
      },
      async close() {},
    }),
    journalFactory: () => {
      const mem = memoryJournalDouble();
      return {
        open: () => mem.open(),
        assertAvailable: () => mem.assertAvailable(),
        append: (recs) => mem.append(recs),
        readCollectionCheckpoint: (src) => mem.readCollectionCheckpoint(src),
        compareAndSetCollectionCheckpoint: (c) => mem.compareAndSetCollectionCheckpoint(c),
        close: async () => { journalCloses += 1; await mem.close(); },
      };
    },
  });

  try {
    // Cold open uses 3 control reads (pre-open, post-start, post-work) instead of 6.
    await runtime.pool.use(owners[0], async () => undefined);
    assert.equal(controlReads, 3);
    // Warm reuse uses 2 control reads (pre-work, post-work) instead of 3.
    controlReads = 0;
    await runtime.pool.use(owners[0], async () => undefined);
    assert.equal(controlReads, 2);
    // >2 accounts stay warm concurrently without evicting earlier entries (default maxAccounts=16).
    await Promise.all(owners.map((id) => runtime.pool.use(id, async () => undefined)));
    assert.equal(journalCloses, 0);
    // Mid-work memory_off still fails closed and retires the entry.
    await assert.rejects(
      runtime.pool.use(owners[0], async () => {
        states.set(owners[0], { state: 'off', revision: 2 });
      }),
      (err) => err?.code === 'memory_off',
    );
    assert.equal(journalCloses, 1);
  } finally {
    await runtime.close();
    await rm(dir, { recursive: true, force: true });
  }
});

test('createDriveBrainSinkCollectorRuntime is CLI-only, requires durable stateDir, and fails closed on retired HTTP env', async () => {
  assert.equal(await createStandaloneCollectorRuntime({}), null);

  const workDir = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-sink-cli-')));
  const stateDir = join(workDir, 'state');
  await mkdir(stateDir, { mode: 0o700 });
  await chmod(stateDir, 0o700);
  const brainCfg = join(workDir, 'brain.json');
  await writeFile(brainCfg, JSON.stringify({ matrix: { owner: OWNER_A, enabled: true } }), { mode: 0o600 });

  try {
    // Retired HTTP sink env without ATUM_MATRIX_BRAIN_CONFIG fails closed.
    await assert.rejects(
      createStandaloneCollectorRuntime({
        ATUM_MATRIX_BRAIN_INGEST_URL: 'http://127.0.0.1:41234',
        ATUM_MATRIX_BRAIN_INGEST_TOKEN: 'secret-tok',
        ATUM_MATRIX_BRAIN_INGEST_OWNER: OWNER_A,
        ATUM_MATRIX_COLLECTOR_STATE_DIR: stateDir,
      }),
      (err) => err?.code === 'memory_configuration',
    );

    // CLI config without ATUM_MATRIX_COLLECTOR_STATE_DIR fails closed (no ephemeral journal).
    await assert.rejects(
      createDriveBrainSinkCollectorRuntime(
        { ATUM_MATRIX_BRAIN_CONFIG: brainCfg },
        { cliControl: async () => ({ state: 'on', revision: 1 }) },
      ),
      (err) => err?.code === 'memory_configuration',
    );

    // CLI config without cliControl callback fails closed.
    await assert.rejects(
      createDriveBrainSinkCollectorRuntime({
        ATUM_MATRIX_BRAIN_CONFIG: brainCfg,
        ATUM_MATRIX_COLLECTOR_STATE_DIR: stateDir,
      }),
      (err) => err?.code === 'memory_configuration',
    );

    // Postgres-only config without ATUM_MATRIX_BRAIN_CONFIG fails closed.
    await assert.rejects(
      createStandaloneCollectorRuntime({
        ATUM_MANAGED_BRAIN_CONFIG: '/tmp/nonexistent-or-pg-only.json',
      }),
      (err) => err?.code === 'memory_configuration',
    );

    let controlState = { state: 'on', revision: 3 };
    const rt = await createDriveBrainSinkCollectorRuntime(
      {
        ATUM_MATRIX_BRAIN_CONFIG: brainCfg,
        ATUM_MATRIX_COLLECTOR_STATE_DIR: stateDir,
      },
      { cliControl: async () => ({ ...controlState }) },
    );
    try {
      assert.deepEqual(await rt.control.read(OWNER_A), { state: 'on', revision: 3 });
      await assert.rejects(rt.control.read(OWNER_B), (err) => err?.code === 'owner_not_bound');
      controlState = { state: 'forgotten', revision: 4 };
      assert.deepEqual(await rt.control.read(OWNER_A), { state: 'forgotten', revision: 4 });
      controlState = { state: 'on', revision: 5 };
      assert.deepEqual(await rt.control.read(OWNER_A), { state: 'on', revision: 5 });
    } finally {
      await rt.close();
    }
  } finally {
    await rm(workDir, { recursive: true, force: true });
  }
});

test('P0-GB5 daemon runtime hygiene: off/forgotten releases file & Postgres journal locks and broken journals evict cleanly', async () => {
  // 1) Drive Brain CLI sink mode: FileCollectorJournal stays warm while ON, releases lock on off,
  //    and evicts broken entries on journal_unavailable.
  const workDir = await realpath(await mkdtemp(join(tmpdir(), 'drive-brain-daemon-hygiene-')));
  const stateDir = join(workDir, 'state');
  await mkdir(stateDir, { mode: 0o700 });
  await chmod(stateDir, 0o700);
  const brainCfg = join(workDir, 'brain.json');
  await writeFile(brainCfg, JSON.stringify({ matrix: { owner: OWNER_A, enabled: true } }), { mode: 0o600 });
  let controlState = 'on';
  let revision = 2;
  const rt = await createDriveBrainSinkCollectorRuntime(
    {
      ATUM_MATRIX_BRAIN_CONFIG: brainCfg,
      ATUM_MATRIX_COLLECTOR_STATE_DIR: stateDir,
    },
    {
      cliControl: async (_owner, signal) => {
        if (signal?.aborted) throw Object.assign(new Error('aborted'), { code: 'aborted' });
        return controlState === 'on'
          ? { state: 'on', revision }
          : { state: 'off', revision: 1 };
      },
    },
  );
  try {
    // Active cycle acquires FileCollectorJournal lock.
    await rt.pool.use(OWNER_A, async (brain) => {
      await brain.compareAndSetCollectionCheckpoint({
        source: 'matrix-events.v1',
        expectedCursor: null,
        expectedRevision: null,
        nextCursor: 'warm-c1',
      });
    });

    // While ON and warm, a competing FileCollectorJournal cannot steal the lock.
    const competing1 = new FileCollectorJournal({ principal: OWNER_A, stateDir });
    await assert.rejects(competing1.open(), (err) => err?.code === 'journal_unavailable');

    // An entire Off/On transition can happen between polls. The first read
    // of the new revision must relinquish the old lock even if still On.
    revision += 2;
    assert.deepEqual(await rt.control.read(OWNER_A), { state: 'on', revision });
    await competing1.open();
    await competing1.close();
    await assert.rejects(rt.pool.use(OWNER_A, async (_brain, signal) => {
      revision += 2;
      await rt.control.read(OWNER_A);
      assert.equal(signal.aborted, true);
    }), { code: 'aborted' });

    // Force retirement with a durable cursor containing an owed withdrawal.
    const cursor = JSON.stringify({ withdrawals: [{ roomId: '!owed:example' }], discovery: 'sync-2' });
    await rt.pool.use(OWNER_A, async (brain) => {
      await brain.compareAndSetCollectionCheckpoint({
        source: 'matrix-events.v1', expectedCursor: 'warm-c1', expectedRevision: 1, nextCursor: cursor,
      });
      for (let i = 0; i <= 5000; i++) brain.state.objects.set(i, {});
    });
    await rt.pool.use(OWNER_A, async (brain) => {
      assert.equal(brain.state.objects.size, 0);
      assert.deepEqual(await brain.readCollectionCheckpoint('matrix-events.v1'), { cursor, revision: 2 });
    });

    // Control flips OFF -> control.read() releases the file lock immediately!
    controlState = 'off';
    assert.deepEqual(await rt.control.read(OWNER_A), { state: 'off', revision: 1 });
    const competing2 = new FileCollectorJournal({ principal: OWNER_A, stateDir });
    await competing2.open();
    assert.deepEqual(await competing2.readCollectionCheckpoint('matrix-events.v1'), { cursor, revision: 2 });
    await competing2.close();

    // Control flips back ON -> pool reopens cleanly and reads the persisted checkpoint.
    controlState = 'on';
    const cp = await rt.pool.use(OWNER_A, async (brain) => brain.readCollectionCheckpoint('matrix-events.v1'));
    assert.deepEqual(cp, { cursor, revision: 2 });

    // Abort signal forwarded to control.read().
    const ac = new AbortController();
    ac.abort();
    await assert.rejects(rt.control.read(OWNER_A, { signal: ac.signal }), (err) => err?.code === 'aborted');

    // journal_unavailable inside pool.use() evicts the entry so a subsequent cycle reopens cleanly.
    await assert.rejects(
      rt.pool.use(OWNER_A, async () => { throw Object.assign(new Error('disk'), { code: 'journal_unavailable' }); }),
      (err) => err?.code === 'journal_unavailable',
    );
    const competing3 = new FileCollectorJournal({ principal: OWNER_A, stateDir });
    await competing3.open();
    await competing3.close();
  } finally {
    await rt.close();
    await rm(workDir, { recursive: true, force: true });
  }

  // 2) Postgres collector runtime: off on control.read() without NOTIFY retires open journal,
  //    and journal_unavailable inside pool.use() retires the broken entry for fresh reopen.
  const dir = await realpath(await mkdtemp(join(tmpdir(), 'pg-daemon-hygiene-')));
  const root = join(dir, 'root');
  await mkdir(root, { mode: 0o700 });
  await chmod(root, 0o700);
  const cfgPath = join(dir, 'runtime.json');
  await writeFile(cfgPath, JSON.stringify({
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://atum:pass@127.0.0.1:55322/control',
    accounts: {
      [OWNER_A]: { databaseUrl: 'postgres://atum:pass@127.0.0.1:55322/acct_a' },
    },
  }), { mode: 0o600 });
  await chmod(cfgPath, 0o600);

  let pgState = { state: 'on', revision: 1 };
  let journalOpens = 0;
  let journalCloses = 0;
  let blockedRead;
  const pgRt = await createPostgresCollectorRuntime(cfgPath, {
    controlFactory: () => ({
      async open() {},
      subscribe() { return () => {}; },
      async read() { return { ...pgState }; },
      async close() {},
    }),
    journalFactory: () => {
      const mem = memoryJournalDouble();
      return {
        open: async () => { journalOpens += 1; return mem.open(); },
        assertAvailable: () => mem.assertAvailable(),
        append: (recs) => mem.append(recs),
        readCollectionCheckpoint: (src) => blockedRead?.promise ?? mem.readCollectionCheckpoint(src),
        interrupt: () => blockedRead?.reject(new Error('interrupted')),
        compareAndSetCollectionCheckpoint: (c) => mem.compareAndSetCollectionCheckpoint(c),
        close: async () => { journalCloses += 1; await mem.close(); },
      };
    },
  });
  try {
    await pgRt.pool.use(OWNER_A, async () => undefined);
    assert.equal(journalOpens, 1);
    assert.equal(journalCloses, 0);

    // Control turns off without NOTIFY -> control.read() retires the open journal immediately.
    pgState = { state: 'off', revision: 2 };
    assert.deepEqual(await pgRt.control.read(OWNER_A), { state: 'off', revision: 2 });
    assert.equal(journalCloses, 1);

    // Control turns back on -> fresh journal opens.
    pgState = { state: 'on', revision: 3 };
    await pgRt.pool.use(OWNER_A, async () => undefined);
    assert.equal(journalOpens, 2);

    // journal_unavailable inside pool.use() retires the broken entry; next cycle opens fresh #3.
    await assert.rejects(
      pgRt.pool.use(OWNER_A, async () => { throw Object.assign(new Error('pg_drop'), { code: 'journal_unavailable' }); }),
      (err) => err?.code === 'journal_unavailable',
    );
    await pgRt.pool.use(OWNER_A, async () => undefined);
    assert.equal(journalOpens, 3);
    assert.equal(journalCloses, 2);

    const cancel = new AbortController();
    await assert.rejects(pgRt.pool.use(OWNER_A, async (brain) => {
      blockedRead = Promise.withResolvers();
      const read = brain.readCollectionCheckpoint('matrix-events.v1');
      queueMicrotask(() => cancel.abort());
      await read;
    }, { signal: cancel.signal }), /interrupted/);
  } finally {
    await pgRt.close();
    await rm(dir, { recursive: true, force: true });
  }
  assert.equal(journalCloses, 3);
});

test('CLI with managed checkpoints reconciles disabled owners without legacy HTTP credentials', async t => {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'pg-collector-cli-')));
  t.after(() => rm(root, { recursive: true, force: true }));
  const cfg = join(root, 'runtime.json');
  const service = join(root, 'brain.json');
  await writeFile(cfg, JSON.stringify({
    version: 1, root, controlDatabaseUrl: 'postgres://atum:pass@127.0.0.1:55322/control',
    accounts: { [OWNER_A]: { databaseUrl: 'postgres://atum:pass@127.0.0.1:55322/acct' } },
  }), { mode: 0o600 });
  await writeFile(service, JSON.stringify({ matrix: { owner: OWNER_A, enabled: true } }), { mode: 0o600 });
  const reconciled = [];
  const runtime = await createStandaloneCollectorRuntime({
    ATUM_MANAGED_BRAIN_CONFIG: cfg, ATUM_MATRIX_BRAIN_CONFIG: service,
  }, {
    controlFactory: () => ({ ...fakeControlPort({ state: 'forgotten', revision: 7 }), async open() {}, async close() {} }),
    cliControl: async owner => { reconciled.push(owner); },
  });
  t.after(() => runtime.close());
  await assert.rejects(runtime.control.read(OWNER_B), { code: 'owner_not_bound' });
  assert.equal((await runtime.control.read(OWNER_A)).state, 'forgotten');
  assert.deepEqual(reconciled, [OWNER_A]);
});
