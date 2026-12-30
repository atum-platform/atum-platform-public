begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- 0148 adds a v2 term to the existing per-agent lease and invocation ledger;
-- this fixture proves the state transitions instead of inspecting migration text.
select set_config('test.owner',(atum.matrix_resolve_principal('https://automatic.example','owner')->>'principal'),true);
select set_config('test.other',(atum.matrix_resolve_principal('https://automatic.example','other')->>'principal'),true);
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://automatic.example','agent-owner','@agent:automatic.example')::text,true);
select set_config('test.other_agent',atum.matrix_assign_agent(current_setting('test.other')::uuid,
  'https://automatic.example','agent-other','@other:automatic.example')::text,true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at) values
  ('14800000-0000-4000-8000-000000000001',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
   'AUTO-ONE',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour'),
  ('14800000-0000-4000-8000-000000000002',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
   'AUTO-TWO',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour'),
  ('14800000-0000-4000-8000-000000000003',current_setting('test.other')::uuid,current_setting('test.other_agent')::uuid,
   'LEGACY',gen_random_uuid(),'active',clock_timestamp()+interval '1 hour');

-- A pre-v2 holder establishes the durable activation boundary. v2 waits for
-- it, then legacy callers are neither allowed to renew nor release it.
create temporary table legacy_lease on commit drop as select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14800000-0000-4000-8000-000000000001"}') as r;
select is((select (r->>'held')::boolean from legacy_lease),true,'legacy behavior remains available before activation');
create temporary table v2_wait on commit drop as select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14800000-0000-4000-8000-000000000002","protocol":2}') as r;
select ok(not (select (r->>'held')::boolean from v2_wait) and (select r->>'until' from v2_wait) is not null,
  'first v2 acquisition waits for the active legacy term');
select ok((select answering_boundary is not null from atum.matrix_agents where principal=current_setting('test.agent')::uuid),
  'the durable boundary is recorded on the exact local agent');
select is(atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14800000-0000-4000-8000-000000000001"}')->>'reason','upgrade_required',
  'activated agents deny legacy renewal');
select is(atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"release","executorId":"14800000-0000-4000-8000-000000000001"}')->>'reason','upgrade_required',
  'activated agents deny legacy release');

update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('test.agent')::uuid;
update atum.matrix_agents set answering_boundary=clock_timestamp()-interval '1 second'
  where principal=current_setting('test.agent')::uuid;
create temporary table first_v2 on commit drop as select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14800000-0000-4000-8000-000000000001","protocol":2}') as r;
select ok((select (r->>'held')::boolean and r->>'leaseToken' is not null and r->>'boundary' is not null from first_v2),
  'v2 acquires with an opaque term token and boundary after the legacy term lapses');
select set_config('test.first_token',(select r->>'leaseToken' from first_v2),true);
create temporary table first_renewal on commit drop as select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId','14800000-0000-4000-8000-000000000001',
    'protocol',2,'leaseToken',current_setting('test.first_token'))) as r;
select is((select r->>'leaseToken' from first_renewal),current_setting('test.first_token'),
  'an uninterrupted v2 renewal retains its token');

-- Release/reacquire is a new term even for the same executor. An old release
-- must not delete its successor (the delete/recreate ABA case).
select is(atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','release','executorId','14800000-0000-4000-8000-000000000001',
    'protocol',2,'leaseToken',current_setting('test.first_token')))->>'held','false','the exact token releases its term');
create temporary table recreated on commit drop as select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14800000-0000-4000-8000-000000000001","protocol":2}') as r;
select set_config('test.recreated_token',(select r->>'leaseToken' from recreated),true);
select isnt(current_setting('test.recreated_token'),current_setting('test.first_token'),'reacquisition creates a fresh token');
select is(atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','release','executorId','14800000-0000-4000-8000-000000000001',
    'protocol',2,'leaseToken',current_setting('test.first_token')))->>'held','false','a stale release is harmless');
select is((select token::text from atum_private.matrix_executor_leases where agent=current_setting('test.agent')::uuid),
  current_setting('test.recreated_token'),'the stale release did not delete the successor term');

update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('test.agent')::uuid;
create temporary table second_v2 on commit drop as select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14800000-0000-4000-8000-000000000002","protocol":2}') as r;
select set_config('test.second_token',(select r->>'leaseToken' from second_v2),true);
select ok((select (r->>'held')::boolean from second_v2) and current_setting('test.second_token')<>current_setting('test.recreated_token'),
  'only a lapsed term transfers to another active executor with a new token');
select is(atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId','14800000-0000-4000-8000-000000000001',
    'protocol',2,'leaseToken',current_setting('test.recreated_token')))->>'reason','stale_term',
  'a lapsed token cannot renew after takeover');

-- Automatic paths require a live exact token before touching the existing
-- claim/dispatch fence, and preserve their mode on retries/takeover.
create temporary table automatic_claim on commit drop as select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!automatic:example','eventId','$automatic','requestHash',repeat('a',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000002','protocol',2,
    'admission','automatic','leaseToken',current_setting('test.second_token'))) as r;
select is((select r->>'state' from automatic_claim),'claimed','automatic claim succeeds only while its term is live');
select set_config('test.auto_fence',(select r->>'invocationId' from automatic_claim),true);
select is((select admission from atum.matrix_invocations where room='!automatic:example' and event='$automatic'),
  'automatic','the existing ledger persists automatic admission');
select is((select lease_token::text from atum.matrix_invocations where room='!automatic:example' and event='$automatic'),
  current_setting('test.second_token'),'the claim persists the exact lease term');
