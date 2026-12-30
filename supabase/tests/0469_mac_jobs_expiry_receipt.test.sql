-- 0387: completion without a queued Mac publication becomes typed uncertainty at expiry.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text,v_detail=pg_exception_detail;
  return v_state||':'||v_message||coalesce(':'||nullif(v_detail,''),'');
end $fn$;

select set_config('f.owner',atum.matrix_resolve_principal('https://n7a6.test/','OWNER')->>'principal',false);
select set_config('f.agent',atum.matrix_assign_agent(current_setting('f.owner')::uuid,
  'https://n7a6.test/','agent','@agent:n7a6.test')::text,false);
select atum.matrix_human_user_record(current_setting('f.owner')::uuid,'https://n7a6.test/',
  'OWNER','@owner:n7a6.test');
select set_config('f.executor','38700000-0000-4000-8000-000000000001',false);
select set_config('f.device','38700000-0000-4000-8000-000000000002',false);
select set_config('f.begin',atum.matrix_local_executor_begin(current_setting('f.owner')::uuid,
  current_setting('f.executor')::uuid,'enroll',current_setting('f.agent')::uuid,'MAC-N7A6')::text,false);
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('f.executor')::uuid,
  (current_setting('f.begin')::jsonb->>'operationId')::uuid,'N7A6',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('f.device')::uuid,current_setting('f.owner')::uuid,'N7A6 Mac','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:n7a6.test',current_setting('f.begin')::jsonb->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('81',91),'hex'),decode(repeat('82',91),'hex'))) keys(identity_key,approval_key);

