begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
-- The fixture leaves a real dispatched cloud turn. Two real bounded native
-- begin/finish calls create active locals without granting a lease by heartbeat.
-- This dormant hybrid policy (spec/cloud-execution/v1.1 keeps it off everywhere) needs a Mac and
-- the cloud competing for one agent. Since 0179 (local fences) and 0214 (cloud fence) no public
-- entry point admits two writers for one answering mode, so the fixture's agent answers in the
-- cloud and the Mac side calls the unchanged inner functions 0179 wrapped (`_inner`, `_selected`).
select set_config('f.local','16700000-0000-4000-8000-000000000001',true);
select set_config('f.other','16700000-0000-4000-8000-000000000002',true);
create temporary table lb as select atum_private.matrix_local_executor_begin_inner(current_setting('f.owner')::uuid,
  current_setting('f.local')::uuid,'enroll',current_setting('f.agent')::uuid,'MAC-A') r;
select ok(atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('f.local')::uuid,
  (select (r->>'operationId')::uuid from lb),'Local167',clock_timestamp()+interval '30 minutes'),'local MAS finish activates the creation-bound executor');
create temporary table ob as select atum_private.matrix_local_executor_begin_inner(current_setting('f.owner')::uuid,
  current_setting('f.other')::uuid,'enroll',current_setting('f.agent')::uuid,'MAC-B') r;
select ok(atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('f.other')::uuid,
  (select (r->>'operationId')::uuid from ob),'Other167',clock_timestamp()+interval '30 minutes'),'second local is separately active');
select is((select host_device from atum.matrix_executors where id=current_setting('f.local')::uuid),'MAC-A','host device is bound at creation');
create temporary table rotated as select atum_private.matrix_local_executor_begin_inner(current_setting('f.owner')::uuid,
  current_setting('f.local')::uuid,'enroll',current_setting('f.agent')::uuid,'CHANGED') r;
select is((select host_device from atum.matrix_executors where id=current_setting('f.local')::uuid),'MAC-A','rotation cannot retarget the stored host device');
select ok(atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('f.local')::uuid,
  (select (r->>'operationId')::uuid from rotated),'Local167',clock_timestamp()+interval '30 minutes'),'rotation preserves mature MAS finish');
-- 0361 now gives every real agent a saved policy. This suite deliberately
-- exercises 0168's dormant pre-policy selector through private inner calls, so
-- remove the automatically created policy after the synthetic executors settle.
do $$ begin
  if to_regclass('atum_private.matrix_execution_policies') is not null then
    execute 'delete from atum_private.matrix_execution_policies where owner=$1 and agent=$2'
      using current_setting('f.owner')::uuid,current_setting('f.agent')::uuid;
  end if;
end $$;
select is(atum.matrix_local_executor_capabilities(current_setting('f.owner')::uuid),'{"protocol":2,"hostDevice":true}'::jsonb,'capability response contains no policy or authority');
select throws_ok($$select atum_private.matrix_local_executor_begin_inner(current_setting('f.owner')::uuid,gen_random_uuid(),'enroll',current_setting('f.agent')::uuid,'space device')$$,
  'P0001','matrix_invalid','host device rejects spaces');
select throws_ok($$select atum_private.matrix_local_executor_begin_inner(current_setting('f.owner')::uuid,current_setting('f.executor')::uuid,'enroll',current_setting('f.agent')::uuid,'MAC-A')$$,
  'P0001','matrix_denied','a cloud executor cannot gain a local creation binding');
select is((select enabled from atum_private.matrix_lease_selection_policy where singleton),false,'rollout policy starts disabled');
update atum_private.matrix_lease_selection_policy set enabled=true;
create function pg_temp.cloud_renew() returns jsonb language sql as $$
 select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire',
   'executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from fl),
   'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7)));
$$;
create function pg_temp.cloud_claim(p_event text,p_sender text) returns jsonb language sql as $$
 select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','claim',
   'executorId',current_setting('f.executor'),'protocol',3,'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
   'roomId','!preference:test','eventId',p_event,'requestHash',repeat('b',64),'senderDevice',p_sender));
$$;
create function pg_temp.local_acquire(p_executor text) returns jsonb language sql as $$
 select atum_private.matrix_executor_lease_selected(current_setting('f.owner')::uuid,jsonb_build_object('operation','acquire','executorId',p_executor,'protocol',2),false,null);
