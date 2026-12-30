-- 0497: Hermes status and policy mutation compatibility.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $fn$
declare v_state text; v_message text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state=returned_sqlstate,v_message=message_text;
  return v_state||':'||v_message;
end $fn$;

create function pg_temp.owner_meta(p_request uuid,p_surface text default 'phone') returns jsonb language sql as $fn$
  select jsonb_build_object('requestId',p_request,'surface',p_surface,'authenticatedChannel',p_surface)
$fn$;

create function pg_temp.choice(p_device uuid,p_connection text default 'conn_codexplan00000001') returns jsonb language sql as $fn$
  select jsonb_build_object('destination','mac:'||p_device::text,'deviceServiceId',p_device,
    'source','chatgpt_plan','connectionRef',p_connection,'model','gpt-5.6-luna','effort','medium')
$fn$;

select set_config('s1.owner',atum.matrix_resolve_principal('https://placement-s1.test/','OWNER')->>'principal',true);
select set_config('s1.agent',atum.matrix_assign_agent(current_setting('s1.owner')::uuid,
  'https://placement-s1.test/','agent','@agent:placement-s1.test')::text,true);
select atum.matrix_human_user_record(current_setting('s1.owner')::uuid,'https://placement-s1.test/',
  'OWNER','@owner:placement-s1.test');
select set_config('s1.executor','30200000-0000-4000-8000-000000000001',true);
select set_config('s1.device_a','30200000-0000-4000-8000-000000000002',true);
select set_config('s1.device_b','30200000-0000-4000-8000-000000000003',true);
select set_config('s1.executor_b','30200000-0000-4000-8000-000000000004',true);
select set_config('s1.begin',atum.matrix_local_executor_begin(current_setting('s1.owner')::uuid,
  current_setting('s1.executor')::uuid,'enroll',current_setting('s1.agent')::uuid,'MAC-PLACEMENT-S1')::text,true);
select atum.matrix_executor_finish(current_setting('s1.owner')::uuid,current_setting('s1.executor')::uuid,
  (current_setting('s1.begin')::jsonb->>'operationId')::uuid,'PlacementS1',clock_timestamp()+interval '1 hour');

insert into atum_private.device_services(device_service_id,owner_principal,display_name,os_version,
  identity_key_spki,identity_key_id,approval_key_spki,approval_key_id,matrix_user_id,matrix_device_id,
  matrix_fingerprint,enrollment_epoch,scopes,pinned_controller_keys,state,created_at)
select device,current_setting('s1.owner')::uuid,label,'26.7.0',identity_key,atum_private.key_id(identity_key),
  approval_key,atum_private.key_id(approval_key),'@owner:placement-s1.test',matrix_device,
  'aI0n6ZGXFokRaoRUNI2blPYRIkCBcXfENFad4dxrhho',1,array['terminal'],array['test-controller'],'active',created_at
from (values
  (current_setting('s1.device_a')::uuid,'Mac A',decode(repeat('31',91),'hex'),decode(repeat('32',91),'hex'),
    current_setting('s1.begin')::jsonb->>'deviceId','2026-10-25T01:00:00Z'::timestamptz),
  (current_setting('s1.device_b')::uuid,'Mac mini',decode(repeat('41',91),'hex'),decode(repeat('42',91),'hex'),
    'MAC-PLACEMENT-S1-B','2026-10-25T01:01:00Z'::timestamptz)
) rows(device,label,identity_key,approval_key,matrix_device,created_at);
insert into atum.matrix_executors(id,owner,agent,kind,device,host_device,operation_id,state,expires_at)
values(current_setting('s1.executor_b')::uuid,current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid,'local','ATUM_AGENT_PLACEMENT_TARGET','MAC-PLACEMENT-S1-B',
  gen_random_uuid(),'active',clock_timestamp()+interval '1 hour');

