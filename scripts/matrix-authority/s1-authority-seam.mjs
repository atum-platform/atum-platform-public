#!/usr/bin/env node
// S1 WS-1 seam: the real route code -> real SQL (0179-0182), on a disposable loopback database.
//   1. Every spec/device-service/v1 case.enroll fixture through POST /device-services, its
//      stored/otherActive/controller-key world seeded in a rolled-back transaction, each RPC in
//      its own savepoint (as each PostgREST request is its own transaction).
//   2. The owner switch, the controller lease and the agent queue through HTTP: enqueue, take,
//      dispatched, commit, outbox and published, on committed fixture rows.
//   3. Races a single pgTAP session cannot overlap, on two connections: a commit against a lease
//      takeover (both orders), a commit against a learn on the same expected generation, and the
//      answering switch against an in-flight local claim (both orders).
// No Matrix homeserver, MAS, model gateway or production service is contacted (MAS is synthetic).
// Fixture rows carry random identifiers and are left in the disposable database.
//
//   ATUM_S1_PROOF_DATABASE_URL=postgresql://user@127.0.0.1:PORT/db \
//     node --experimental-strip-types scripts/matrix-authority/s1-authority-seam.mjs
import assert from 'node:assert/strict';
import { createHash, randomBytes, randomInt, randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import pg from 'pg';
import { credentialDigest } from '../../apps/shell/src/lib/cloud-execution-authority.ts';
import { domainRpcError } from '../../apps/shell/src/lib/domain-rpc-error.ts';
import { matrixCloudController } from '../../apps/shell/src/lib/matrix-cloud-controller.ts';
import { matrixDeviceServices } from '../../apps/shell/src/lib/device-services.ts';
import { matrixAnswering } from '../../apps/shell/src/lib/cloud-answering.ts';

const url = process.env.ATUM_S1_PROOF_DATABASE_URL;
assert.ok(url, 'Explicitly disposable ATUM_S1_PROOF_DATABASE_URL required');
assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(new URL(url).hostname), 'loopback proof only');
const db = new pg.Client({ connectionString: url, statement_timeout: 15_000 });
const second = new pg.Client({ connectionString: url, statement_timeout: 15_000 });
const spec = (pack, name) => JSON.parse(readFileSync(new URL(`../../spec/${pack}/v1/${name}`, import.meta.url), 'utf8'));
const keys = JSON.parse(readFileSync(new URL('../../spec/_tools/s1/test-public-keys.json', import.meta.url), 'utf8')).keys;
const kidOf = (spki) => createHash('sha256').update(Buffer.from(spki, 'base64url')).digest('base64url');
const spkiByKid = new Map(Object.values(keys).map((k) => [kidOf(k.publicKey), k.publicKey]));
const nonce = randomUUID().replaceAll('-', '');
const issuer = `https://s1-seam.invalid/${nonce}`;
const counts = { enrollCases: 0, http: 0, races: 0 };

// The production RPC adapter's error mapping (domain-rpc-error.ts, as matrix-domain-server.ts uses it), over pg.
function rpcOn(client, { savepoints = false } = {}) {
  return async (name, args) => {
    assert.match(name, /^[a-z_]+$/);
    const names = Object.keys(args);
    const sql = `select atum.${name}(${names.map((key, i) => `${key} => $${i + 1}`).join(',')}) r`;
    if (savepoints) await client.query('savepoint rpc');
    try {
      const result = (await client.query(sql, Object.values(args))).rows[0]?.r;
      if (savepoints) await client.query('release savepoint rpc');
      return result;
    } catch (error) {
      if (savepoints) await client.query('rollback to savepoint rpc');
      throw domainRpcError(name, { code: error.code, message: error.message, details: error.detail ?? null });
    }
  };
}
const one = async (client, sql, args = []) => (await client.query(sql, args)).rows[0]?.r;

