#!/usr/bin/env node
// H-M real-byte seam: TypeScript contract ⇄ PostgreSQL provider ⇄ controller
// grant. The caller supplies a disposable loopback database through migration 0249.
import assert from 'node:assert/strict';
import { createHash, randomBytes, randomInt, randomUUID } from 'node:crypto';
import pg from 'pg';
import {
  ManagedModelGrantSchema,
  ModelChoiceProviderSnapshotSchema,
  ModelDailyCapWriteSchema,
  ModelDestinationChoiceWriteSchema,
  ModelDestinationSnapshotSchema,
} from '@atum/protocol/model-choice';

const url = process.env.ATUM_MANAGED_MODEL_PROOF_DATABASE_URL;
assert.ok(url, 'Explicitly disposable ATUM_MANAGED_MODEL_PROOF_DATABASE_URL required');
assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(new URL(url).hostname), 'loopback proof only');

const first = new pg.Client({ connectionString: url, statement_timeout: 15_000 });
const one = async (client, sql, args = []) => (await client.query(sql, args)).rows[0]?.r;
const nonce = randomUUID().replaceAll('-', '');
const issuer = `https://managed-model.invalid/${nonce}`;
const controller = randomUUID();
const controllerToken = randomBytes(32).toString('base64url');
const controllerDigest = createHash('sha256').update(controllerToken).digest('hex');
const policyDigest = '489e82bcce6008fd0cae824623b3e323bf7a8820a18e34bf8bab815f7999d7a0';