select throws_ok($$select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','dispatch','roomId','!automatic:example','eventId','$automatic','requestHash',repeat('a',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000002','invocationId',current_setting('test.auto_fence'),
    'protocol',2,'admission','automatic'))$$,'P0001','matrix_denied','automatic dispatch without the exact token is denied');
select throws_ok($$select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!automatic:example','eventId','$automatic','requestHash',repeat('a',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000002','protocol',2,'admission','interactive'))$$,
  'P0001','matrix_denied','a claimed event cannot switch from automatic to interactive authority');
select is(atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','dispatch','roomId','!automatic:example','eventId','$automatic','requestHash',repeat('a',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000002','invocationId',current_setting('test.auto_fence'),
    'protocol',2,'admission','automatic','leaseToken',current_setting('test.second_token')))->>'state','dispatched',
  'the exact current term dispatches once');

-- An expired claim is transferable, but a dispatched result remains ambiguous
-- forever and recoverable only through its owner/agent-scoped record.
create temporary table transfer_claim on commit drop as select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!automatic:example','eventId','$transfer','requestHash',repeat('b',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000002','protocol',2,
    'admission','automatic','leaseToken',current_setting('test.second_token'))) as r;
select set_config('test.transfer_old',(select r->>'invocationId' from transfer_claim),true);
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second'
  where room='!automatic:example' and event='$transfer';
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('test.agent')::uuid;
create temporary table transfer_lease on commit drop as select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14800000-0000-4000-8000-000000000001","protocol":2}') as r;
select set_config('test.transfer_token',(select r->>'leaseToken' from transfer_lease),true);
create temporary table transfer_fresh on commit drop as select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!automatic:example','eventId','$transfer','requestHash',repeat('b',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000001','protocol',2,
    'admission','automatic','leaseToken',current_setting('test.transfer_token'))) as r;
select isnt((select r->>'invocationId' from transfer_fresh),current_setting('test.transfer_old'),
  'only an expired pre-dispatch automatic claim receives a fresh fence');
select set_config('test.transfer_fence',(select r->>'invocationId' from transfer_fresh),true);
select is(atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','dispatch','roomId','!automatic:example','eventId','$transfer','requestHash',repeat('b',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000001','invocationId',current_setting('test.transfer_fence'),
    'protocol',2,'admission','automatic','leaseToken',current_setting('test.transfer_token')))->>'state','dispatched',
  'the transferred pre-dispatch fence may dispatch once');
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second'
  where room='!automatic:example' and event='$transfer';
select is(atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!automatic:example','eventId','$transfer','requestHash',repeat('b',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000001','protocol',2,
    'admission','automatic','leaseToken',current_setting('test.transfer_token')))->>'invocationId',current_setting('test.transfer_fence'),
  'an expired dispatched event never receives a rerun fence');
select is(atum.matrix_agent_invocation_result(current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
  '!automatic:example','$transfer',repeat('b',64))->>'state','dispatched','the exact owner and agent recover ambiguous dispatch state');
select is(atum.matrix_agent_invocation_result(current_setting('test.other')::uuid,current_setting('test.agent')::uuid,
  '!automatic:example','$transfer',repeat('b',64))->>'state','unknown','another owner cannot recover it');

-- An agent with no v2 activation remains legacy-compatible; current owner and
-- executor/agent enrollment checks still guard every mutation.
select is((atum.matrix_executor_lease(current_setting('test.other')::uuid,
  '{"operation":"acquire","executorId":"14800000-0000-4000-8000-000000000003"}')->>'held')::boolean,true,
  'unactivated agents retain the legacy lease contract');
select is(atum.matrix_invocation(current_setting('test.other')::uuid,
  jsonb_build_object('operation','claim','roomId','!legacy:example','eventId','$legacy','requestHash',repeat('c',64),
    'senderDevice','OTHER-PHONE','executorId','14800000-0000-4000-8000-000000000003'))->>'state','claimed',
  'unactivated agents retain legacy invocation behavior');
update atum.principals set state='suspended' where id=current_setting('test.owner')::uuid;
select throws_ok($$select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!automatic:example','eventId','$suspended','requestHash',repeat('d',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000001','protocol',2,
    'admission','automatic','leaseToken',current_setting('test.transfer_token')))$$,
  'P0001','matrix_denied','a suspended owner cannot use an otherwise active enrollment');
update atum.principals set state='active' where id=current_setting('test.owner')::uuid;
update atum.principals set state='suspended' where id=current_setting('test.agent')::uuid;
select throws_ok($$select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId','14800000-0000-4000-8000-000000000001',
    'protocol',2,'leaseToken',current_setting('test.transfer_token')))$$,
  'P0001','matrix_denied','a suspended agent cannot renew an active enrollment');
update atum.principals set state='active' where id=current_setting('test.agent')::uuid;
update atum.matrix_executors set state='revoking' where id='14800000-0000-4000-8000-000000000001';
select throws_ok($$select atum.matrix_invocation(current_setting('test.owner')::uuid,
  jsonb_build_object('operation','claim','roomId','!automatic:example','eventId','$revoking','requestHash',repeat('e',64),
    'senderDevice','OWNER-PHONE','executorId','14800000-0000-4000-8000-000000000001','protocol',2,
    'admission','automatic','leaseToken',current_setting('test.transfer_token')))$$,
  'P0001','matrix_denied','a non-active enrollment cannot claim automatic work');

select * from finish();
rollback;
