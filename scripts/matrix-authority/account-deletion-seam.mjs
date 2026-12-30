#!/usr/bin/env node
// Disposable loopback proof for migration 0561 (spec/account-deletion/v1): the real Shell deletion
// handlers -> a synthetic MAS introspection -> a real RS256 ID token checked against a JWKS served
// through the real discovery pinning -> service-role SQL. Part 1 runs in one transaction that is
// rolled back. Part 2 is two real sessions: A holds the person's principal row while B's POST waits
// for it, and the nonce (then the ID token's exp) expires meanwhile; B must answer reauth_required and
// the account must stay active. Two concurrent same-key POSTs then prove that exactly one
// request and ten steps commit, and that only the replacement receipt token can be used.
//
//   ATUM_ACCOUNT_DELETION_PROOF_DATABASE_URL=postgresql://postgres@127.0.0.1:55543/postgres \
//   node --experimental-strip-types scripts/matrix-authority/account-deletion-seam.mjs
import assert from 'node:assert/strict';
import { createHash, generateKeyPairSync, randomUUID, sign } from 'node:crypto';
import pg from 'pg';
import { accountDeletionHandler, accountDeletionProgressHandler } from '../../apps/shell/src/lib/account-deletion.ts';
import { masJwks, verifyMasIdToken } from '../../apps/shell/src/lib/mas-id-token.ts';
import { pgRpc } from './human-matrix-users-backfill.mjs';

const url = process.env.ATUM_ACCOUNT_DELETION_PROOF_DATABASE_URL;
assert.ok(url, 'Explicitly disposable ATUM_ACCOUNT_DELETION_PROOF_DATABASE_URL required');
const host = new URL(url).hostname;
assert.ok(host === '127.0.0.1' || host === 'localhost', 'loopback databases only');