select set_config('s1.grant',atum.matrix_executor_lease(current_setting('s1.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('s1.executor'),'protocol',2))::text,true);
select set_config('s1.home',atum.matrix_agent_home_read(current_setting('s1.owner')::uuid,
  current_setting('s1.agent')::uuid)->>'homeId',true);
insert into atum_private.agent_home_readiness(home_id,location_kind,location_device_service_id,home_epoch,
  received_at_platform,reported_at_local_ms,last_ready_at_platform,reachable,power_state,
  home_accessible,runtime_usable,matrix_intake_working)
select current_setting('s1.home')::uuid,'mac',current_setting('s1.device_a')::uuid,1,
  observed,floor(extract(epoch from observed)*1000)::bigint,observed,true,'awake',true,true,true
from (select clock_timestamp() observed) time;

update atum.matrix_executors set state='revoked' where agent=current_setting('s1.agent')::uuid;
select is(atum.matrix_execution_status(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid)-'asOf'-'destinations',
 atum_private.hermes_pre_execution_status(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid)-'asOf'-'destinations',
 'legacy status envelope unchanged (clock samples excluded)');
select is((select md5(prosrc) from pg_proc where oid='atum_private.hermes_pre_execution_status(uuid,uuid)'::regprocedure),
 '86e2d36355366eae62b13d686307148e','legacy status body preserved byte for byte');
insert into atum_private.agent_runtime_hosts values('49700000-0000-4000-8000-000000000001','49700000-0000-4000-8000-000000000002',repeat('a',64));
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
 values('49700000-0000-4000-8000-000000000001',2,true,'image:test','/owners','binding');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,desired)
 values(current_setting('s1.agent')::uuid,current_setting('s1.owner')::uuid,'hermes',1,
 '49700000-0000-4000-8000-000000000001','49700000-0000-4000-8000-000000000002','running');
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state)
 values(current_setting('s1.agent')::uuid,current_setting('s1.owner')::uuid,'49700000-0000-4000-8000-000000000001',1,'active');
create function pg_temp.status() returns jsonb language sql as $$
 select atum.matrix_execution_status(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid)
$$;
select is(pg_temp.status()->>'state','idle','native running intent is ready, not invented active work');
select is(pg_temp.status()->'order','["cloud"]'::jsonb,'Hermes has only cloud destination');
select is(pg_temp.status()->'destinations'->'cloud'->>'state','ready','native cloud readiness');
select is((select count(*) from jsonb_object_keys(pg_temp.status()->'destinations')),1::bigint,'inventory matches order');
select ok((pg_temp.status()->'destinations'->'cloud'->>'observedAt')::bigint <= (pg_temp.status()->>'asOf')::bigint,'observations bounded by envelope');
select is(atum.matrix_execution_policy_read(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid)->'order','["cloud"]'::jsonb,'policy and status agree');
insert into atum_private.host_runtime_leases select agent,gen_random_uuid(),computer,incarnation,generation,clock_timestamp()+interval '20 seconds'
 from atum_private.agent_runtime where agent=current_setting('s1.agent')::uuid;
select is(pg_temp.status()->>'state','working','current native lease reports work');
update atum_private.host_runtime_leases set generation=0 where agent=current_setting('s1.agent')::uuid;
select is(pg_temp.status()->>'state','idle','stale generation is not current work');
update atum_private.agent_runtime set desired='stopped' where agent=current_setting('s1.agent')::uuid;
select is(pg_temp.status()->>'state','unavailable','stopped intent cannot report ready');
select is(pg_temp.status()->'current','null'::jsonb,'stopped has no holder');
update atum_private.agent_runtime set desired='running' where agent=current_setting('s1.agent')::uuid;
select throws_ok(format('select atum.matrix_execution_status(%L,%L)',gen_random_uuid(),current_setting('s1.agent')),'P0001','matrix_denied','foreign owner refused');
update atum_private.agent_runtime_placements set state='preparing' where agent=current_setting('s1.agent')::uuid;
select is(pg_temp.status()->'destinations'->'cloud'->>'state','offline','preparing is offline');
select is(pg_temp.status()->'destinations'->'cloud'->>'reason','not_present','preparing needs provisioning, not consent');
update atum_private.agent_runtime_placements set state='revoked' where agent=current_setting('s1.agent')::uuid;
select is(pg_temp.status()->'destinations'->'cloud'->>'reason','consent_required','revoked enrollment needs consent');
delete from atum_private.agent_runtime_placements where agent=current_setting('s1.agent')::uuid;
select is(pg_temp.status()->'destinations'->'cloud'->>'reason','consent_required','missing enrollment needs consent');

insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state)
 values(current_setting('s1.agent')::uuid,current_setting('s1.owner')::uuid,'49700000-0000-4000-8000-000000000001',1,'active');
-- Saved legacy settings remain unchanged: neither a write nor off can control Hermes.
insert into atum_private.matrix_execution_policies(agent,owner,revision,destination_order,disabled,legacy_answering_mode,updated_at)
 values(current_setting('s1.agent')::uuid,current_setting('s1.owner')::uuid,7,array['cloud'],array[]::text[],'cloud',clock_timestamp())
 on conflict(agent) do update set revision=7,destination_order=array['cloud'],disabled=array[]::text[];
select set_config('s1.policy_before',atum.matrix_execution_policy_read(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid)::text,true);
select set_config('s1.agent_before',(select to_jsonb(a)::text from atum.matrix_agents a where principal=current_setting('s1.agent')::uuid),true);
select is(atum.matrix_execution_policy_write(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
 jsonb_build_object('requestId',gen_random_uuid(),'expectedRevision',7,'order',jsonb_build_array('cloud'),'disabled',jsonb_build_array('cloud'))),
 '{"_executionPolicyError":{"reason":"inventory_changed","revision":7}}'::jsonb,'Hermes write refuses unsupported cloud-off with current revision');
select is(atum.matrix_execution_policy_off(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid,
 jsonb_build_object('requestId',gen_random_uuid(),'expectedRevision',7)),
 '{"_executionPolicyError":{"reason":"inventory_changed","revision":7}}'::jsonb,'Hermes off refuses with current revision');
select is(atum.matrix_execution_policy_read(current_setting('s1.owner')::uuid,current_setting('s1.agent')::uuid),
 current_setting('s1.policy_before')::jsonb,'refused write/off preserve policy source and revision');
select is((select to_jsonb(a) from atum.matrix_agents a where principal=current_setting('s1.agent')::uuid),
 current_setting('s1.agent_before')::jsonb,'refused write/off preserve answering and lifecycle');
select is((select count(*) from atum_private.matrix_execution_policy_requests where agent=current_setting('s1.agent')::uuid),0::bigint,'refusals record no successful policy replay');
select ok(not has_function_privilege('authenticated','atum.matrix_execution_status(uuid,uuid)','execute'),'read remains service only');
-- A future flag switch must not reinstall unguarded mutation functions.
select is((length(pg_get_functiondef('atum_private.agent_home_cloud_only_set(boolean,text)'::regprocedure))-
 length(replace(pg_get_functiondef('atum_private.agent_home_cloud_only_set(boolean,text)'::regprocedure),
 'where owner=p_owner and agent=p_agent and runtime=''hermes''','')))/
 length('where owner=p_owner and agent=p_agent and runtime=''hermes'''),4,
 'both cloud-only flag modes retain write and off refusals');
select * from finish();
rollback;
