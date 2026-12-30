#!/usr/bin/env node
// 0250/0252 real-byte seam: the Shell's controller routine-command route (apps/shell/src/lib/cloud-controller-routine-commands.ts,
// strict in BOTH directions) against the real SQL (atum.cloud_controller_agent_routine_command), carrying the
// spec/agent-routines/v1.2 fixture bodies. A drift between what the SQL answers and what the Shell accepts (the class of
// outage the strict shapes can cause) fails here, not in production. Disposable loopback database with the cloud fixture
// (scripts/cloud-file-test-fixture.sql) committed and every migration through 0250 applied.
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { readFileSync } from 'node:fs';
import pg from 'pg';
import { credentialDigest } from '../../apps/shell/src/lib/cloud-execution-authority.ts';
import { domainRpcError } from '../../apps/shell/src/lib/domain-rpc-error.ts';
import { matrixCloudController } from '../../apps/shell/src/lib/matrix-cloud-controller.ts';

const url = process.env.ATUM_ROUTINE_COMMAND_PROOF_DATABASE_URL;
assert.ok(url, 'Explicitly disposable ATUM_ROUTINE_COMMAND_PROOF_DATABASE_URL required');
assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(new URL(url).hostname), 'loopback proof only');

const pack = new URL('../../spec/agent-routines/v1.2/fixtures/', import.meta.url);
const pack13 = new URL('../../spec/agent-routines/v1.3/fixtures/', import.meta.url);
const fixture = (name) => JSON.parse(readFileSync(new URL(name, pack), 'utf8'));
const fixture13 = (name) => JSON.parse(readFileSync(new URL(name, pack13), 'utf8'));
const client = new pg.Client({ connectionString: url, statement_timeout: 15_000 });
const one = async (sql, args = []) => (await client.query(sql, args)).rows[0]?.r;
const rpc = async (name, args) => {
  const keys = Object.keys(args);
  try { return await one(`select atum.${name}(${keys.map((key, index) => `${key} => $${index + 1}`).join(', ')}) as r`, keys.map((key) => args[key])); }
  catch (error) { throw domainRpcError(name, { code: error.code, message: error.message, details: error.detail }); }
};

