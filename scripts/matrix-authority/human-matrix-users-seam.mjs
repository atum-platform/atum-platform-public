#!/usr/bin/env node
// Disposable loopback proof for migration 0177: native alias HTTP -> the real Matrix domain
// handler and alias directory -> a synthetic MAS -> service-role SQL. The directory flow runs
// in one transaction that is rolled back, because alias rows are permanent tombstones. A
// second part races two real transactions recording one Matrix ID, then removes the one
// person it committed, so only inactive fixture identities and their permanent alias tombstones remain until the disposable DB is removed.
//
//   ATUM_HUMAN_USERS_PROOF_DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:55322/postgres \
//   node --experimental-strip-types scripts/matrix-authority/human-matrix-users-seam.mjs
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import pg from 'pg';
import { matrixDomainHandler } from '../../apps/shell/src/lib/matrix-authority.ts';
import { matrixAliasDirectory } from '../../apps/shell/src/lib/matrix-alias-directory.ts';
import { backfillHumanMatrixUsers, pgRpc } from './human-matrix-users-backfill.mjs';

const url = process.env.ATUM_HUMAN_USERS_PROOF_DATABASE_URL;
assert.ok(url, 'Explicitly disposable ATUM_HUMAN_USERS_PROOF_DATABASE_URL required');
assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(new URL(url).hostname), 'loopback proof only');

const nonce = randomUUID().replaceAll('-', '');
const issuer = `https://human-users-seam.invalid/${nonce}/`;
const person = (name) => ({
  token: `token-${name}-${nonce}`,
  subject: `${name.toUpperCase()}${nonce.toUpperCase()}`.slice(0, 26),
  handle: `${name}_${nonce.slice(0, 8)}`,
  matrixUser: `@user-${randomUUID().replaceAll('-', '')}:people-proof.invalid`,
  principal: '',
});
const ann = person('ann'), bob = person('bob'), cai = person('cai');
const byToken = new Map([ann, bob, cai].map(p => [p.token, p]));
const bySubject = new Map([ann, bob, cai].map(p => [p.subject, p]));
const masReads = [];
const mas = {
  async introspect(token) {
    const p = byToken.get(token);
    return { active: Boolean(p), sub: p?.subject, client_id: 'native', token_type: 'access_token', scope: 'openid',
      nbf: Date.now() / 1000 - 10, exp: Date.now() / 1000 + 600 };
  },
  async userMatrixId(binding) {
    masReads.push(binding.masUser);
    assert.equal(binding.issuer, issuer, 'only the configured issuer is read');
    const p = bySubject.get(binding.masUser);
    if (!p) throw new Error('unknown MAS user');
    return p.matrixUser;
  },
  async userStatus() { throw new Error('the directory never reads participant status'); },
  async session() { throw new Error('the directory never opens MAS sessions'); },
  async agentUser() { throw new Error('the directory never provisions agents'); },
};

const db = new pg.Client({ connectionString: url, statement_timeout: 10_000 });
await db.connect();
try {
  await db.query('begin');
  await db.query('set local role service_role');
  const rpc = pgRpc(db, { isolated: true });
  const handle = matrixDomainHandler({ issuer, nativeClientId: 'native' }, mas, rpc,
    undefined, undefined, undefined, undefined, () => {}, undefined, undefined, undefined, undefined, undefined, undefined,
    matrixAliasDirectory(rpc));
  const call = async (p, path, resource) => {
    const response = await handle(new Request(`https://api.example/api/matrix/v1${path}`,
      { headers: { authorization: `Bearer ${p.token}` } }), resource);
    return { status: response.status, body: await response.json() };
  };
  const lookup = (who, target) => call(who, `/aliases/lookup?handle=${target.handle}`, { kind: 'alias', action: 'lookup' });

  // Each person's principal is resolved by SQL from their MAS identity; /me records nothing.
  for (const p of [ann, bob, cai]) {
    const me = await call(p, '/me', 'me');
    assert.equal(me.status, 200);
    p.principal = me.body.principal;
  }
  assert.deepEqual(masReads, [], 'signing in to /me alone never reads MAS');
  // An operator gives each a handle (claims stay closed; no policy changes in this proof).
  for (const p of [ann, bob, cai]) {
    await rpc('alias_operator_assign', { p_operator: 'op:human-users-seam', p_handle: p.handle, p_target: p.principal,
      p_expected_generation: 0, p_reason: 'human users seam', p_exception: false, p_request: randomUUID() });
  }

  // Ann finds Bob, who has not used Atum since: no ID yet. Ann's own ID is recorded.
  let found = await lookup(ann, bob);
  assert.equal(found.status, 200);
  assert.deepEqual(found.body, { handle: bob.handle, state: 'assigned', principal: bob.principal, kind: 'human',
    generation: 1, matrixUser: null });
  assert.deepEqual(masReads, [ann.subject], 'a lookup reads only the caller\'s own MAS account');

  // Bob opens his handle settings: his own ID is recorded from MAS.
  const current = await call(bob, '/aliases/current', { kind: 'alias', action: 'current' });
  assert.deepEqual(current, { status: 200, body: { handle: bob.handle, generation: 1 } });

  // Now each can message the other.
  found = await lookup(ann, bob);
  assert.equal(found.body.matrixUser, bob.matrixUser);
  found = await lookup(bob, ann);
  assert.equal(found.body.matrixUser, ann.matrixUser);
  assert.deepEqual(masReads, [ann.subject, bob.subject], 'each person\'s MAS account is read once');

  // Cai never came back: the operator backfill finds and records exactly Cai.
  const dry = await backfillHumanMatrixUsers({ rpc, userMatrixId: b => mas.userMatrixId(b), issuer });
  assert.deepEqual(dry, { pending: 1, recorded: 0, failed: [] });
  const applied = await backfillHumanMatrixUsers({ rpc, userMatrixId: b => mas.userMatrixId(b), issuer, apply: true });
  assert.deepEqual(applied, { pending: 1, recorded: 1, failed: [] });
  assert.deepEqual(await backfillHumanMatrixUsers({ rpc, userMatrixId: b => mas.userMatrixId(b), issuer }),
    { pending: 0, recorded: 0, failed: [] });
  found = await lookup(ann, cai);
  assert.equal(found.body.matrixUser, cai.matrixUser);

  // A suspended person's handle reveals no principal and no ID.
  await db.query('update atum.principals set state = $1 where id = $2', ['suspended', cai.principal]);
  found = await lookup(ann, cai);
  assert.deepEqual(found, { status: 200, body: { handle: cai.handle, state: 'unavailable' } });

  // Someone who spends their lookup budget (G4-14) is told how long to wait, and learns
  // nothing about the handle. Both windows are filled, so the proof never straddles one.
  await db.query(`insert into atum.rate_limits (bucket, window_start, count)
      select $1, to_timestamp((floor(extract(epoch from clock_timestamp()) / 600) + w) * 600), 30 from generate_series(0, 1) w
      on conflict (bucket, window_start) do update set count = excluded.count`, [`alias-directory-lookup-600:${bob.principal}`]);
  const limited = await handle(new Request(`https://api.example/api/matrix/v1/aliases/lookup?handle=${ann.handle}`,
    { headers: { authorization: `Bearer ${bob.token}` } }), { kind: 'alias', action: 'lookup' });
  assert.equal(limited.status, 429);
  const retryAfter = Number(limited.headers.get('retry-after'));
  assert.ok(Number.isSafeInteger(retryAfter) && retryAfter >= 1 && retryAfter <= 600, 'Retry-After names the seconds left');
  assert.deepEqual(await limited.json(), { error: 'matrix_429' });
  assert.equal((await lookup(ann, bob)).status, 200, 'the limit is per owner: another person still finds people');
} finally {
  await db.query('rollback').catch(() => {});
  await db.end();
}

