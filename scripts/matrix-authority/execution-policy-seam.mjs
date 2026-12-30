#!/usr/bin/env node
// H-F native PostgreSQL races that one pgTAP session cannot overlap:
//   1. two owner writes at one expected revision admit exactly one;
//   2. an in-flight claim commits before all-disabled and keeps its term;
//   3. all-disabled commits first and a later claim cannot reuse the old term.
// The caller must provide a disposable loopback database with migration 0224.
import assert from 'node:assert/strict';
import { createHash, randomBytes, randomInt, randomUUID } from 'node:crypto';
import pg from 'pg';

const url = process.env.ATUM_EXECUTION_POLICY_PROOF_DATABASE_URL;
assert.ok(url, 'Explicitly disposable ATUM_EXECUTION_POLICY_PROOF_DATABASE_URL required');
assert.ok(['localhost', '127.0.0.1', '[::1]'].includes(new URL(url).hostname), 'loopback proof only');

const first = new pg.Client({ connectionString: url, statement_timeout: 15_000 });
const second = new pg.Client({ connectionString: url, statement_timeout: 15_000 });
const one = async (client, sql, args = []) => (await client.query(sql, args)).rows[0]?.r;
const nonce = randomUUID().replaceAll('-', '');
const issuer = `https://execution-policy.invalid/${nonce}`;
const deviceService = randomUUID();
const localExecutor = randomUUID();

