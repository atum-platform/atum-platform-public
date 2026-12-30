-- Agent home 2.3: operation-free publication admission, replay and move barrier.
begin;
create extension if not exists pgtap with schema extensions;
set search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

create temporary sequence unledgered_replay_sequence;
create function pg_temp.replay() returns jsonb language plpgsql as $fn$
declare v_sequence bigint:=nextval('unledgered_replay_sequence');
  v_now bigint:=floor(extract(epoch from clock_timestamp())*1000)::bigint;
begin
  return jsonb_build_object('commandId',gen_random_uuid(),'sequence',v_sequence,'issuedAt',v_now-1000,
    'expiresAt',v_now+300000,'nonce',lpad(v_sequence::text,43,'U'));
end $fn$;

select set_config('u.owner',atum.matrix_resolve_principal('https://unledgered.test/','OWNER')->>'principal',false);
select set_config('u.agent',atum.matrix_assign_agent(current_setting('u.owner')::uuid,
  'https://unledgered.test/','agent','@agent:unledgered.test')::text,false);
select atum.matrix_human_user_record(current_setting('u.owner')::uuid,'https://unledgered.test/',
  'OWNER','@owner:unledgered.test');
select set_config('u.executor','30000000-0000-4000-8000-000000000001',false);
select set_config('u.device_a','30000000-0000-4000-8000-000000000002',false);
select set_config('u.device_b','30000000-0000-4000-8000-000000000003',false);
select set_config('u.begin',atum.matrix_local_executor_begin(current_setting('u.owner')::uuid,
  current_setting('u.executor')::uuid,'enroll',current_setting('u.agent')::uuid,'MAC-UNLEDGERED-A')::text,false);
select atum.matrix_executor_finish(current_setting('u.owner')::uuid,current_setting('u.executor')::uuid,
  (current_setting('u.begin')::jsonb->>'operationId')::uuid,'UnledgeredA',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_a')::uuid,current_setting('u.owner')::uuid,'Unledgered A','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:unledgered.test',current_setting('u.begin')::jsonb->>'deviceId',
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('61',91),'hex'),decode(repeat('62',91),'hex'))) keys(identity_key,approval_key);
insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state)
select current_setting('u.device_b')::uuid,current_setting('u.owner')::uuid,'Unledgered B','26.6.2',
  identity_key,atum_private.key_id(identity_key),approval_key,atum_private.key_id(approval_key),
  '@owner:unledgered.test','MAC-UNLEDGERED-B','aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,
  array['terminal'],array['test-controller'],'active'
from (values(decode(repeat('71',91),'hex'),decode(repeat('72',91),'hex'))) keys(identity_key,approval_key);

