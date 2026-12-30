import assert from 'node:assert/strict';
import { chmod, mkdir, mkdtemp, realpath, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { ErasureJournal, createConfiguredRuntime, readRuntimeConfig, withdrawForgottenJournal } from '../src/knowledge-erasure.mjs';
import { ProviderError, principalId } from '../src/privacy.mjs';
import { ROOM_KINDS, matrixEnvelope, matrixSuppression } from '../src/matrix-ingest.mjs';

const OWNER = '00000000-0000-4000-8000-000000000010';
const WITHDRAWAL_ID = '00000000-0000-4000-8000-000000000099';

async function tempRoot(t) {
  const raw = await mkdtemp(join(tmpdir(), 'drive-brain-erasure-'));
  const dir = await realpath(raw);
  await chmod(dir, 0o700);
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

test('relocated readRuntimeConfig enforces private permissions, distinct DBs, and rejects symlinks', async t => {
  const dir = await tempRoot(t);
  const root = join(dir, 'root');
  await mkdir(root, { mode: 0o700 });
  await chmod(root, 0o700);
  const cfgPath = join(dir, 'config.json');
  const valid = {
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://control@localhost:55322/control_db',
    accounts: {
      [OWNER]: { databaseUrl: 'postgres://brain@localhost:55322/brain_a' },
    },
  };
  await writeFile(cfgPath, JSON.stringify(valid), { mode: 0o600 });
  await chmod(cfgPath, 0o600);
  const parsed = await readRuntimeConfig(cfgPath);
  assert.equal(parsed.root, root);
  assert.equal(parsed.accounts[OWNER].databaseUrl, valid.accounts[OWNER].databaseUrl);

  const linkPath = join(dir, 'link.json');
  await symlink(cfgPath, linkPath);
  await assert.rejects(readRuntimeConfig(linkPath), err => err instanceof ProviderError && err.code === 'memory_configuration');

  // Shared database between control and account is rejected.
  const sharedPath = join(dir, 'shared.json');
  await writeFile(sharedPath, JSON.stringify({
    ...valid,
    accounts: { [OWNER]: { databaseUrl: valid.controlDatabaseUrl } },
  }), { mode: 0o600 });
  await chmod(sharedPath, 0o600);
  await assert.rejects(readRuntimeConfig(sharedPath), err => err instanceof ProviderError && err.code === 'memory_configuration');
});

test('relocated withdrawForgottenJournal and createConfiguredRuntime are idempotent and erase account dirs', async t => {
  const dir = await tempRoot(t);
  const root = join(dir, 'root');
  await mkdir(root, { mode: 0o700 });
  await chmod(root, 0o700);
  const ownerDir = join(root, OWNER);
  await mkdir(ownerDir, { mode: 0o700 });
  await writeFile(join(ownerDir, 'account.json'), JSON.stringify({ principal: OWNER }), { mode: 0o600 });
  const cfgPath = join(dir, 'config.json');
  await writeFile(cfgPath, JSON.stringify({
    version: 1,
    root,
    controlDatabaseUrl: 'postgres://control@localhost/control_db',
    accounts: { [OWNER]: { databaseUrl: 'postgres://brain@localhost/brain_a' } },
  }), { mode: 0o600 });
  await chmod(cfgPath, 0o600);

  const records = [];
  const journalFactory = () => ({
    async open() { return structuredClone(records); },
    async append(batch) { records.push(...structuredClone(batch)); },
    async close() {},
  });
  const state = { owner: OWNER, state: 'forgotten', revision: 2, withdrawalId: WITHDRAWAL_ID, forgottenAt: 1_792_483_200_000 };
  const runtime = await createConfiguredRuntime(cfgPath, {
    controlFactory: () => ({
      async open() {},
      async read() { return state; },
      async set() { return state; },
      async close() {},
    }),
    journalFactory,
  });
  try {
    const first = await runtime.pool.setMemory(OWNER, 'forget');
    assert.equal(first.cleanup.journal, 'withdrawn');
    assert.equal(first.cleanup.files, 'removed');
    assert.equal(records.length, 1);

    // Replay is idempotent: no duplicate withdrawal record appended and missing dir is absent.
    const second = await runtime.pool.setMemory(OWNER, 'forget');
    assert.equal(second.cleanup.journal, 'withdrawn');
    assert.equal(second.cleanup.files, 'absent');
    assert.equal(records.length, 1);

    // Non-forget actions are rejected by erasure-only runtime.
    await assert.rejects(runtime.pool.setMemory(OWNER, 'on'), err => err instanceof ProviderError && err.code === 'invalid_state');
  } finally {
    await runtime.close();
  }

  // Direct replay check on withdrawForgottenJournal.
  await withdrawForgottenJournal(journalFactory(), state);
  assert.equal(records.length, 1);
});

test('relocated privacy and matrix-ingest helpers enforce principal validation and envelope/suppression contracts', () => {
  assert.equal(principalId(OWNER), OWNER);
  assert.throws(() => principalId('not-a-uuid'), err => err instanceof ProviderError && err.code === 'invalid_principal');
  assert.equal(ROOM_KINDS.person, 'human_dm');

  const envelope = matrixEnvelope(OWNER, {
    event: {
      event_id: '$ev1',
      type: 'm.room.message',
      sender: '@owner:matrix.test',
      origin_server_ts: 1_792_483_200_000,
      content: { msgtype: 'm.text', body: 'relocated helper check' },
    },
  }, {
    action: 'ingest',
    roomId: '!room:matrix.test',
    roomKind: 'person',
    revision: 1,
    observedTime: 1_792_483_200_100,
    authorKind: 'owner',
    policyEpoch: 1,
    visibility: 'joined',
    accountFence: false,
    googleDerived: false,
  });
  assert.equal(envelope.contract, 'atum.awareness/1');
  assert.equal(envelope.source.kind, 'human_dm');

  const withdrawal = matrixSuppression(OWNER, {
    action: 'suppress',
    roomId: '!room:matrix.test',
    roomKind: 'person',
    cause: 'left',
    policyEpoch: 1,
    occurredAt: 1_792_483_201_000,
  });
  assert.equal(withdrawal.reason, 'left_room');
  assert.equal(withdrawal.scope.kind, 'source');
});

test('ErasureJournal configures lock_timeout and statement_timeout matching PostgresCollectorJournal', async () => {
  const captured = [];
  const fakePostgres = (url, opts) => {
    captured.push({ url, opts });
    return {
      async reserve() { throw Error('connect_blocked'); },
      async end() {},
    };
  };
  const journal = new ErasureJournal({
    principal: OWNER,
    databaseUrl: 'postgres://brain@localhost:55322/brain_a',
    postgresImpl: fakePostgres,
  });
  await journal.close();

  assert.equal(captured.length, 1);
  assert.equal(captured[0].opts.max, 1);
  assert.equal(captured[0].opts.connect_timeout, 10);
  assert.deepEqual(captured[0].opts.connection, {
    lock_timeout: 2_000,
    statement_timeout: 10_000,
  });
});