await db.connect(); await second.connect();
try {
  // ── 1. Enrollment cases: route ES256 verification + registry rules ─────────────────
  const pack = spec('device-service', 'contract.json');
  const cases = pack.fixtures.filter((f) => f.message === 'case.enroll');
  for (const fixture of cases) {
    const c = spec('device-service', fixture.file);
    await db.query('begin');
    try {
      const owner = await one(db, 'select atum.matrix_resolve_principal($1,$2) r', [issuer, `enroll${randomUUID().replaceAll('-', '')}`]);
      const controller = randomUUID();
      await db.query('insert into atum_private.cloud_controllers(id) values($1)', [controller]);
      for (const kid of c.activeControllerKeys) {
        await db.query(`insert into atum_private.cloud_controller_signing_keys(key_id,controller,public_key,state)
          values($1,$2,decode(translate($3,'-_','+/')||repeat('=',(4-length($3)%4)%4),'base64'),'active') on conflict(key_id) do update set state='active',retired_at=null`,
        [kid, controller, spkiByKid.get(kid)]);
      }
      const insertService = async (row) => db.query(`insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
          identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,matrix_fingerprint,enrollment_epoch,scopes,
          pinned_controller_keys,state,revoked_at)
        values($1,$2,'Seeded','26.6.2',decode(translate($3,'-_','+/')||'==','base64'),$4,decode(translate($5,'-_','+/')||'==','base64'),$6,
          '@owner-3f9a1c7e5b2d:atumplatform.com',$7,'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',$8,array['terminal'],array[$9],$10,
          case when $10='revoked' then clock_timestamp() end)`,
      [row.id, owner.principal, row.identity, kidOf(row.identity), row.approval, kidOf(row.approval), row.device, row.epoch, c.activeControllerKeys[0], row.state]);
      if (c.stored) await insertService({ id: c.stored.deviceServiceId, identity: c.request.body.identityKey, approval: c.stored.approvalKey,
        device: 'MACBOOKQ7ZK', epoch: c.stored.enrollmentEpoch, state: c.stored.state });
      for (const other of c.otherActive) await insertService({ id: other.deviceServiceId, identity: spkiByKid.get(other.identityKeyId),
        approval: spkiByKid.get(other.approvalKeyId), device: other.matrixDeviceId, epoch: 1, state: 'active' });
      const mas = { userMatrixId: async () => c.ownerUserId };
      const handle = matrixDeviceServices(rpcOn(db, { savepoints: true }), { open: () => true, mas: () => mas });
      const response = await handle({ issuer, subject: 'OWNER', principal: owner.principal }, new Request('https://s1-seam.invalid/api/matrix/v1/device-services',
        { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(c.request) }), 'device-services');
      const body = await response.json();
      if (fixture.expect === 'reject') {
        // An "accepted-anyway" fixture: an implementation that reaches its claimed outcome is wrong.
        assert.ok(response.status >= 400 && String(response.status) !== c.expect.status, `${c.name}: must be refused, got ${response.status}`);
        assert.equal(body.details?.reason, 'rotation_unauthorized', `${c.name}: ${JSON.stringify(body)}`);
      } else if (c.expect.outcome === 'refused') {
        assert.equal(String(response.status), c.expect.status, `${c.name}: status`);
        assert.deepEqual(body, { error: `matrix_${c.expect.status}`, details: { reason: c.expect.reason } }, `${c.name}: refusal`);
      } else {
        assert.equal(String(response.status), c.expect.status, `${c.name}: ${JSON.stringify(body)}`);
        assert.equal(body.enrollmentEpoch, c.request.body.enrollmentEpoch, `${c.name}: epoch`);
        assert.doesNotMatch(JSON.stringify(body), /MFkw/, `${c.name}: no key material in the record`);
      }
      counts.enrollCases += 1;
    } finally { await db.query('rollback'); }
  }

  // ── 2. The agent home through HTTP, on committed fixture rows ──────────────────────
  const controller = randomUUID(), token = randomBytes(32).toString('base64url'), digest = credentialDigest(token);
  const offer = randomInt(1_000_000, 2_000_000_000), revision = randomBytes(5).toString('hex');
  await db.query(`insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
    values($1,1,true,'default',3000,120,1)`, [offer]);
  await db.query(`insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true) on conflict(kind) do nothing`);
  assert.equal(await one(db, `select version r from atum_private.cloud_disclosures where kind='cloud' and active`), 1, 'the disposable database offers disclosure 1');
  await db.query(`update atum_private.cloud_controllers set capacity=1 where id<>$1`, [controller]);
  await db.query('insert into atum_private.cloud_controllers(id,active,capacity,created_at) values($1,true,4,$2)', [controller, '2000-01-01T00:00:00Z']);
  await db.query('insert into atum_private.cloud_controller_credentials(controller,digest) values($1,$2)', [controller, digest]);
  await db.query(`insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active) values($1,'["browser","files","models","shell"]',7,true)`, [revision]);
  await db.query(`insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases) values(600,60,'["default"]') on conflict(singleton) do nothing`);
  const owner = await one(db, 'select atum.matrix_resolve_principal($1,$2) r', [issuer, `OWNER${nonce}`]);
  const agent = await one(db, 'select atum.matrix_assign_agent($1,$2,$3,$4)::text r', [owner.principal, issuer, `AGENT${nonce}`, `@agent-${nonce}:s1-seam.invalid`]);
  await one(db, `select atum.cloud_trial_decide($1,$2,'accept',$3,1) r`, [owner.principal, randomUUID(), offer]);
  const enrolled = await one(db, 'select atum.cloud_enrollment_create($1,$2) r', [owner.principal,
    { requestId: randomUUID(), kind: 'cloud', agentPrincipal: agent, ownerDevice: 'OWNER', disclosureVersion: 1 }]);
  const executor = enrolled.enrollment.executorId;
  assert.equal(await one(db, 'select controller::text r from atum_private.cloud_enrollments where executor=$1', [executor]), controller, 'the enrollment is this seam controller\'s');
  const begun = await one(db, `select atum.cloud_controller_session_begin($1,$2,$3,'create') r`, [controller, executor, digest]);
  await one(db, `select atum.cloud_controller_session_finish($1,$2,$3,$4,$5,clock_timestamp()+interval '30 minutes') r`, [controller, executor, digest, begun.operationId, `SEAM${nonce}`]);
  await one(db, `select atum.cloud_enrollment_handoff($1,$2,'OWNER') r`, [owner.principal, enrolled.enrollment.enrollmentId]);
  await one(db, `select atum.cloud_enrollment_trust($1,$2,'{"report":"trusted","crossSigned":true,"backupReadable":true}') r`, [controller, executor]);
  const mas = { introspect: async () => null, agentUser: async () => ({ id: '', matrixUser: '' }), userStatus: async () => 'active', session: async () => null };
  // This seam predates Store admission and proves S1 authority/transaction behavior, not Store
  // delivery. Keep its synthetic assistant on the existing explicit no-Store test path so claim
  // and dispatch reach the SQL seams under test without requiring an unrelated Store service.
  const controllerRoute = (client) => matrixCloudController({ issuer }, mas, rpcOn(client), () => true,
    (principal) => principal === owner.principal, { env: { ATUM_STORE_CLOUD_DELIVERY: 'true' } });
  const routes = [controllerRoute(db), controllerRoute(second)];
  const call = async (index, path, body) => {
    counts.http += 1;
    const response = await routes[index](new Request(`https://s1-seam.invalid/api/matrix/v1/cloud/controller/${path}`, { method: 'POST',
      headers: { authorization: `Bearer ${token}`, 'x-atum-controller': controller, 'content-type': 'application/json' }, body: JSON.stringify(body) }), path.split('/'));
    return { status: response.status, body: await response.json() };
  };
  const answering = matrixAnswering(rpcOn(db), { open: () => true });
  const switched = await answering({ issuer, subject: 'OWNER', principal: owner.principal }, new Request(`https://s1-seam.invalid/api/matrix/v1/agents/${agent}/answering`,
    { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ mode: 'cloud', expectedMode: 'local' }) }), agent, async () => {});
  assert.equal(switched.status, 200); assert.equal((await switched.json()).mode, 'cloud');
  const readiness = { runtimeRevision: revision, capabilities: ['browser', 'files', 'models', 'shell'], definitionRevision: 7 };
  const acquire = () => call(0, 'lease', { operation: 'acquire', executorId: executor, protocol: 3, readiness });
  let lease = (await acquire()).body;
  assert.equal(lease.held, true, JSON.stringify(lease));
  const generation = async () => Number(await one(db, 'select generation r from atum_private.cloud_lease_generations where agent=$1', [agent]));
  const homeRef = (n) => ({ generation: n, manifestKey: `v1/${owner.principal}/${agent}/generations/${n}.manifest`, manifestSha256: 'a'.repeat(64),
    sizeBytes: 1024, imageDigest: `sha256:${'b'.repeat(64)}`, configDigest: `sha256:${'c'.repeat(64)}`, quiesced: true });
  const outbox = (kind = 'answer', statusCode) => { const id = randomUUID();
    return { outboxId: id, kind, ...(statusCode ? { statusCode } : {}), bodySha256: 'd'.repeat(64), bodyKey: `v1/${owner.principal}/${agent}/outbox/${id}` }; };
  const turn = async (event) => {
    const hash = createHash('sha256').update(event).digest('hex');
    const enq = await call(0, 'agent', { executorId: executor, operation: 'enqueue', source: 'matrix', roomId: '!seam:test', eventId: event, requestHash: hash,
      hashVersion: 2, senderDevice: 'PHONE', origin: { kind: 'other' } });
    assert.equal(enq.status, 200, JSON.stringify(enq.body));
    const taken = await call(0, 'agent', { executorId: executor, operation: 'take', leaseToken: lease.leaseToken });
    assert.equal(taken.body.item?.seq, enq.body.seq, JSON.stringify(taken.body));
    const base = { executorId: executor, roomId: '!seam:test', eventId: event, requestHash: hash, senderDevice: 'PHONE', protocol: 3, admission: 'automatic', leaseToken: lease.leaseToken };
    const claimed = await call(0, 'invocations', { ...base, operation: 'claim' });
    assert.equal(claimed.status, 200, JSON.stringify(claimed.body));
    const dispatched = await call(0, 'invocations', { ...base, operation: 'dispatch', invocationId: claimed.body.invocationId });
    assert.equal(dispatched.status, 200, JSON.stringify(dispatched.body));
    assert.deepEqual((await call(0, 'agent', { executorId: executor, operation: 'dispatched', seq: enq.body.seq, leaseToken: lease.leaseToken,
      invocationId: claimed.body.invocationId })).body, { ok: true });
    return { seq: enq.body.seq, invocationId: claimed.body.invocationId };
  };
  const commitBody = (t, expected, extra = {}) => ({ executorId: executor, operation: 'commit', seq: t.seq, leaseToken: lease.leaseToken, leaseGeneration: lease.selection.generation,
    invocationId: t.invocationId, outcome: 'answered', usage: { computeSeconds: 2 }, expectedGeneration: expected, home: homeRef(expected + 1), outbox: outbox(), ...extra });

  const first = await turn(`$first${nonce}`);
  const committed = await call(0, 'agent', commitBody(first, 0));
  assert.equal(committed.status, 200, JSON.stringify(committed.body));
  assert.equal(committed.body.homeGeneration, 1);
  const pending = await call(0, 'agent', { executorId: executor, operation: 'outbox', leaseToken: lease.leaseToken });
  assert.equal(pending.body.rows.length, 1);
  assert.equal(pending.body.rows[0].transactionId, committed.body.transactionId);
  assert.deepEqual((await call(0, 'agent', { executorId: executor, operation: 'published', outboxId: pending.body.rows[0].outboxId,
    publishedEvent: `$reply${nonce}` })).body, { ok: true });
  assert.equal((await call(0, 'agent', { executorId: executor, operation: 'home' })).body.generation, 1);

  // ── 3a. Commit vs lease takeover, both orders ─────────────────────────────────────
  // Order A: the commit holds the owner serial; the takeover waits, then gets a NEW term.
  const t2 = await turn(`$second${nonce}`);
  const raceGeneration = await generation();
  await second.query('begin');
  const commitA = rpcOn(second)('cloud_controller_agent', { p_controller: controller, p_credential_digest: digest, p_executor: executor,
    p_input: commitBody(t2, 1) });
  const committedA = await commitA;
  assert.equal(committedA.homeGeneration, 2);
  let takenOver = false;
  const takeover = (async () => {
    await call(0, 'lease', { operation: 'release', executorId: executor, protocol: 3, leaseToken: lease.leaseToken });
    return acquire();
  })().finally(() => { takenOver = true; });
  await new Promise((resolve) => setTimeout(resolve, 400));
  assert.equal(takenOver, false, 'the takeover waits for the committing term');
  await second.query('commit');
  lease = (await takeover).body;
  assert.equal(lease.held, true); assert.equal(await generation(), raceGeneration + 1, 'the takeover after the commit is a new term');
  counts.races += 1;
  // Order B: the takeover commits first; the old term's commit is then refused.
  const t3 = await turn(`$third${nonce}`);
  const oldLease = lease;
  await db.query('begin');
  await rpcOn(db)('cloud_controller_lease', { p_controller: controller, p_input: { operation: 'release', executorId: executor, protocol: 3, leaseToken: lease.leaseToken } });
  const relet = await rpcOn(db)('cloud_controller_lease', { p_controller: controller, p_input: { operation: 'acquire', executorId: executor, protocol: 3, readiness } });
  const stale = (async () => { try { await rpcOn(second)('cloud_controller_agent', { p_controller: controller, p_credential_digest: digest, p_executor: executor,
    p_input: { ...commitBody(t3, 2), leaseToken: oldLease.leaseToken, leaseGeneration: oldLease.selection.generation } }); return 'committed'; }
  catch (error) { return `${error.status}:${error.reason ?? ''}`; } })();
  await new Promise((resolve) => setTimeout(resolve, 300));
  await db.query('commit');
  assert.equal(await stale, '403:stale_term', 'the old term\'s commit waits for the takeover and is then refused');
  lease = relet;
  counts.races += 1;
  // The new term recovers the item the old term took: stale, then abandoned as uncertain.
  const recovered = await call(0, 'agent', { executorId: executor, operation: 'take', leaseToken: lease.leaseToken });
  assert.deepEqual(recovered.body.stale, [t3.seq]);
  assert.deepEqual(recovered.body.staleItems, [{ seq: t3.seq, source: "matrix", takenLeaseGeneration: Number(await generation()) - 1,
    dispatched: true, roomId: "!seam:test", eventId: `$third${nonce}`, invocationId: t3.invocationId }]);
  const abandoned = await call(0, 'agent', { executorId: executor, operation: 'abandon', seq: t3.seq, leaseToken: lease.leaseToken,
    leaseGeneration: lease.selection.generation, reason: 'stale', outbox: outbox('status', 'couldnt_confirm') });
  assert.deepEqual({ state: abandoned.body.state, outcome: abandoned.body.outcome }, { state: 'done', outcome: 'uncertain' });

  // ── 3b. Commit vs learn on the same expected generation: exactly one wins ────────────
  const t4 = await turn(`$fourth${nonce}`);
  const results = await Promise.allSettled([
    rpcOn(db)('cloud_controller_agent', { p_controller: controller, p_credential_digest: digest, p_executor: executor, p_input: commitBody(t4, 2) }),
    rpcOn(second)('cloud_controller_agent', { p_controller: controller, p_credential_digest: digest, p_executor: executor, p_input: { executorId: executor,
      operation: 'learn', leaseToken: lease.leaseToken, leaseGeneration: lease.selection.generation, expectedGeneration: 2, home: homeRef(3) } }),
  ]);
  const outcomes = results.map((r) => r.status === 'fulfilled' ? 'ok' : `${r.reason.status}:${r.reason.reason}`).sort();
  assert.deepEqual(outcomes, ['409:stale_generation', 'ok'], JSON.stringify(outcomes));
  assert.equal((await call(0, 'agent', { executorId: executor, operation: 'home' })).body.generation, 3);
  counts.races += 1;
  // The loser, if it was the commit, abandons; its turn still reaches the owner.
  if (results[0].status === 'rejected') {
    const after = await call(0, 'agent', { executorId: executor, operation: 'abandon', seq: t4.seq, leaseToken: lease.leaseToken,
      leaseGeneration: lease.selection.generation, reason: 'failed', outbox: outbox('status', 'memory_not_saved') });
    assert.equal(after.body.state, 'done');
  }

  // ── 3c. The answering switch against an in-flight local claim, both orders ───────────
  const local = randomUUID();
  const localBegin = await one(db, `select atum.matrix_local_executor_begin($1,$2,'enroll',$3,'SEAM-MAC') r`, [owner.principal, local, agent]).catch((e) => e);
  assert.equal(localBegin.detail, 'cloud_answering', 'a cloud-answering agent refuses a Mac enrollment');
  await answering({ issuer, subject: 'OWNER', principal: owner.principal }, new Request(`https://s1-seam.invalid/api/matrix/v1/agents/${agent}/answering`,
    { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ mode: 'local', expectedMode: 'cloud' }) }), agent, async () => {});
  const enrolledLocal = await one(db, `select atum.matrix_local_executor_begin($1,$2,'enroll',$3,'SEAM-MAC') r`, [owner.principal, local, agent]);
  await one(db, `select atum.matrix_executor_finish($1,$2,$3,$4,clock_timestamp()+interval '30 minutes') r`, [owner.principal, local, enrolledLocal.operationId, `LOCAL${nonce}`]);
  const claim = (event) => ({ operation: 'claim', executorId: local, roomId: '!seam:test', eventId: event, requestHash: 'e'.repeat(64), senderDevice: 'SEAM-MAC',
    protocol: 2, admission: 'interactive' });
  // Order A: a claim inside the guard holds the shared lock; the switch waits for it.
  await second.query('begin');
  const claimedLocal = await one(second, 'select atum.matrix_invocation($1,$2) r', [owner.principal, claim(`$local-a${nonce}`)]);
  assert.equal(claimedLocal.state, 'claimed');
  let switchDone = false;
  const switching = one(db, `select atum.matrix_agent_set_answering_mode($1,$2,'cloud','local') r`, [owner.principal, agent]).then((r) => { switchDone = true; return r; });
  await new Promise((resolve) => setTimeout(resolve, 400));
  assert.equal(switchDone, false, 'the switch waits for the in-flight local claim');
  await second.query('commit');
  assert.equal((await switching).mode, 'cloud');
  const afterSwitch = await one(second, 'select atum.matrix_invocation($1,$2) r', [owner.principal, claim(`$local-b${nonce}`)]).catch((e) => e);
  assert.equal(afterSwitch.detail, 'cloud_answering', 'every later claim sees cloud');
  counts.races += 1;
  // Order B: a switch in progress holds the exclusive lock; a claim waits, then is fenced.
  await one(db, `select atum.matrix_agent_set_answering_mode($1,$2,'local','cloud') r`, [owner.principal, agent]);
  await db.query(`update atum.matrix_executors set state='active',expires_at=clock_timestamp()+interval '20 minutes' where id=$1`, [local]);
  await db.query('begin');
  await one(db, `select atum.matrix_agent_set_answering_mode($1,$2,'cloud','local') r`, [owner.principal, agent]);
  let claimDone = false;
  const waiting = one(second, 'select atum.matrix_invocation($1,$2) r', [owner.principal, claim(`$local-c${nonce}`)]).then((r) => r, (e) => e)
    .finally(() => { claimDone = true; });
  await new Promise((resolve) => setTimeout(resolve, 400));
  assert.equal(claimDone, false, 'a claim waits while the switch holds the exclusive answering lock');
  await db.query('commit');
  assert.equal((await waiting).detail, 'cloud_answering', 'the waiting claim sees the committed switch');
  counts.races += 1;

  console.log(`S1_AUTHORITY_SEAM_OK enroll_cases=${counts.enrollCases}/${cases.length} http_calls=${counts.http} races=${counts.races}`);
} finally {
  await second.end().catch(() => {}); await db.end().catch(() => {});
}