const ISSUER = 'https://mas.deletion-seam.test/';
const PHONE = '01JPHNDXPQ7R8S9T0V2W3X4Y5Z';
const SUBJECT = '01JSEAMSUBJECT000000000000';
const { publicKey, privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
const stranger = generateKeyPairSync('rsa', { modulusLength: 2048 });
const keys = { keys: [{ ...publicKey.export({ format: 'jwk' }), kid: 'seam-1', alg: 'RS256', use: 'sig' }] };
const jwks = masJwks(ISSUER, { fetch: async (target) => new Response(JSON.stringify(String(target).endsWith('openid-configuration')
  ? { issuer: ISSUER, jwks_uri: `${ISSUER}oauth2/keys.json` } : keys), { status: 200 }) });
const b64 = (value) => Buffer.from(JSON.stringify(value)).toString('base64url');
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const nextSecond = () => sleep(1020 - Date.now() % 1000);
function idToken(nonce, key = privateKey, overrides = {}, sub = SUBJECT) {
  const now = Math.floor(Date.now() / 1000);
  const input = `${b64({ alg: 'RS256', kid: 'seam-1', typ: 'JWT' })}.${b64({ iss: ISSUER, aud: PHONE, sub, nonce,
    auth_time: now, iat: now, exp: now + 3600, ...overrides })}`;
  return `${input}.${sign('sha256', Buffer.from(input), key).toString('base64url')}`;
}

const client = new pg.Client({ connectionString: url });
await client.connect();
await client.query('begin');
try {
  const rpc = pgRpc(client, { isolated: true });
  await client.query('select atum.matrix_resolve_principal_named($1,$2,$3)', [ISSUER, SUBJECT, 'Seam Person']);
  let locked = false;
  const mas = { introspect: async (token) => {
    if (locked || token !== 'seam-domain-token') return { active: false };
    return { active: true, client_id: PHONE, token_type: 'access_token', sub: SUBJECT, scope: 'openid',
      exp: Date.now() / 1000 + 600, nbf: Date.now() / 1000 - 5 };
  } };
  const handle = accountDeletionHandler({ config: { issuer: ISSUER, nativeClientId: '01JNATIVEMACCLIENT00000000', iosDomainClientId: PHONE },
    mas, rpc, enabled: () => true, verifyIdToken: (jws) => verifyMasIdToken(jws, jwks),
    fenceMatrix: async (issuer, subject) => {
      assert.deepEqual([issuer, subject], [ISSUER, SUBJECT]);
      locked = true;
    },
    drainDrive: async () => {} });
  const progress = accountDeletionProgressHandler({ rpc, enabled: () => true,
    consume: async () => ({ allowed: true, retryAfterSeconds: 1 }), source: () => 'seam' });
  const route = 'https://api.atum.test/api/matrix/v1/account/deletion';
  const auth = { authorization: 'Bearer seam-domain-token' };
  const post = (body, headers = auth) => handle(new Request(route, { method: 'POST', headers: { ...headers, 'content-type': 'application/json' },
    body: JSON.stringify(body) }));
  const read = (id, token) => progress(new Request(`https://api.atum.test/api/public/v1/account-deletion/${id}`,
    { headers: { 'atum-deletion-status': token } }), id);

  const status = await handle(new Request(route, { headers: auth }));
  assert.equal(status.status, 200);
  const view = await status.json();
  assert.equal(view.state, 'none');
  assert.match(view.reauthNonce, /^[A-Za-z0-9_-]{43}$/u);
  await nextSecond();

  const missing = await post({ confirmation: 'delete_account', idempotencyKey: 'seam-key' });
  assert.deepEqual([missing.status, await missing.json()], [401, { error: 'matrix_401', details: { reason: 'reauth_required' } }]);

  const forged = await post({ confirmation: 'delete_account', reauthIdToken: idToken(view.reauthNonce, stranger.privateKey),
    idempotencyKey: 'seam-key' });
  assert.deepEqual([forged.status, await forged.json()], [401, { error: 'matrix_401', details: { reason: 'reauth_required' } }]);
  const stale = await post({ confirmation: 'delete_account', reauthIdToken: idToken(view.reauthNonce, privateKey,
    { auth_time: Math.floor(Date.now() / 1000) - 400 }), idempotencyKey: 'seam-key' });
  assert.equal(stale.status, 401, 'a stale stock MAS auth_time is refused');
  const sameSecond = await post({ confirmation: 'delete_account', reauthIdToken: idToken(view.reauthNonce, privateKey,
    { auth_time: Math.floor(view.reauthNonceExpiresAt / 1000) - 600 }), idempotencyKey: 'seam-key' });
  assert.equal(sameSecond.status, 401, 'the stock MAS auth_time must be after the nonce issuance second');
  const missingTime = await post({ confirmation: 'delete_account', reauthIdToken: idToken(view.reauthNonce, privateKey,
    { auth_time: undefined }), idempotencyKey: 'seam-key' });
  assert.equal(missingTime.status, 401, 'a missing stock MAS auth_time is refused');

  const body = { confirmation: 'delete_account', reauthIdToken: idToken(view.reauthNonce), idempotencyKey: 'seam-key' };
  const lockFailure = accountDeletionHandler({ config: { issuer: ISSUER, nativeClientId: PHONE },
    mas, rpc, enabled: () => true, verifyIdToken: (jws) => verifyMasIdToken(jws, jwks),
    fenceMatrix: async () => { locked = true; throw new Error('ambiguous lock'); }, drainDrive: async () => {} });
  const firstAttempt = await lockFailure(new Request(route, { method: 'POST', headers: { ...auth, 'content-type': 'application/json' },
    body: JSON.stringify(body) }));
  assert.equal(firstAttempt.status, 503, 'an ambiguous lock does not yield a receipt');
  const accepted = await post(body);
  assert.equal(accepted.status, 202, 'the exact POST recovers and completes the external fences');
  const first = await accepted.json();
  assert.equal(first.state, 'in_progress');

  const domain = await client.query("select atum.matrix_identity_handle($1,$2) r", [ISSUER, SUBJECT]);
  assert.equal(domain.rows[0].r, null, 'the domain identity probe observes the fence');

  const replay = await post(body);
  assert.equal(replay.status, 202);
  const second = await replay.json();
  assert.equal(second.requestId, first.requestId);
  assert.equal(second.completesBy, first.completesBy);
  assert.ok(second.statusToken !== first.statusToken, 'the receipt token rotated');
  const another = await post({ ...body, idempotencyKey: 'seam-key-2' });
  assert.equal(another.status, 401, 'inactive bearer with a different key cannot use the receipt path');
  assert.equal((await post(body, { authorization: 'Bearer unrelated-token' })).status, 401);

  const live = await read(first.requestId, second.statusToken);
  assert.equal(live.status, 200);
  const steps = await live.json();
  assert.equal(steps.state, 'in_progress');
  assert.equal(steps.steps.length, 10);
  assert.equal((await read(first.requestId, first.statusToken)).status, 404, 'a replay retires the earlier status token');

  const after = await handle(new Request(route, { headers: auth }));
  assert.equal(after.status, 401);
  console.log('ACCOUNT_DELETION_SEAM_OK');
} finally {
  await client.query('rollback');
  await client.end();
}

// ── Part 2: a POST queued behind another transaction validates at the time it holds its locks ──
const RACER = '01JSEAMRACER00000000000000';
const holder = new pg.Client({ connectionString: url });
const caller = new pg.Client({ connectionString: url });
const peer = new pg.Client({ connectionString: url });
await Promise.all([holder.connect(), caller.connect(), peer.connect()]);
let principal;
try {
  principal = (await caller.query('select (atum.matrix_resolve_principal_named($1,$2,$3)->>$4)::uuid p',
    [ISSUER, RACER, 'Seam Racer', 'principal'])).rows[0].p;
  // Autocommit service-role calls, as PostgREST makes them: each RPC is its own transaction.
  const handlerFor = (db) => accountDeletionHandler({ config: { issuer: ISSUER, nativeClientId: '01JNATIVEMACCLIENT00000000', iosDomainClientId: PHONE },
    mas: { introspect: async () => ({ active: true, client_id: PHONE, token_type: 'access_token', sub: RACER, scope: 'openid',
      exp: Date.now() / 1000 + 600, nbf: Date.now() / 1000 - 5 }) },
    rpc: pgRpc(db), enabled: () => true, verifyIdToken: (jws) => verifyMasIdToken(jws, jwks),
    fenceMatrix: async () => {}, drainDrive: async () => {} });
  const handle = handlerFor(caller);
  const route = 'https://api.atum.test/api/matrix/v1/account/deletion';
  const auth = { authorization: 'Bearer seam-racer-token' };
  const post = (handler, body) => handler(new Request(route, {
    method: 'POST', headers: { ...auth, 'content-type': 'application/json' }, body: JSON.stringify(body),
  }));
  const nonceOf = async () => (await (await handle(new Request(route, { headers: auth }))).json()).reauthNonce;
  const callerPid = (await caller.query('select pg_backend_pid() p')).rows[0].p;

  async function queuedBehindLock(label, body, expireAfterMs) {
    await holder.query('begin');
    await holder.query('select 1 from atum.principals where id=$1 for update', [principal]);
    const started = Date.now();
    const pending = post(handle, body);
    // B really waits on A's row lock, not on anything else.
    let waiting = false;
    for (let i = 0; i < 100 && !waiting; i += 1) {
      await sleep(50);
      waiting = (await holder.query("select wait_event_type='Lock' w from pg_stat_activity where pid=$1", [callerPid])).rows[0]?.w === true;
    }
    assert.ok(waiting, `${label}: the POST is queued behind the principal row lock`);
    await sleep(Math.max(0, expireAfterMs - (Date.now() - started)));
    await holder.query('rollback');
    const response = await pending;
    assert.deepEqual([response.status, await response.json()], [401, { error: 'matrix_401', details: { reason: 'reauth_required' } }],
      `${label}: validated after the wait, so the expiry counts`);
    const state = (await holder.query('select state from atum.principals where id=$1', [principal])).rows[0].state;
    assert.equal(state, 'active', `${label}: nothing was fenced`);
    assert.equal((await holder.query('select count(*)::int n from atum_private.account_deletion_requests where principal=$1',
      [principal])).rows[0].n, 0, `${label}: no request was written`);
    return Date.now() - started;
  }

  // a) the nonce expires while the POST waits. Test-only: this nonce's expiry is shortened to two
  //    seconds by a direct update; the production rule (ten minutes) is unchanged.
  const nonceA = await nonceOf();
  await nextSecond();
  await caller.query("update atum_private.account_deletion_reauth_nonces set expires_at=clock_timestamp()+interval '2 seconds' where nonce_hash=encode(sha256(convert_to($1,'UTF8')),'hex')", [nonceA]);
  const waitedA = await queuedBehindLock('expired nonce',
    { confirmation: 'delete_account', reauthIdToken: idToken(nonceA, privateKey, {}, RACER), idempotencyKey: 'race-a' }, 3500);
  assert.equal((await holder.query("select consumed_at from atum_private.account_deletion_reauth_nonces where nonce_hash=encode(sha256(convert_to($1,'UTF8')),'hex')",
    [nonceA])).rows[0].consumed_at, null, 'expired nonce: not consumed');

  // b) the ID token's exp passes while the POST waits (a fresh ten-minute nonce; exp two seconds out).
  const nonceB = await nonceOf();
  await nextSecond();
  const waitedB = await queuedBehindLock('expired ID token', { confirmation: 'delete_account',
    reauthIdToken: idToken(nonceB, privateKey, { exp: Math.floor(Date.now() / 1000) + 2 }, RACER), idempotencyKey: 'race-b' }, 3500);

  console.log(`ACCOUNT_DELETION_LOCK_WAIT_OK expired_nonce_waited_ms=${waitedA} expired_token_waited_ms=${waitedB}`);

  const nonceC = await nonceOf();
  await nextSecond();
  const body = { confirmation: 'delete_account', reauthIdToken: idToken(nonceC, privateKey, {}, RACER), idempotencyKey: 'race-c' };
  const peerPid = (await peer.query('select pg_backend_pid() p')).rows[0].p;
  await holder.query('begin');
  await holder.query('select 1 from atum.principals where id=$1 for update', [principal]);
  const responses = Promise.all([post(handle, body), post(handlerFor(peer), body)]);
  let waiting = 0;
  for (let i = 0; i < 60 && waiting < 2; i += 1) {
    waiting = (await holder.query("select count(*)::int n from pg_stat_activity where pid=any($1::int[]) and wait_event_type='Lock'",
      [[callerPid, peerPid]])).rows[0].n;
    if (waiting < 2) await sleep(25);
  }
  await holder.query('rollback');
  assert.equal(waiting, 2, 'both POSTs waited on the same principal row');
  const replies = await responses;
  assert.ok(replies.every(({ status }) => status === 202));
  const [one, two] = await Promise.all(replies.map((reply) => reply.json()));
  assert.equal(one.requestId, two.requestId);
  assert.equal(one.completesBy, two.completesBy);
  assert.ok(one.statusToken !== two.statusToken, 'the retry rotated the receipt token');

  const rows = await holder.query(`select r.id, p.state as principal_state,
    (select count(*)::int from atum_private.account_deletion_steps where request=r.id) as steps,
    (select count(*)::int from atum_private.account_deletion_events where request=r.id and event='fenced') as fences
    from atum_private.account_deletion_requests r join atum.principals p on p.id=r.principal where p.id=$1`, [principal]);
  assert.deepEqual(rows.rows, [{ id: one.requestId, principal_state: 'deleting', steps: 10, fences: 1 }]);
  const poll = accountDeletionProgressHandler({
    rpc: pgRpc(holder), enabled: () => true,
    consume: async () => ({ allowed: true, retryAfterSeconds: 1 }), source: () => 'seam',
  });
  const reads = await Promise.all([one, two].map(({ requestId, statusToken }) => poll(new Request(
    `https://api.atum.test/api/public/v1/account-deletion/${requestId}`, { headers: { 'atum-deletion-status': statusToken } }),
    requestId)));
  assert.deepEqual(reads.map(({ status }) => status).sort(), [200, 404], 'only one receipt token remains valid');
  console.log('ACCOUNT_DELETION_CONCURRENT_REPLAY_OK');

  // Real share-link redemption and the deletion RPC contend for the same workspace.
  for (const admitFirst of [true, false]) {
    const ownerSubject = randomUUID();
    const memberSubject = randomUUID();
    const createPrincipal = async (subject) => (await caller.query(
      "select atum.matrix_resolve_principal($1,$2)->>'principal' p", [ISSUER, subject])).rows[0].p;
    const [owner, member] = [await createPrincipal(ownerSubject), await createPrincipal(memberSubject)];
    await caller.query('insert into atum_private.company_creation_allowlist(principal,note) values($1,$2)', [owner, 'deletion race proof']);
    const company = (await caller.query(
      "select atum.company_workspace_command_v11($1,'create',null,$2)#>>'{company,id}' id",
      [owner, { requestId: randomUUID(), displayName: 'Deletion race workspace' }])).rows[0].id;
    const digest = createHash('sha256').update(company).digest('hex');
    const linkRequest = randomUUID();
    const linkCommand = 'select atum.company_invite_link_command($1,$2,$3,$4,$5,$6,$7) r';
    await caller.query(linkCommand, [owner, 'create', company, randomUUID(), linkRequest,
      { requestId: linkRequest, role: 'member' }, digest]);
    const redeemRequest = randomUUID();
    const redeem = (db) => db.query(linkCommand, [member, 'redeem', null, null, redeemRequest,
      { requestId: redeemRequest }, digest]);
    await caller.query('select atum.account_deletion_status($1,$2,$3,$4)', [ISSUER, ownerSubject, PHONE, digest]);
    await nextSecond();
    const now = Math.floor(Date.now() / 1000);
    const deletion = (db) => db.query('select atum.account_deletion_request($1,$2,$3,$4,$5,$6,$7,$8,$9) r', [
      ISSUER, ownerSubject, PHONE, 'company-race', digest, digest, false,
      { signature: 'valid', claims: { iss: ISSUER, sub: ownerSubject, aud: PHONE, nonce_hash: digest, auth_time: now, exp: now + 300 } },
      digest,
    ]);
    await holder.query('begin');
    if (admitFirst) await redeem(holder);
    else assert.equal((await deletion(holder)).rows[0].r.outcome, 'accepted');
    const pending = admitFirst ? deletion(caller) : assert.rejects(redeem(caller), { message: 'invitation_unavailable' });
    let waitingForWorkspace = false;
    for (let attempt = 0; attempt < 100 && !waitingForWorkspace; attempt++) {
      await sleep(25);
      waitingForWorkspace = (await holder.query("select wait_event_type='Lock' w from pg_stat_activity where pid=$1",
        [callerPid])).rows[0].w === true;
    }
    await holder.query('commit');
    assert.ok(waitingForWorkspace, 'the second operation waited for the workspace');
    const outcome = await pending;
    if (admitFirst) assert.deepEqual(outcome.rows[0].r, { outcome: 'deletion_blocked', blockers: ['company_owner_with_members'] });
    const membership = (await caller.query("select exists(select 1 from atum_private.company_memberships where company=$1 and member=$2 and state='active') joined",
      [company, member])).rows[0].joined;
    assert.equal(membership, admitFirst);
  }
  console.log('ACCOUNT_DELETION_COMPANY_ADMISSION_RACE_OK both_orderings=true');
} finally {
  await holder.query('rollback').catch(() => {});
  await Promise.all([holder.end(), caller.end(), peer.end()]);
}