select set_config('f.grant',atum.matrix_executor_lease(current_setting('f.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),'protocol',2))::text,false);
select set_config('f.home',atum.matrix_agent_home_read(current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid)->>'homeId',false);
select set_config('f.signer',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('f.device')::uuid),false);
select set_config('f.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),false);

create function pg_temp.fence() returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId','@owner:n7a6.test',
    'agentPrincipal',current_setting('f.agent'),'homeId',current_setting('f.home'),
    'homeEpoch',placement.home_epoch,'executorTerm',generation.generation,'leaseId',lease.token,
    'leaseExpiresAtPlatform',floor(extract(epoch from lease.expires_at)*1000)::bigint)
  from atum_private.agent_home_placements placement
  join atum_private.matrix_executor_leases lease on lease.agent=placement.agent_principal
  join atum_private.cloud_lease_generations generation on generation.agent=placement.agent_principal
  where placement.home_id=current_setting('f.home')::uuid
$fn$;
create function pg_temp.envelope(request jsonb) returns jsonb language sql as $fn$
  select jsonb_build_object('meta',jsonb_build_object('signer','mac_executor',
    'signerKeyId',current_setting('f.signer'),'deviceServiceId',current_setting('f.device')),
    'home',pg_temp.fence(),'request',request)
$fn$;
create function pg_temp.occ(request jsonb) returns jsonb language sql as $fn$
  select atum.matrix_agent_job_occurrence(current_setting('f.owner')::uuid,
    current_setting('f.assistant')::uuid,pg_temp.envelope(request),current_setting('f.signer'),true)
$fn$;
create function pg_temp.request(operation text,event_id text default '$n7a6-result') returns jsonb
language sql as $fn$
  select jsonb_build_object('operation',operation,'executorId',current_setting('f.executor'),'protocol',3,
    'occurrenceId',current_setting('f.occurrence')) || case operation
      when 'dispatch' then jsonb_build_object('leaseToken',pg_temp.fence()->>'leaseId')
      when 'complete' then '{"outcome":"answered","usage":{"computeSeconds":1}}'::jsonb
      else jsonb_build_object('publishedEvent',event_id) end
$fn$;

insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,
  model_micro_protons,compute_seconds,concurrent_tasks)
values(387,1,true,'default',3000,120,1);
select atum.cloud_trial_decide(current_setting('f.owner')::uuid,gen_random_uuid(),'accept',387,1);
insert into atum_private.cloud_dispatch_policy(model_ceiling_micro_protons,compute_seconds,aliases)
values(600,60,'["default"]');

create temporary table claimed as select pg_temp.occ(jsonb_build_object(
  'operation','claim','executorId',current_setting('f.executor'),'protocol',3,
  'leaseToken',pg_temp.fence()->>'leaseId','scheduleId','job_f9',
  'occurrenceAt',floor(extract(epoch from clock_timestamp()-interval '1 second')*1000)::bigint,
  'definitionDigest',repeat('9',64),'catchupWindowMs',120000,'roomId','!n7a6:test')) r;
select set_config('f.occurrence',(select r->>'occurrenceId' from claimed),false);
select is((select r->>'state' from claimed),'claimed','the Mac claims one scheduled occurrence');
select is(pg_temp.occ(pg_temp.request('dispatch'))->>'state','dispatched','the Mac dispatches the occurrence once');
select is(pg_temp.occ(pg_temp.request('complete'))->>'outcome','answered',
  'completion succeeds before the simulated publication crash');
select ok((select published_event is null and outcome_stage is null
  from atum_private.cloud_occurrences where id=current_setting('f.occurrence')::uuid),
  'the crash window is a completed answer with no publication receipt or typed delivery outcome');
select is((select count(*) from atum_private.agent_home_publication_outbox
  where operation_kind='job' and operation_id=current_setting('f.occurrence')::uuid),0::bigint,
  'no platform publication was queued for the generic Mac occurrence');

update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('f.occurrence')::uuid;
update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second'
  where fence=current_setting('f.occurrence')::uuid;
select is(atum.cloud_admission_expire(100),0,
  'the existing expiry API keeps reporting admission expirations only');
select is((select outcome||':'||coalesce(outcome_stage,'none') from atum_private.cloud_occurrences
  where id=current_setting('f.occurrence')::uuid),'answered:none',
  'a passed dispatch deadline alone does not recover: the Mac is inside its 24-hour publication horizon');
select is(pg_temp.occ(pg_temp.request('complete'))->>'outcome','answered',
  'inside the horizon a live Mac''s completion replay still reads answered, so its late delivery proceeds');
update atum_private.cloud_invocation_outcomes set settled_at=clock_timestamp()-interval '25 hours 1 second'
  where invocation=current_setting('f.occurrence')::uuid;
select is(atum.cloud_admission_expire(100),0,'past the horizon the expiry API still counts admissions only');
select is((select state||':'||outcome||':'||outcome_stage||':'||outcome_code||':'
    ||outcome_retryable::text||':'||outcome_disposition
  from atum_private.cloud_occurrences where id=current_setting('f.occurrence')::uuid),
  'completed:uncertain:delivery:delivery_failed:false:uncertain',
  'an expired completed-but-unpublished Mac occurrence becomes typed delivery uncertainty');
select is((select outcome from atum_private.cloud_invocation_outcomes
  where invocation=current_setting('f.occurrence')::uuid),'uncertain',
  'the shared execution outcome no longer reports a silent answer');
select ok((select mac_expiry_receipt is not null from atum_private.cloud_occurrences where id=current_setting('f.occurrence')::uuid),'0469 records actual 0387 expiry identity');
select set_config('f.expiry_receipt',(select mac_expiry_receipt::text from atum_private.cloud_occurrences where id=current_setting('f.occurrence')::uuid),false);
select set_config('f.recovered_at',(select updated_at::text from atum_private.cloud_occurrences
  where id=current_setting('f.occurrence')::uuid),false);
select is(atum.cloud_admission_expire(100),0,'expiry recovery is idempotent');
select is((select updated_at::text from atum_private.cloud_occurrences
  where id=current_setting('f.occurrence')::uuid),current_setting('f.recovered_at'),
  'an expiry replay does not rewrite the recovered occurrence');

select is((select mac_expiry_receipt::text from atum_private.cloud_occurrences where id=current_setting('f.occurrence')::uuid),current_setting('f.expiry_receipt'),'0469 expiry receipt stable across retries');
select is(pg_temp.occ(jsonb_build_object(
  'operation','claim','executorId',current_setting('f.executor'),'protocol',3,
  'leaseToken',pg_temp.fence()->>'leaseId','scheduleId','job_f9',
  'occurrenceAt',(select occurrence_at_ms from atum_private.cloud_occurrences
    where id=current_setting('f.occurrence')::uuid),
  'definitionDigest',repeat('9',64),'catchupWindowMs',120000,'roomId','!n7a6:test'))->>'outcome',
  'uncertain','the same occurrence replays terminal uncertainty instead of running again');
select matches(pg_temp.err($sql$select pg_temp.occ(pg_temp.request('dispatch'))$sql$),
  'matrix_denied:wrong_state','a recovered occurrence cannot dispatch again');
select is((select count(*) from atum_private.cloud_model_grants
  where invocation=current_setting('f.occurrence')::uuid),1::bigint,
  'recovery and replay never mint a second model grant');

select is(pg_temp.occ(pg_temp.request('published','$n7a6-result'))->>'publishedEvent','$n7a6-result',
  'one late publication receipt is accepted as a delivery fact');
select is((select outcome||':'||outcome_code||':'||outcome_disposition
  from atum_private.cloud_occurrences where id=current_setting('f.occurrence')::uuid),
  'answered:completed:delivered','the receipt reconciles typed uncertainty to delivered');
select is(pg_temp.occ(pg_temp.request('published','$n7a6-result'))->>'publishedEvent','$n7a6-result',
  'the identical publication receipt replays');
select matches(pg_temp.err($sql$select pg_temp.occ(pg_temp.request('published','$n7a6-other'))$sql$),
  'matrix_denied:wrong_state','a second publication event id conflicts');
select is((select published_event from atum_private.cloud_occurrences
  where id=current_setting('f.occurrence')::uuid),'$n7a6-result',
  'exactly one publication event remains recorded');
select is(atum.cloud_admission_expire(100),0,'a published answer is never recovered again');
select ok(not has_function_privilege('authenticated',
    'atum_private.mac_job_publication_expire(integer)','EXECUTE')
  and has_function_privilege('service_role','atum.cloud_admission_expire(integer)','EXECUTE'),
  'recovery remains private behind the established service-only expiry seam');

-- Recovery never rewrites a typed receipt, even on an otherwise eligible Mac row.
create temporary table claimed_typed as select pg_temp.occ(jsonb_build_object(
  'operation','claim','executorId',current_setting('f.executor'),'protocol',3,
  'leaseToken',pg_temp.fence()->>'leaseId','scheduleId','job_f9_typed',
  'occurrenceAt',floor(extract(epoch from clock_timestamp()-interval '1 second')*1000)::bigint,
  'definitionDigest',repeat('9',64),'catchupWindowMs',120000,'roomId','!n7a6:test')) r;
select set_config('f.occurrence',(select r->>'occurrenceId' from claimed_typed),false);
select is(pg_temp.occ(pg_temp.request('dispatch'))->>'state','dispatched','a second Mac occurrence dispatches');
select is(pg_temp.occ(pg_temp.request('complete'))->>'outcome','answered','and completes answered');
select atum_private.cloud_occurrence_outcome_store(current_setting('f.occurrence')::uuid,
  '{"profile":"atum.occurrence-outcome/1","stage":"delivery","code":"completed","retryable":false,"disposition":"delivered","native":null}'::jsonb);
update atum_private.cloud_occurrences set expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('f.occurrence')::uuid;
update atum_private.cloud_invocation_outcomes set settled_at=clock_timestamp()-interval '25 hours 1 second'
  where invocation=current_setting('f.occurrence')::uuid;
select atum.cloud_admission_expire(100);
select is((select outcome||':'||outcome_code||':'||outcome_disposition from atum_private.cloud_occurrences
  where id=current_setting('f.occurrence')::uuid),'answered:completed:delivered',
  'an occurrence that already carries a typed receipt is never rewritten by recovery');

select * from finish();
rollback;