$$;
select is(pg_temp.cloud_claim('$unattempted','MAC-A')->>'state','claimed','active Mac without a lease attempt has no preference');
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second' where event='$unattempted';
select is(pg_temp.local_acquire(current_setting('f.local'))->>'held','false','local attempt cannot steal the healthy cloud term');
select is(pg_temp.cloud_claim('$preferred','MAC-A'),'{"_cloudError":{"status":403,"reason":"not_preferred"}}'::jsonb,'eligible matching Mac refuses NEW cloud claim before ledger write');
select is((select count(*) from atum.matrix_invocations where event='$preferred'),0::bigint,'preference denial creates no invocation');
select is((select count(*) from atum_private.cloud_model_grants),1::bigint,'preference denial creates no additional grant');
select is((select count(*) from atum.cloud_admission_reservations),1::bigint,'preference denial creates no additional funded reservation');
select is((select sender_device from atum_private.matrix_answering_preferences where agent=current_setting('f.agent')::uuid),'MAC-A','denied claim retains its surface fact');
select is(pg_temp.cloud_renew()->'selection'->>'yield','false','healthy running cloud task never yields mid-turn');
select is(pg_temp.cloud_renew()->>'leaseToken',(select r->>'leaseToken' from fl),'running renewal retains the exact term');
-- Existing turn completes and is published; this is the real idle boundary.
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','complete',
  'executorId',current_setting('f.executor'),'protocol',3,'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),
  'outcome','answered','usage',jsonb_build_object('computeSeconds',1)));
select atum.cloud_controller_invocation('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','published',
  'executorId',current_setting('f.executor'),'protocol',3,'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),
  'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),'senderDevice','OWNER','invocationId',current_setting('f.invocation'),'publishedEvent','$done'));
select is(pg_temp.cloud_renew()->'selection'->>'yield','true','idle cloud renewal requests yield to attempting preferred Mac');
select is(atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','release',
  'executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from fl))),'{"held":false}'::jsonb,'exact-term cloud release preserves frozen shape');
select is(pg_temp.local_acquire(current_setting('f.other'))->>'held','false','a newer OTHER Mac attempt does not beat the matching Mac');
select is(pg_temp.cloud_renew()->>'reason','stale_term','a released old cloud token cannot regain a lease');
create temporary table free_cloud as select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire',
  'executorId',current_setting('f.executor'),'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438',
  'capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) r;
select is((select r->>'reason' from free_cloud),'not_preferred','free cloud acquisition loses to recently attempting matching Mac');
select ok((select (r->>'until')::bigint>floor(extract(epoch from clock_timestamp())*1000) from free_cloud),'preference refusal has a bounded future retry time');
create temporary table local_lease as select pg_temp.local_acquire(current_setting('f.local')) r;
select is((select r->>'held' from local_lease),'true','preferred Mac acquires through unchanged protocol 2');
select is((select generation from atum_private.cloud_lease_generations where agent=current_setting('f.agent')::uuid),2::bigint,'selection generation counts a cloud-to-local holder change');
select is((select selection_reason from atum_private.cloud_lease_generations where agent=current_setting('f.agent')::uuid),'preferred_surface','provider records the reason without prompt content');
select ok(not (select r ? 'selection' from local_lease),'local protocol 2 never receives a yield field');
select atum_private.matrix_invocation_selected(current_setting('f.owner')::uuid,jsonb_build_object('operation','claim','executorId',current_setting('f.local'),
  'protocol',2,'admission','automatic','leaseToken',(select r->>'leaseToken' from local_lease),'roomId','!preference:test','eventId','$phone',
  'requestHash',repeat('d',64),'senderDevice','PHONE'),false);
select is(pg_temp.local_acquire(current_setting('f.local'))->>'leaseToken',(select r->>'leaseToken' from local_lease),'phone event cannot dislodge a healthy protocol-2 Mac holder');
select atum_private.matrix_executor_lease_selected(current_setting('f.owner')::uuid,jsonb_build_object('operation','release','executorId',current_setting('f.local'),
  'protocol',2,'leaseToken',(select r->>'leaseToken' from local_lease)),false,null);
select is(pg_temp.local_acquire(current_setting('f.local'))->>'held','false','phone surface prefers eligible cloud when lease becomes free');
create temporary table phone_cloud as select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire',
  'executorId',current_setting('f.executor'),'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438',
  'capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))) r;
select is((select r->>'held' from phone_cloud),'true','phone surface selects the eligible cloud executor over attempting Macs');
select is((select r->'selection'->>'reason' from phone_cloud),'preferred_surface','cloud records a preferred phone surface reason');
select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','release',
  'executorId',current_setting('f.executor'),'protocol',3,'leaseToken',(select r->>'leaseToken' from phone_cloud)));
update atum_private.matrix_lease_attempts set attempted_at=clock_timestamp()-interval '61 seconds' where executor=current_setting('f.executor')::uuid;
select is(pg_temp.local_acquire(current_setting('f.other'))->>'held','true','stale cloud attempt is ineligible and most recent healthy local falls back');
select is((select generation from atum_private.cloud_lease_generations where agent=current_setting('f.agent')::uuid),4::bigint,'next local holder advances generation once');
select ok(not has_table_privilege('service_role','atum_private.matrix_lease_attempts','SELECT'),'service role cannot fabricate recent attempts directly');
select ok(not has_function_privilege('service_role','atum_private.matrix_executor_lease_selected(uuid,jsonb,boolean,jsonb)','EXECUTE'),'service role cannot bypass local/cloud kind separation');
select * from finish();
rollback;