await first.connect();
try {
  const offer = randomInt(1_000_000, 2_000_000_000);
  const runtimeRevision = randomBytes(5).toString('hex');
  await first.query(`insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,
      model_micro_protons,compute_seconds,concurrent_tasks) values($1,1,true,'default',3000,120,1)`, [offer]);
  await first.query(`insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true)`);
  await first.query(`insert into atum_private.cloud_controllers(id,active,capacity) values($1,true,2)`, [controller]);
  await first.query(`insert into atum_private.cloud_controller_credentials(controller,digest) values($1,$2)`, [controller, controllerDigest]);
  await first.query(`insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active)
    values($1,'["browser","files","models","shell"]',7,true)`, [runtimeRevision]);
  await first.query(`insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases)
    values(600,60,'["default"]')`);

  const owner = await one(first, 'select atum.matrix_resolve_principal($1,$2) r', [issuer, `OWNER${nonce}`]);
  const agent = await one(first, 'select atum.matrix_assign_agent($1,$2,$3,$4)::text r', [
    owner.principal, issuer, `AGENT${nonce}`, `@agent-${nonce}:managed-model.invalid`,
  ]);
  await one(first, `select atum.cloud_trial_decide($1,$2,'accept',$3,1) r`, [owner.principal, randomUUID(), offer]);
  const enrollment = await one(first, 'select atum.cloud_enrollment_create($1,$2) r', [owner.principal, {
    requestId: randomUUID(), kind: 'cloud', agentPrincipal: agent, ownerDevice: 'MODEL-MAC', disclosureVersion: 1,
  }]);
  const executor = enrollment.enrollment.executorId;
  const session = await one(first, `select atum.cloud_controller_session_begin($1,$2,$3,'create') r`,
    [controller, executor, controllerDigest]);
  await one(first, `select atum.cloud_controller_session_finish($1,$2,$3,$4,$5,clock_timestamp()+interval '30 minutes') r`,
    [controller, executor, controllerDigest, session.operationId, `Model${nonce}`]);
  await one(first, `select atum.cloud_enrollment_handoff($1,$2,'MODEL-MAC') r`, [owner.principal, enrollment.enrollment.enrollmentId]);
  await one(first, `select atum.cloud_enrollment_trust($1,$2,'{"report":"trusted","crossSigned":true,"backupReadable":true}') r`,
    [controller, executor]);
  await one(first, `select atum.matrix_agent_set_answering_mode($1,$2,'cloud','local') r`, [owner.principal, agent]);
  const readiness = { runtimeRevision, capabilities: ['browser', 'files', 'models', 'shell'], definitionRevision: 7 };
  const lease = await one(first, 'select atum.cloud_controller_lease($1,$2) r', [controller, {
    operation: 'acquire', executorId: executor, protocol: 3, readiness,
  }]);
  assert.equal(lease.held, true);

  const initial = ModelChoiceProviderSnapshotSchema.parse(await one(first,
    'select atum.matrix_model_choice_read($1,$2) r', [owner.principal, agent]));
  assert.equal(initial.revision, 0);
  assert.equal(initial.choice.model, 'nguyet-thuc');
  assert.equal(initial.grant.alias, 'default');
  assert.equal(initial.grant.model, 'nguyet-thuc');
  assert.equal(initial.policyDigest, policyDigest);

  const refused = await one(first,
    'select atum.matrix_model_choice_write($1,$2,$3::jsonb) r', [owner.principal, agent, JSON.stringify({
      profile: 'atum.model-choice/1.1', requestId: randomUUID(), expectedRevision: 0, policyDigest,
      choice: { v: 2, source: 'atum', model: 'nhat-thuc', effort: 'medium' },
    })]);
  assert.equal(refused._modelChoiceError?.reason, 'model_unavailable');
  const snapshot = ModelChoiceProviderSnapshotSchema.parse(await one(first,
    'select atum.matrix_model_choice_read($1,$2) r', [owner.principal, agent]));
  assert.equal(snapshot.revision, 0, 'a refused R1 choice creates no saved row');
  assert.equal(snapshot.choice.model, 'nguyet-thuc');
  assert.equal(snapshot.grant.alias, 'default');

  const claim = await one(first, 'select atum.cloud_controller_invocation($1,$2) r', [controller, {
    operation: 'claim', executorId: executor, roomId: '!model-seam:test', eventId: '$model',
    requestHash: 'a'.repeat(64), senderDevice: 'PHONE', protocol: 3,
    admission: 'automatic', leaseToken: lease.leaseToken,
  }]);
  const dispatched = await one(first, 'select atum.cloud_controller_invocation($1,$2) r', [controller, {
    operation: 'dispatch', executorId: executor, roomId: '!model-seam:test', eventId: '$model',
    requestHash: 'a'.repeat(64), senderDevice: 'PHONE', protocol: 3,
    admission: 'automatic', leaseToken: lease.leaseToken, invocationId: claim.invocationId,
  }]);
  const wire = dispatched.grants.model;
  assert.equal(wire.alias, snapshot.grant.alias);
  assert.equal(wire.model, 'nguyet-thuc');
  assert.equal(wire.effort, snapshot.grant.effort);
  assert.equal(wire.policyDigest, policyDigest);

  const checked = await one(first, 'select atum.cloud_model_grant_check($1,$2,$3) r', [
    createHash('sha256').update(wire.token).digest('hex'), controller, controllerDigest,
  ]);
  const projected = ManagedModelGrantSchema.parse({
    profile: 'atum.model-grant/1', state: checked.state, alias: checked.alias,
    model: checked.model, effort: checked.effort, policyDigest: checked.policyDigest,
    contextBudget: checked.contextBudget, outputBudget: checked.outputBudget,
    maxTurnMicroProtons: checked.maxTurnMicroProtons,
  });
  assert.equal(projected.alias, snapshot.grant.alias);
  assert.equal(projected.model, 'nguyet-thuc');
  assert.equal(projected.maxTurnMicroProtons, 600);
  // model-choice/1.3 (0249): the destination record parses as the TypeScript snapshot and refuses what dispatch refuses.
  const destinationRead = async () => ModelDestinationSnapshotSchema.parse(await one(first,
    'select atum.matrix_model_destination_read($1,$2) r', [owner.principal, agent]));
  const destinationWrite = async (revision, choice) => one(first,
    'select atum.matrix_model_destination_write($1,$2,$3::jsonb) r', [owner.principal, agent,
      JSON.stringify(ModelDestinationChoiceWriteSchema.parse({
        profile: 'atum.model-choice/1.3', requestId: randomUUID(), expectedRevision: revision, policyDigest, choice,
      }))]);
  const destinations = await destinationRead();
  assert.equal(destinations.revision, 0);
  assert.deepEqual(destinations.choices, []);
  assert.equal(destinations.recommended.model, 'nguyet-thuc');
  assert.equal(destinations.dailyCap.dailyProtons, 0);
  const cloudNhat = { destination: 'cloud', source: 'atum', model: 'nhat-thuc', effort: 'medium' };
  assert.equal((await destinationWrite(0, cloudNhat))._modelChoiceError?.reason, 'model_unavailable',
    'dispatch does not name Nhật Thực, so the destination record refuses it too');
  assert.equal((await destinationRead()).revision, 0, 'a refused destination write stores nothing');
  await first.query(`update atum_private.cloud_dispatch_policy set aliases='["default","nguyet-thuc","nhat-thuc"]'::jsonb`);
  const flipped = ModelDestinationSnapshotSchema.parse(await destinationWrite(0, cloudNhat));
  assert.equal(flipped.revision, 1);
  assert.deepEqual(flipped.choices, [cloudNhat], 'the same write is accepted once dispatch data names the alias');
  const capped = ModelDestinationSnapshotSchema.parse(await one(first,
    'select atum.matrix_model_daily_cap_write($1,$2,$3::jsonb) r', [owner.principal, agent,
      JSON.stringify(ModelDailyCapWriteSchema.parse({
        profile: 'atum.model-choice/1.3', requestId: randomUUID(), expectedRevision: 1, dailyProtons: 0,
      }))]));
  assert.equal(capped.revision, 2);
  assert.equal(capped.dailyCap.dailyProtons, 0);
  assert.equal(capped.spend.state, 'normal');

  // 0251: the line-up is open on cloud for every funding source. This owner is on the free trial; the saved choice is
  // Nhật Thực, so the next dispatch must mint a Nhật Thực grant bounded by the hold, not the Default one.
  const done = await one(first, 'select atum.cloud_controller_invocation($1,$2) r', [controller, {
    operation: 'complete', executorId: executor, roomId: '!model-seam:test', eventId: '$model',
    requestHash: 'a'.repeat(64), senderDevice: 'PHONE', protocol: 3, admission: 'automatic', leaseToken: lease.leaseToken,
    invocationId: claim.invocationId, outcome: 'failed', usage: { computeSeconds: 0 },
  }]);
  assert.equal(done.outcome, 'failed');
  const claimSol = await one(first, 'select atum.cloud_controller_invocation($1,$2) r', [controller, {
    operation: 'claim', executorId: executor, roomId: '!model-seam:test', eventId: '$sol',
    requestHash: 'b'.repeat(64), senderDevice: 'PHONE', protocol: 3,
    admission: 'automatic', leaseToken: lease.leaseToken,
  }]);
  const dispatchedSol = await one(first, 'select atum.cloud_controller_invocation($1,$2) r', [controller, {
    operation: 'dispatch', executorId: executor, roomId: '!model-seam:test', eventId: '$sol',
    requestHash: 'b'.repeat(64), senderDevice: 'PHONE', protocol: 3,
    admission: 'automatic', leaseToken: lease.leaseToken, invocationId: claimSol.invocationId,
  }]);
  const sol = dispatchedSol.grants.model;
  assert.equal(dispatchedSol.budget.funding, 'trial');
  assert.deepEqual(sol.aliases, ['nhat-thuc']);
  assert.equal(sol.alias, 'nhat-thuc');
  assert.equal(sol.model, 'nhat-thuc');
  assert.equal(sol.policyDigest, policyDigest);
  assert.equal(sol.maxTurnMicroProtons, 600, 'the Sol grant is cut to the per-turn hold');
  assert.ok(sol.maxTurnMicroProtons <= sol.ceilingMicroProtons);
  const solChecked = await one(first, 'select atum.cloud_model_grant_check($1,$2,$3) r', [
    createHash('sha256').update(sol.token).digest('hex'), controller, controllerDigest,
  ]);
  assert.equal(solChecked.alias, 'nhat-thuc');
  assert.equal(solChecked.model, 'nhat-thuc');

  console.log(`MANAGED_MODEL_SEAM_OK writes=1 refused=1 destinations=3 sol=${sol.alias} alias=${projected.alias} model=${projected.model} policy=${policyDigest}`);
} finally {
  await first.query('rollback').catch(() => {});
  await first.end().catch(() => {});
}
