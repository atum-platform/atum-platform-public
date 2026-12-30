#!/usr/bin/env node
// Disposable native PG only. Two real connections; no mocks or sleep-based ordering.
import assert from 'node:assert/strict';
import pg from 'pg';
const url = new URL(process.env.ATUM_OWNER_LANGUAGE_TEST_URL ?? 'http://missing');
if (url.hostname !== '127.0.0.1' || url.port !== (process.env.ATUM_NATIVE_PGTAP_PORT || '55543') || url.pathname !== '/postgres') throw new Error('disposable_native_database_required');
const clients = [];
try {
  for (let i = 0; i < 2; i++) {
    const client = new pg.Client({ connectionString: url.href });
    await client.connect(); clients.push(client);
    await client.query("set statement_timeout='10s'");
  }
  const [a, b] = clients;
  const value = async (client, sql, params = []) => (await client.query(sql, params)).rows[0].value;
  await a.query(`insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
    values(9439,1,true,'default',3000,120,1);
    insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true) on conflict do nothing;
    insert into atum_private.cloud_controllers(id,active,capacity) values('94390000-0000-4000-8000-000000000001',true,6);`);
  const owner = (await value(a, "select atum.matrix_resolve_principal('https://language-race.test/','OWNER') value")).principal;
  const agent = await value(a, "select atum.matrix_assign_agent($1,'https://language-race.test/','agent','@agent:language-race.test') value", [owner]);
  await a.query("select atum.cloud_trial_decide($1,gen_random_uuid(),'accept',9439,1)", [owner]);
  const enrollment = (await value(a, `select atum.cloud_enrollment_create($1,jsonb_build_object('requestId',gen_random_uuid(),'kind','cloud',
    'agentPrincipal',$2::text,'ownerDevice','race-device','disclosureVersion',1)) value`, [owner, agent])).enrollment.enrollmentId;
  const cursor = () => value(a, 'select change_id::text value from atum_private.cloud_enrollments where id=$1', [enrollment]);
  const report = (client, lang, source = 'explicit') => value(client, 'select atum.owner_language_report($1,$2,$3) value', [owner, lang, source]);
  const bpid = await value(b, 'select pg_backend_pid() value');
  async function blocked() {
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline) {
      if (await value(a, "select coalesce(wait_event_type='Lock',false) value from pg_stat_activity where pid=$1", [bpid])) return;
    }
    throw new Error('second report did not overlap on a database lock');
  }
  // Existing-row stale-read regression: A changes en -> ja but has not committed;
  // B requests en. The unfixed B reads en before blocking, then suppresses its cursor update.
  await report(a, 'en');
  await a.query('begin'); await report(a, 'ja');
  const intermediate = await cursor();
  const pending = report(b, 'en');
  await blocked(); await a.query('commit');
  assert.equal(await pending, 'en');
  assert.ok(BigInt(await cursor()) > BigInt(intermediate), 'final language-changing write must advance enrollment change cursor');
  assert.equal(await value(a, 'select language value from atum_private.owner_languages where owner=$1', [owner]), 'en');
  console.log('PASS concurrent explicit en -> ja -> en advances final cursor');
  // First-insert boundary: same owner lock must serialize even without a language row.
  await a.query('delete from atum_private.owner_languages where owner=$1', [owner]);
  await a.query('begin'); await report(a, 'ja', 'reported');
  const first = await cursor();
  const second = report(b, 'en');
  await blocked(); await a.query('commit');
  assert.equal(await second, 'en');
  assert.ok(BigInt(await cursor()) > BigInt(first), 'explicit report following first insert advances cursor');
  console.log('PASS concurrent first reported insert then explicit report advances final cursor');
} finally {
  for (const client of clients) { await client.query('rollback').catch(() => {}); await client.end(); }
}