await client.connect();
try {
  const controller = '16100000-0000-4000-8000-000000000001';
  const executor = await one('select executor r from atum_private.cloud_enrollments limit 1');
  const agent = await one('select agent r from atum_private.cloud_enrollments where executor=$1', [executor]);
  const owner = await one('select owner r from atum_private.cloud_enrollments where executor=$1', [executor]);
  const token = randomBytes(32).toString('base64url');
  await client.query('update atum_private.cloud_controller_credentials set digest=$1 where controller=$2', [credentialDigest(token), controller]);
  // 0253 ships the morning-brief seed ON; this seam chooses its own gate (it turns it on for the seed step below).
  await client.query("update atum_private.agent_routine_seed_settings set enabled=false where seed_key='hoi_tham' and agent is null");
  // The fixture's enrollment may already have seeded the brief under the default gate; start from no seeded row.
  await client.query('delete from atum_private.agent_routines');
  await client.query('delete from atum_private.agent_routine_seeds');
  await client.query('update atum.assistants set is_default=true where principal=$1', [agent]);
  // The Shell checks a MAS user name against ^[A-Za-z0-9]{1,64}$; the pgTAP fixture's agent is named with a hyphen.
  await client.query("update atum.matrix_agents set mas_user='SEAMAGENT' where principal=$1", [agent]);
  const mas = { introspect: async () => { throw Error('unused'); }, agentUser: async () => { throw Error('unused'); },
    session: async () => { throw Error('unused'); }, userStatus: async () => 'active' };
  const handle = matrixCloudController({ issuer: 'https://authority.test/' }, mas, rpc, () => true, () => true);
  const send = async (suffix, body) => {
    const response = await handle(new Request(`https://api.seam.invalid/api/matrix/v1/cloud/controller/executors/${executor}/routines${suffix}`, {
      method: 'POST', headers: { authorization: `Bearer ${token}`, 'x-atum-controller': controller, 'content-type': 'application/json' },
      body: JSON.stringify(body) }), ['executors', executor, 'routines', ...suffix.split('/').filter(Boolean)]);
    return { status: response.status, body: await response.json() };
  };
  const command = (body) => send('/commands', body);
  const inventory = (generation, schedules) => send('/inventory', { profile: 'atum.controller-routine-inventory/1', generation, schedules });
  await client.query('set role service_role');

  assert.equal((await inventory(1, [])).body.state, 'clear');
  const list = await command(fixture('agent-command-list.request.json'));
  assert.equal(list.status, 200); assert.equal(list.body.operation, 'list'); assert.deepEqual(list.body.routines, []);

  const createBody = fixture('agent-command-create-daily.request.json');
  const created = await command(createBody);
  assert.equal(created.status, 200, JSON.stringify(created.body));
  const id = created.body.routine.id;
  assert.deepEqual((await command(createBody)).body, created.body, 'an exact replay returns the original result byte for byte');
  assert.equal((await command({ ...createBody, title: 'Changed' })).body.reason, 'request_conflict');

  const pause = fixture('agent-command-update-pause-daily.request.json');
  const paused = await command({ ...pause, routineId: id, expectedRevision: 1 });
  assert.equal(paused.status, 200); assert.equal(paused.body.routine.enabled, false); assert.equal(paused.body.routine.revision, 2);
  const stale = await command({ ...pause, requestId: '22800000-0000-4000-8000-0000000000a1', routineId: id, expectedRevision: 1 });
  assert.deepEqual([stale.status, stale.body.reason, stale.body.revision], [200, 'revision_conflict', 2]);

  const interval = await command(fixture('agent-command-create.request.json'));
  assert.deepEqual(interval, { status: 200, body: fixture('agent-command-unsupported-schedule.response.json') },
    'the pack interval create is refused with the pack unsupported_schedule result');
  const ran = await command({ ...fixture('agent-command-run.request.json'), routineId: id, expectedRevision: 2 });
  assert.equal(ran.status, 200); assert.equal(ran.body.operation, 'run');
  const missing = await command({ ...fixture('agent-command-run.request.json'), requestId: '22800000-0000-4000-8000-0000000000a2' });
  assert.deepEqual(missing, { status: 200, body: fixture('agent-command-not-found.response.json') });

  assert.equal((await inventory(2, [{ scheduleId: 'legacy_brief', definitionDigest: 'a'.repeat(64) }])).body.state, 'present');
  const gated = await command({ ...createBody, requestId: '22800000-0000-4000-8000-0000000000a3' });
  assert.deepEqual(gated, { status: 200, body: fixture('agent-command-legacy-schedules.response.json') });
  assert.equal((await command(fixture('agent-command-list.request.json'))).body.legacyState, 'present');
  assert.equal((await inventory(3, [])).body.state, 'clear');

  const deleted = await command({ ...fixture('agent-command-delete.request.json'), routineId: id, expectedRevision: 2 });
  assert.deepEqual(deleted.body, { profile: 'atum.agent-routine-command-result/1', operation: 'delete', outcome: 'deleted', routineId: id, revision: 2 });
  assert.deepEqual((await command({ ...fixture('agent-command-delete.request.json'), routineId: id, expectedRevision: 2 })).body, deleted.body);

  // The seed row is an ordinary routine: the Shell's strict list validator accepts the SQL's seed bytes.
  await client.query('reset role');
  await client.query(`update atum_private.agent_routine_seed_settings set enabled=true where seed_key='hoi_tham' and agent is null`);
  await client.query('set role service_role');
  assert.equal((await inventory(4, [])).body.state, 'clear');
  const seeded = await command(fixture('agent-command-list.request.json'));
  assert.equal(seeded.status, 200);
  assert.deepEqual(seeded.body.routines.map((routine) => [routine.title, routine.schedule, routine.enabled]),
    [['Hỏi thăm', { kind: 'daily', hour: 8, minute: 0 }, true]]);
  await command({ ...fixture('agent-command-delete.request.json'), requestId: '22800000-0000-4000-8000-0000000000a4',
    routineId: seeded.body.routines[0].id, expectedRevision: seeded.body.routines[0].revision });
  assert.equal((await inventory(5, [])).body.state, 'clear');
  assert.deepEqual((await command(fixture('agent-command-list.request.json'))).body.routines, [], 'a deleted seed is not re-created');

  // 0252: the 1.3 import fixture across the real SQL while the home still holds a live job: paused routines, a receipt, the
  // unsupported job skipped with its note, an exact replay, then the home clears and a chat-made task succeeds.
  assert.equal((await inventory(6, [{ scheduleId: 'job_morning', definitionDigest: 'a'.repeat(64) }])).body.state, 'present');
  const importBody = fixture13('agent-command-import.request.json');
  const imported = await command(importBody);
  assert.equal(imported.status, 200, JSON.stringify(imported.body));
  assert.deepEqual(imported.body.imported.map((item) => item.homeJobId), ['job_morning', 'job_weekly']);
  assert.deepEqual(imported.body.skipped.map((item) => [item.homeJobId, item.reason]), [['job_every30', 'unsupported']]);
  assert.equal(imported.body.skipped[0].note, importBody.jobs[2].unsupportedReason);
  assert.deepEqual((await command(importBody)).body, imported.body, 'an exact import replay returns the original result byte for byte');
  const again = await command({ ...importBody, requestId: '22800000-0000-4000-8000-0000000000b5' });
  assert.deepEqual(again.body.imported, imported.body.imported, 'a second request over the same jobs returns the same routine ids');
  const pausedList = await command(fixture('agent-command-list.request.json'));
  assert.deepEqual(pausedList.body.routines.map((routine) => routine.enabled), [false, false]);
  assert.equal(pausedList.body.legacyState, 'present');
  assert.deepEqual((await command({ ...importBody, requestId: '22800000-0000-4000-8000-0000000000b6', generation: 1 })).body,
    fixture13('agent-command-import-stale-generation.response.json'), 'a stale home read is the pack stale_generation result');
  assert.equal((await inventory(8, [])).body.state, 'clear');
  const chat = await command({ ...createBody, requestId: '22800000-0000-4000-8000-0000000000b7' });
  assert.equal(chat.status, 200); assert.equal(chat.body.operation, 'create');
  assert.equal((await command(fixture('agent-command-list.request.json'))).body.routines.length, 3);

  const wrongController = await handle(new Request(`https://api.seam.invalid/api/matrix/v1/cloud/controller/executors/${executor}/routines/commands`, {
    method: 'POST', headers: { authorization: `Bearer ${randomBytes(32).toString('base64url')}`, 'x-atum-controller': controller, 'content-type': 'application/json' },
    body: JSON.stringify(fixture('agent-command-list.request.json')) }), ['executors', executor, 'routines', 'commands']);
  assert.ok([401, 403].includes(wrongController.status), `a wrong controller credential is refused (${wrongController.status})`);
  console.log(`ROUTINE_COMMAND_SEAM_OK owner=${owner ? 'bound' : 'missing'} operations=list,create,update,run,delete refusals=request_conflict,revision_conflict,unsupported_schedule,not_found,legacy_schedules_present,stale_generation seed=1 import=1`);
} finally {
  await client.query('reset role').catch(() => {});
  await client.end();
}