select set_config('u.grant',atum.matrix_executor_lease(current_setting('u.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('u.executor'),'protocol',2))::text,false);
select set_config('u.home',atum.matrix_agent_home_read(current_setting('u.owner')::uuid,
  current_setting('u.agent')::uuid)->>'homeId',false);
select set_config('u.signer',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('u.device_a')::uuid),false);
select set_config('u.signer_b',(select identity_key_id from atum_private.device_services
  where device_service_id=current_setting('u.device_b')::uuid),false);

create function pg_temp.lease_fence() returns jsonb language sql as $fn$
  select jsonb_build_object('ownerUserId','@owner:unledgered.test',
    'agentPrincipal',current_setting('u.agent'),'homeId',current_setting('u.home'),
    'homeEpoch',p.home_epoch,'executorTerm',g.generation,'leaseId',l.token,
    'leaseExpiresAtPlatform',floor(extract(epoch from l.expires_at)*1000)::bigint)
  from atum_private.agent_home_placements p
  join atum_private.matrix_executor_leases l on l.agent=p.agent_principal
  join atum_private.cloud_lease_generations g on g.agent=p.agent_principal
  where p.home_id=current_setting('u.home')::uuid
$fn$;


select set_config('n.assistant',(select id::text from atum.assistants where principal=current_setting('u.agent')::uuid),false);
create function pg_temp.claim(f jsonb, device text, key text) returns jsonb language sql as $$
 select atum.matrix_agent_job_fire(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 jsonb_build_object('meta',jsonb_build_object('signer','mac_executor','signerKeyId',key,'deviceServiceId',device),
 'home',f,'request',jsonb_build_object('profile','atum.controller-job-fire/1','operation','claim','leaseToken',f->>'leaseId')),key,true)
$$;
insert into atum_private.agent_routine_inventory(agent,owner,assistant,home_generation,schedule_count,schedules_digest)
values(current_setting('u.agent')::uuid,current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,0,0,repeat('a',64));
-- Fixture activation models an already managed generation; no new recurrence calculation.
update atum_private.agent_routine_seed_settings set enabled=false where agent is null;
select atum.matrix_agent_routine_mutate(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 jsonb_build_object('operation','create','requestId',gen_random_uuid(),'title','Mac job','instruction','Summarize.',
 'schedule',jsonb_build_object('kind','daily','hour',9,'minute',30),'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true));
update atum_private.agent_routines set next_run_at=clock_timestamp()-interval '1 minute' where agent=current_setting('u.agent')::uuid;

create function pg_temp.snapshot(f jsonb,device text,key text) returns jsonb language sql as $$
 select atum.matrix_agent_job_snapshot(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,
 jsonb_build_object('meta',jsonb_build_object('signer','mac_executor','signerKeyId',key,'deviceServiceId',device),
 'home',f,'profile','atum.mac-job-snapshot/1'),key,true)
$$;
create temp table before_jobs as select * from atum_private.agent_jobs;
select is(pg_temp.snapshot(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer')),
 '{"profile":"atum.mac-job-snapshot/1","selected":false,"generation":null,"managedJobIds":[]}'::jsonb,'canary defaults off');
select is((select count(*) from atum_private.agent_job_arms),0::bigint,'off makes no arms');
select is((select jsonb_agg(to_jsonb(j)) from atum_private.agent_jobs j),(select jsonb_agg(to_jsonb(j)) from before_jobs j),'off leaves projection byte-identical');
-- The platform activation state survives a move from cloud to this Mac. The canary only
-- gates the first activation, so an existing N5 external generation stays selected.
select atum_private.agent_job_reconcile(current_setting('u.agent')::uuid);
create temp table cloud_activated_snapshot as
 select pg_temp.snapshot(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer')) r;
select is((select r->>'selected' from cloud_activated_snapshot),'true',
 'cloud-activated agent stays selected on a Mac whose canary is off');
select is((select r->>'generation' from cloud_activated_snapshot),
 (select encode(extensions.digest(convert_to(coalesce(jsonb_agg(jsonb_build_array(job_id,definition_digest,execution_generation,enabled)
    order by job_id),'[]'::jsonb)::text,'UTF8'),'sha256'),'hex') from atum_private.agent_jobs
   where agent=current_setting('u.agent')::uuid and deleted_at is null),
 'cloud-activated snapshot returns the authoritative generation');
select is((select r->'managedJobIds' from cloud_activated_snapshot),
 (select coalesce(jsonb_agg(job_id order by job_id),'[]'::jsonb) from atum_private.agent_jobs
   where agent=current_setting('u.agent')::uuid and deleted_at is null),
 'cloud-activated snapshot returns every managed job');
select is((select mac_jobs_selected from atum_private.agent_sweep_state
   where agent=current_setting('u.agent')::uuid),false,
 'external activation does not turn on the Mac canary');
-- Restore the projection-only fixture so the existing assertions independently prove
-- first activation by the Mac canary and F10's one-way rollback guard.
update atum_private.agent_sweep_state set native_job_active=false
 where agent=current_setting('u.agent')::uuid;
delete from atum_private.agent_job_arms where agent=current_setting('u.agent')::uuid;
delete from atum_private.agent_jobs where agent=current_setting('u.agent')::uuid and source_kind='sweep';
delete from atum_private.agent_job_definitions d where d.job_id='as_'||replace(current_setting('u.agent'),'-','')
 and not exists(select 1 from atum_private.agent_jobs j where j.job_id=d.job_id);
update atum_private.agent_jobs j set execution_generation=b.execution_generation,
 clock_state=b.clock_state,updated_at=b.updated_at from before_jobs b where j.job_id=b.job_id;
select is((select jsonb_agg(to_jsonb(j)) from atum_private.agent_jobs j),(select jsonb_agg(to_jsonb(j)) from before_jobs j),
 'fixture reset restores projection-only jobs before Mac activation');
select is((select count(*) from atum_private.agent_job_arms),0::bigint,
 'fixture reset removes externally activated arms');
select atum_private.agent_sweep_ensure_v11(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid);
select ok(has_function_privilege('service_role','atum.matrix_agent_job_canary_set(uuid,uuid,boolean)','EXECUTE'),'service can set canary');
select ok(not has_function_privilege(role,'atum.matrix_agent_job_canary_set(uuid,uuid,boolean)','EXECUTE') and not has_column_privilege(role,'atum_private.agent_sweep_state','mac_jobs_selected','UPDATE'),role||' cannot select canary')
 from unnest(array['anon','authenticated','ledger_service','atum_drive_ingress']) role;
set local role service_role;
select atum.matrix_agent_job_canary_set(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,true);
select atum.matrix_agent_job_canary_set(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,false);
select atum.matrix_agent_job_canary_set(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,true);
reset role;
select is((select mac_jobs_selected from atum_private.agent_sweep_state where agent=current_setting('u.agent')::uuid),true,
 'before activation the canary turns off and on again');
select ok(has_function_privilege('ledger_service','atum.matrix_agent_job_gateway_context(uuid,uuid,uuid,text)','EXECUTE')
 and has_function_privilege('ledger_service','atum.matrix_agent_job_store_binding(uuid,text)','EXECUTE')
 and not has_function_privilege('ledger_service','atum.matrix_agent_job_snapshot(uuid,uuid,jsonb,text,boolean)','EXECUTE'),
 'gateway role reads context and Store binding but cannot snapshot');
select ok(not has_function_privilege(role,'atum.matrix_agent_job_gateway_context(uuid,uuid,uuid,text)','EXECUTE')
 and not has_function_privilege(role,'atum.matrix_agent_job_store_binding(uuid,text)','EXECUTE'),role||' cannot call gateway seams')
 from unnest(array['anon','authenticated','service_role','atum_drive_ingress']) role;
select is(pg_temp.snapshot(jsonb_set(pg_temp.lease_fence(),'{homeEpoch}','0'),current_setting('u.device_a'),current_setting('u.signer'))->>'code','lease_lost','stale Mac refused');
select is(pg_temp.snapshot(pg_temp.lease_fence(),current_setting('u.device_b'),current_setting('u.signer_b'))->>'code','lease_lost','other Mac refused');
create temp table first_snapshot as select pg_temp.snapshot(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer')) r;
select is((select r->>'selected' from first_snapshot),'true','selected current Mac reconciles');
select is((select count(*) from atum_private.agent_jobs where execution_generation=0),0::bigint,'all projections promoted');
create temp table first_arms as select * from atum_private.agent_job_arms;
select is(pg_temp.snapshot(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer')),(select r from first_snapshot),'repeated snapshot stable generation and inventory');
select is((select jsonb_agg(to_jsonb(a) order by id) from atum_private.agent_job_arms a),(select jsonb_agg(to_jsonb(a) order by id) from first_arms a),'repeat makes no arm mutations');
-- Activation is one-way: a canary off now would strand the agent's jobs (legacy sweep claims
-- need a native arm), so the setter refuses and the agent stays selected.
set local role service_role;
select is(pg_temp.err($$select atum.matrix_agent_job_canary_set(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,false)$$),
 'PT409:matrix_conflict','canary off is refused after activation');
select atum.matrix_agent_job_canary_set(current_setting('u.owner')::uuid,current_setting('n.assistant')::uuid,true);
reset role;
select is(pg_temp.snapshot(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer')),(select r from first_snapshot),
 'refused off leaves the agent selected with the same generation');
update atum_private.agent_home_placements set location_kind='cloud',location_device_service_id=null where agent_principal=current_setting('u.agent')::uuid;
select is(pg_temp.snapshot(pg_temp.lease_fence(),current_setting('u.device_a'),current_setting('u.signer'))->>'code','lease_lost','cloud-held home refused');
select * from finish();
rollback;