await first.connect();
await second.connect();
try {
  const owner = await one(first, 'select atum.matrix_resolve_principal($1,$2) r', [issuer, `OWNER${nonce}`]);
  const agent = await one(first, 'select atum.matrix_assign_agent($1,$2,$3,$4)::text r', [
    owner.principal, issuer, `AGENT${nonce}`, `@agent-${nonce}:execution-policy.invalid`,
  ]);
  await first.query(`insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
      identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
      matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
    select $1,$2,'Race Mac','26.6.2',identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
      '@owner:execution-policy.invalid','RACE-MAC','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],
      array['race-controller'],'active'
    from (select decode(repeat('31',91),'hex') identity_key,decode(repeat('32',91),'hex') approval_key) k`,
  [deviceService, owner.principal]);
  const begun = await one(first, `select atum.matrix_local_executor_begin($1,$2,'enroll',$3,'RACE-MAC') r`,
    [owner.principal, localExecutor, agent]);
  await one(first, `select atum.matrix_executor_finish($1,$2,$3,$4,clock_timestamp()+interval '30 minutes') r`,
    [owner.principal, localExecutor, begun.operationId, `Race${nonce}`]);
  const lease = await one(first, `select atum.matrix_executor_lease($1,jsonb_build_object(
    'operation','acquire','executorId',$2::text,'protocol',2)) r`, [owner.principal, localExecutor]);
  assert.equal(lease.held, true);
  const orderMac = [`mac:${deviceService}`, 'cloud'];
  const orderCloud = ['cloud', `mac:${deviceService}`];
  const write = (client, requestId, expectedRevision, order, disabled = []) => one(client,
    'select atum.matrix_execution_policy_write($1,$2,$3::jsonb) r', [owner.principal, agent, JSON.stringify({
      requestId, expectedRevision, order, disabled,
    })]);
  // A lease renewal that entered before the first policy holds the shared
  // answering fence. The first policy waits, then applies to the next claim.
  await first.query('begin');
  const renewed = await one(first, `select atum.matrix_executor_lease($1,jsonb_build_object(
    'operation','acquire','executorId',$2::text,'protocol',2,'leaseToken',$3::text)) r`,
  [owner.principal, localExecutor, lease.leaseToken]);
  assert.equal(renewed.held, true);
  let initialFinished = false;
  const initialWrite = write(second, randomUUID(), 0, orderMac)
    .then((value) => { initialFinished = true; return value; });
  await new Promise((resolve) => setTimeout(resolve, 250));
  assert.equal(initialFinished, false, 'the first policy waits for an earlier lease renewal');
  await first.query('commit');
  const initial = await initialWrite;
  assert.equal(initial.revision, 1);

  // Same revision, distinct bodies: exactly one accepted revision 2.
  const concurrent = await Promise.all([
    write(first, randomUUID(), 1, orderMac),
    write(second, randomUUID(), 1, orderCloud),
  ]);
  const accepted = concurrent.filter((result) => result.revision === 2);
  const refused = concurrent.filter((result) => result._executionPolicyError?.reason === 'revision_conflict');
  assert.equal(accepted.length, 1, JSON.stringify(concurrent));
  assert.equal(refused.length, 1, JSON.stringify(concurrent));
  assert.equal(refused[0]._executionPolicyError.revision, 2);
  assert.equal(Number(await one(first, 'select count(*) r from atum_private.matrix_execution_policy_requests where owner=$1', [owner.principal])), 2);

  const current = await one(first, 'select atum.matrix_execution_policy_read($1,$2) r', [owner.principal, agent]);
  assert.equal(current.revision, 2);

  // Claim first: the policy write waits on the agent row, then retains the busy term.
  await first.query('begin');
  const claimed = await one(first, `select atum.matrix_invocation($1,jsonb_build_object(
    'operation','claim','executorId',$2::text,'roomId','!race:test','eventId','$claim-first',
    'requestHash',repeat('a',64),'senderDevice','RACE-MAC','protocol',2,'admission','automatic','leaseToken',$3::text)) r`,
  [owner.principal, localExecutor, lease.leaseToken]);
  assert.equal(claimed.state, 'claimed');
  let policyFinished = false;
  const disabledAfterClaim = write(second, randomUUID(), 2, current.order, current.order)
    .then((value) => { policyFinished = true; return value; });
  await new Promise((resolve) => setTimeout(resolve, 250));
  assert.equal(policyFinished, false, 'policy write must wait for the in-flight claim');
  await first.query('commit');
  assert.equal((await disabledAfterClaim).revision, 3);
  const retained = await one(first, 'select atum.matrix_execution_status($1,$2) r', [owner.principal, agent]);
  assert.equal(retained.state, 'working');
  assert.equal(retained.current, `mac:${deviceService}`);

  await first.query(`update atum.matrix_invocations set state='completed',published_event='$done'
    where owner=$1 and agent=$2 and room='!race:test' and event='$claim-first'`, [owner.principal, agent]);

  // Policy first: the later claim waits, then sees all-disabled and writes nothing.
  await first.query('begin');
  const disabledAgain = await write(first, randomUUID(), 3, current.order, current.order);
  assert.equal(disabledAgain.revision, 4);
  let claimFinished = false;
  const deniedClaim = one(second, `select atum.matrix_invocation($1,jsonb_build_object(
    'operation','claim','executorId',$2::text,'roomId','!race:test','eventId','$policy-first',
    'requestHash',repeat('b',64),'senderDevice','RACE-MAC','protocol',2,'admission','automatic','leaseToken',$3::text)) r`,
  [owner.principal, localExecutor, lease.leaseToken]).then(
    () => 'accepted',
    (error) => `${error.code}:${error.detail ?? ''}`,
  ).finally(() => { claimFinished = true; });
  await new Promise((resolve) => setTimeout(resolve, 250));
  assert.equal(claimFinished, false, 'claim must wait for the policy transaction');
  await first.query('commit');
  assert.equal(await deniedClaim, 'P0001:not_preferred');
  assert.equal(Number(await one(first, `select count(*) r from atum.matrix_invocations
    where owner=$1 and agent=$2 and room='!race:test' and event='$policy-first'`, [owner.principal, agent])), 0);

  // Inventory mutation first: the policy waits on the device-service fence and
  // then rejects the now-retired Mac set instead of accepting stale inventory.
  await second.query('begin');
  const revoked = await one(second, 'select atum.device_service_revoke($1,$2) r', [owner.principal, deviceService]);
  assert.equal(revoked.state, 'revoked');
  let inventoryWriteFinished = false;
  const staleInventory = write(first, randomUUID(), 4, current.order, [])
    .then((value) => { inventoryWriteFinished = true; return value; });
  await new Promise((resolve) => setTimeout(resolve, 250));
  assert.equal(inventoryWriteFinished, false, 'policy write must wait for a device inventory mutation');
  await second.query('commit');
  const inventoryResult = await staleInventory;
  assert.deepEqual(inventoryResult._executionPolicyError, { reason: 'inventory_changed', revision: 4 });

  // Cloud claim first: both paths take owner-serial then answering, so the
  // all-disabled write waits rather than deadlocking against enrollment/lease.
  const cloudController = randomUUID();
  const cloudToken = randomBytes(32).toString('base64url');
  const cloudDigest = createHash('sha256').update(cloudToken).digest('hex');
  const offer = randomInt(1_000_000, 2_000_000_000);
  const runtimeRevision = randomBytes(5).toString('hex');
  await first.query(`insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,
      model_micro_protons,compute_seconds,concurrent_tasks) values($1,1,true,'default',3000,120,1)`, [offer]);
  await first.query(`insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true)`);
  await first.query(`insert into atum_private.cloud_controllers(id,active,capacity) values($1,true,2)`, [cloudController]);
  await first.query(`insert into atum_private.cloud_controller_credentials(controller,digest) values($1,$2)`, [cloudController, cloudDigest]);
  await first.query(`insert into atum_private.cloud_runtime_revisions(revision,capabilities,definition_revision,active)
    values($1,'["browser","files","models","shell"]',7,true)`, [runtimeRevision]);
  const cloudOwner = await one(first, 'select atum.matrix_resolve_principal($1,$2) r', [issuer, `CLOUDOWNER${nonce}`]);
  const cloudAgent = await one(first, 'select atum.matrix_assign_agent($1,$2,$3,$4)::text r', [
    cloudOwner.principal, issuer, `CLOUDAGENT${nonce}`, `@cloud-${nonce}:execution-policy.invalid`,
  ]);
  await one(first, `select atum.cloud_trial_decide($1,$2,'accept',$3,1) r`, [cloudOwner.principal, randomUUID(), offer]);
  const enrollment = await one(first, 'select atum.cloud_enrollment_create($1,$2) r', [cloudOwner.principal, {
    requestId: randomUUID(), kind: 'cloud', agentPrincipal: cloudAgent, ownerDevice: 'CLOUD-MAC', disclosureVersion: 1,
  }]);
  const cloudExecutor = enrollment.enrollment.executorId;
  const session = await one(first, `select atum.cloud_controller_session_begin($1,$2,$3,'create') r`,
    [cloudController, cloudExecutor, cloudDigest]);
  await one(first, `select atum.cloud_controller_session_finish($1,$2,$3,$4,$5,clock_timestamp()+interval '30 minutes') r`,
    [cloudController, cloudExecutor, cloudDigest, session.operationId, `Cloud${nonce}`]);
  await one(first, `select atum.cloud_enrollment_handoff($1,$2,'CLOUD-MAC') r`, [cloudOwner.principal, enrollment.enrollment.enrollmentId]);
  await one(first, `select atum.cloud_enrollment_trust($1,$2,'{"report":"trusted","crossSigned":true,"backupReadable":true}') r`,
    [cloudController, cloudExecutor]);
  await one(first, `select atum.matrix_agent_set_answering_mode($1,$2,'cloud','local') r`, [cloudOwner.principal, cloudAgent]);
  const readiness = { runtimeRevision, capabilities: ['browser', 'files', 'models', 'shell'], definitionRevision: 7 };
  const cloudLease = await one(first, `select atum.cloud_controller_lease($1,$2) r`, [cloudController, {
    operation: 'acquire', executorId: cloudExecutor, protocol: 3, readiness,
  }]);
  assert.equal(cloudLease.held, true);
  const writeCloud = (client, requestId, expectedRevision, disabled = []) => one(client,
    'select atum.matrix_execution_policy_write($1,$2,$3::jsonb) r', [cloudOwner.principal, cloudAgent, JSON.stringify({
      requestId, expectedRevision, order: ['cloud'], disabled,
    })]);
  assert.equal((await writeCloud(first, randomUUID(), 0)).revision, 1);
  await first.query('begin');
  const cloudClaim = await one(first, `select atum.cloud_controller_invocation($1,$2) r`, [cloudController, {
    operation: 'claim', executorId: cloudExecutor, roomId: '!cloud-race:test', eventId: '$claim-first',
    requestHash: 'c'.repeat(64), senderDevice: 'PHONE', protocol: 3, admission: 'automatic',
    leaseToken: cloudLease.leaseToken,
  }]);
  assert.equal(cloudClaim.state, 'claimed');
  let cloudPolicyFinished = false;
  const cloudDisabled = writeCloud(second, randomUUID(), 1, ['cloud'])
    .then((value) => { cloudPolicyFinished = true; return value; });
  await new Promise((resolve) => setTimeout(resolve, 250));
  assert.equal(cloudPolicyFinished, false, 'cloud policy write must wait for an in-flight cloud claim');
  await first.query('commit');
  assert.equal((await cloudDisabled).revision, 2);
  assert.equal((await one(first, 'select atum.matrix_execution_status($1,$2) r', [cloudOwner.principal, cloudAgent])).state, 'working');

  console.log('EXECUTION_POLICY_SEAM_OK races=6 accepted_writes=6');
} finally {
  await first.query('rollback').catch(() => {});
  await second.query('rollback').catch(() => {});
  await first.end().catch(() => {});
  await second.end().catch(() => {});
}