// Two people recording one Matrix ID at once: the second waits on that ID's own lock, then
// finds the first's committed record and is refused (PT409), never the unique index (23505).
async function concurrentRecordProof() {
  const raceIssuer = `https://human-users-race.invalid/${nonce}/`;
  const matrixUser = `@user-${randomUUID().replaceAll('-', '')}:people-proof.invalid`;
  const [control, first, second] = await Promise.all([0, 1, 2].map(async () => {
    const client = new pg.Client({ connectionString: url, statement_timeout: 15_000 });
    await client.connect();
    return client;
  }));
  const record = async (client, subject) => {
    await client.query('begin');
    await client.query('set local role service_role');
    const owner = (await client.query('select atum.matrix_resolve_principal(p_issuer => $1, p_subject => $2) as r',
      [raceIssuer, subject])).rows[0].r;
    return (await client.query(`select atum.matrix_human_user_record(p_owner => $1, p_issuer => $2, p_mas_user => $3,
      p_matrix_user => $4) as r`, [owner.principal, raceIssuer, subject, matrixUser])).rows[0].r;
  };
  try {
    assert.deepEqual(await record(first, `RACEA${nonce.toUpperCase()}`), { matrixUser, replayed: false });
    const refused = record(second, `RACEB${nonce.toUpperCase()}`).then(() => null, (error) => error);
    let waiting;
    for (const deadline = Date.now() + 5000; Date.now() < deadline;) {
      waiting = (await control.query('select wait_event_type, wait_event from pg_stat_activity where pid = $1',
        [second.processID])).rows[0];
      if (waiting?.wait_event_type === 'Lock') break;
      await new Promise((resolve) => setTimeout(resolve, 20));
    }
    assert.deepEqual(waiting, { wait_event_type: 'Lock', wait_event: 'advisory' },
      'the second recording waits on the Matrix ID\'s lock, before its checks and the unique index');
    await first.query('commit');
    const error = await refused;
    assert.equal(error?.code, 'PT409', `the second person is refused as a conflict, not ${error?.code ?? 'recorded'}`);
    assert.equal(error.message, 'matrix_conflict');
  } finally {
    await Promise.all([first, second].map((client) => client.query('rollback').catch(() => {})));
    const people = (await control.query('select principal from atum.principal_identities where issuer = $1', [raceIssuer]))
      .rows.map((row) => row.principal);
    await control.query('delete from atum_private.human_matrix_users where issuer = $1', [raceIssuer]);
    await control.query('delete from atum.principal_identities where issuer = $1', [raceIssuer]);
    await control.query("update atum.principals set state='suspended' where id = any($1::uuid[])", [people]);
    await Promise.all([control, first, second].map((client) => client.end()));
  }
}
await concurrentRecordProof();

console.log(`HUMAN_MATRIX_USERS_SEAM_OK people=3 recorded=3 mas_reads=${masReads.length} limited=429 race=PT409`);
