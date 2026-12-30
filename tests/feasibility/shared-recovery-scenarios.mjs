import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';

// Uses the same real database, claims, account and provider ledgers as the main
// fixture. Only provider evidence is synthetic while live billing is deferred.
export function runRecoveryScenarios({sql,value,q,j,enqueue,claim,auth,owner,sam,device,otherDevice,usage,pass}) {
 const recover=(job,d=device)=>`select atum_private.proof_recover(${q(owner)},decode(${q(d.credential)},'hex'),${q(job.id)})`;
 const expire=job=>sql(`update atum.addressed_turn_jobs set lease_expires_at=clock_timestamp()-interval '1 second' where id=${q(job.id)}`);
 const events=(reservation,type)=>Number(sql(`select count(*) from atum.owner_managed_allowance_events where reservation_id=${q(reservation)} and event_type=${q(type)}`));
 for(const mode of ['known_usage','voided','unknown']) {
  const queued=enqueue();const job=value(claim())[0];assert.equal(job.id,queued.id);
  assert.equal(value(recover(job)).state,'retryable');
  const authorized=value(auth(job));assert.equal(authorized.state,'authorized');
  const attempt=authorized.attempt.attempt_id,reservation=authorized.reservation_id;
  assert.equal(value(recover(job)).state,'in_progress');
  assert.equal(events(reservation,'settle'),0);
  assert.throws(()=>sql(recover(job,otherDevice)),/execution_denied/);
  if(mode==='known_usage') {
   sql(`select atum.record_owner_managed_provider_usage(${q(attempt)},${j({...usage,provider_model:authorized.attempt.provider_model,provider_request_id:randomUUID()})})`);
  } else if(mode==='voided') {
   sql(`select atum.void_owner_managed_provider_attempt(${q(attempt)},'synthetic confirmed unbilled failure')`);
  }
  expire(job);
  assert.throws(()=>sql(recover(job,otherDevice)),/execution_denied/);
  assert.throws(()=>sql(`select atum_private.proof_recover_reservation(${q(sam)},${q(reservation)})`),/execution_denied/);
  const recovered=value(recover(job));
  if(mode==='unknown') {
   assert.equal(recovered.state,'reconciliation_pending');
   assert.equal(events(reservation,'release'),0);assert.equal(events(reservation,'settle'),0);
   assert.ok(Number(sql(`select sum(held_delta) from atum.owner_managed_allowance_events where reservation_id=${q(reservation)}`))>0);
   assert.equal(value(recover(job)).state,'reconciliation_pending');
   assert.equal(sql(auth(job)),'');
   // Existing operator correction is the only authority for an unknown outcome.
   // Seven fixture credits are test evidence, not an inferred live provider cost.
   sql(`select atum.correct_owner_managed_reconciliation(${q(reservation)},7,'synthetic operator evidence for unknown outcome')`);
   const corrected=value(recover(job));assert.equal(corrected.state,'failed');
   assert.equal(corrected.settlement.actual_microcredits,7);
   assert.deepEqual(value(recover(job)),corrected);assert.equal(events(reservation,'correction'),1);
   pass('unknown-paid-outcome-remains-held-until-existing-operator-correction');
  } else {
   assert.equal(recovered.state,'failed');
   assert.equal(recovered.error,mode==='known_usage'?'provider_reply_unavailable':'provider_unbilled');
   assert.equal(recovered.settlement.state,mode==='known_usage'?'settled':'released');
   assert.deepEqual(value(recover(job)),recovered);
   assert.equal(events(reservation,mode==='known_usage'?'settle':'release'),1);
   pass(mode==='known_usage'?'persisted-usage-settles-once-after-runtime-loss-without-regeneration':'confirmed-unbilled-attempt-releases-once-after-runtime-loss');
  }
  assert.equal(sql(`select count(*) from atum.owner_managed_provider_attempts where reservation_id=${q(reservation)}`),'1');
  assert.equal(sql(`select count(*) from atum.messages where metadata->>'addressed_job_id'=${q(job.id)}`),'0');
  assert.equal(value(claim()).length,0);
 }
 for(const mode of ['known_usage','unknown']) {
  const queued=enqueue(),job=value(claim())[0];assert.equal(job.id,queued.id);
  const authorized=value(auth(job)),attempt=authorized.attempt.attempt_id,reservation=authorized.reservation_id;
  sql(`delete from atum.messages where id=${q(job.source_message_id)}`);
  assert.equal(sql(`select count(*) from atum.addressed_turn_jobs where id=${q(job.id)}`),'0');
  const recoverOrphan=`select atum_private.proof_recover_reservation(${q(owner)},${q(reservation)})`;
  assert.throws(()=>sql(`select atum_private.proof_recover_reservation(${q(sam)},${q(reservation)})`),/execution_denied/);
  if(mode==='known_usage') {
   // A late trusted provider callback still records actual evidence after the
   // source/job cascade. It cannot publish into the removed conversation turn.
   const complete=`select atum_private.proof_complete(${q(job.id)},${q(attempt)},${j({...usage,provider_request_id:randomUUID()})},${q(randomUUID())},'Never publish after source deletion')`;
   assert.equal(value(complete).error,'source_removed');
   assert.equal(value(complete).settlement.state,'settled');
   assert.equal(value(recoverOrphan).state,'settled');assert.equal(events(reservation,'settle'),1);
  } else {
   assert.equal(value(recoverOrphan).state,'in_progress');
   sql(`update atum.owner_managed_reservations set expires_at=clock_timestamp()-interval '1 second' where id=${q(reservation)}`);
   assert.equal(value(recoverOrphan).state,'reconciliation_pending');
   assert.equal(events(reservation,'release'),0);
   sql(`select atum.correct_owner_managed_reconciliation(${q(reservation)},7,'synthetic orphan provider evidence')`);
   assert.equal(value(recoverOrphan).state,'settled');assert.equal(events(reservation,'correction'),1);
  }
  assert.equal(sql(`select count(*) from atum.messages where metadata->>'addressed_job_id'=${q(job.id)}`),'0');
  assert.equal(sql(`select count(*) from atum.owner_managed_provider_attempts where reservation_id=${q(reservation)}`),'1');
  pass('source-deletion-retains-reservation-recovery-'+mode);
 }
 const corruptQueued=enqueue(),corrupt=value(claim())[0];assert.equal(corrupt.id,corruptQueued.id);
 const paid=value(auth(corrupt));
 // Deliberate superuser-only fault injection. Normal writers cannot null order.
 sql(`alter table atum.messages disable trigger messages_00_append_order; update atum.messages set shared_order=null where id=${q(corrupt.source_message_id)}; alter table atum.messages enable trigger messages_00_append_order;`);
 const corruptResult=value(`select atum_private.proof_complete(${q(corrupt.id)},${q(paid.attempt.attempt_id)},${j({...usage,provider_request_id:randomUUID()})},${q(randomUUID())},'Do not publish incomplete history')`);
 assert.equal(corruptResult.error,'context_changed');assert.equal(events(paid.reservation_id,'settle'),1);
 sql(`delete from atum.messages where id=${q(corrupt.source_message_id)}`);
 pass('missing-order-denies-publication-without-rolling-back-incurred-settlement');
 // A real intentional retry keeps its delay; the immediate-first-claim rule
 // must not turn retry backoff into a busy provider loop.
 const queued=enqueue(),retry=value(claim())[0];assert.equal(retry.id,queued.id);
 sql(`select atum.fail_addressed_turn_job(${q(retry.id)},${q(retry.lease_token)},'synthetic_retry',true); update atum.addressed_turn_jobs set next_attempt_at=clock_timestamp()+interval '1 day' where id=${q(retry.id)}`);
 assert.equal(value(claim()).length,0);
 assert.equal(sql(`select status from atum.addressed_turn_jobs where id=${q(retry.id)}`),'pending');
 sql(`update atum.addressed_turn_jobs set next_attempt_at=clock_timestamp()-interval '1 second' where id=${q(retry.id)}`);
 const reclaimed=value(claim())[0];assert.equal(reclaimed.id,retry.id);assert.notEqual(reclaimed.lease_token,retry.lease_token);
 sql(`select atum.fail_addressed_turn_job(${q(reclaimed.id)},${q(reclaimed.lease_token)},'synthetic_retry_finished',false)`);
 pass('intentional-retry-delay-survives-immediate-first-claim-rule');
}
