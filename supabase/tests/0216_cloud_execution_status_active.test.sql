begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(15);
\ir ../../scripts/cloud-file-test-fixture.sql

-- The status fixture intentionally switches through 0179's legacy mode API.
-- Isolate it from 0361's normal saved-policy authority; rollback restores all
-- trigger state after the historical status contract is checked.
-- Finish the usable identity fixture before altering unrelated legacy triggers.
set constraints all immediate;
set constraints all deferred;
do $$ begin
  if exists(select 1 from pg_trigger where tgname='matrix_execution_policy_default_assistant') then
    alter table atum.assistants disable trigger matrix_execution_policy_default_assistant;
    alter table atum.matrix_agents disable trigger matrix_execution_policy_default_agent;
    alter table atum_private.device_services disable trigger matrix_execution_policy_default_device;
    alter table atum.matrix_executors disable trigger matrix_execution_policy_default_executor;
    execute 'delete from atum_private.matrix_execution_policies where owner=$1 and agent=$2'
      using current_setting('f.owner')::uuid,current_setting('f.agent')::uuid;
  end if;
end $$;

select ok(has_function_privilege('service_role','atum.cloud_execution_status(uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_execution_status(uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_execution_status(uuid)','EXECUTE'),
  'the execution-status boundary remains service-only');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
    where oid='atum.cloud_execution_status(uuid)'::regprocedure),
  'the execution-status function keeps its definer and closed search path');

-- A live local executor exists beside the fixture's older active cloud executor.
select is(atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,
    current_setting('f.agent')::uuid,'local','cloud')->>'mode','local',
  'the agent selects its Mac before enrolling the local executor');
select set_config('f.local','21600000-0000-4000-8000-000000000001',true);
create temporary table local_begin on commit drop as select atum.matrix_local_executor_begin(
  current_setting('f.owner')::uuid,current_setting('f.local')::uuid,'enroll',
  current_setting('f.agent')::uuid,'MAC-216') r;
select ok(atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('f.local')::uuid,
    (select (r->>'operationId')::uuid from local_begin),'Session216',clock_timestamp()+interval '30 minutes'),
  'the fallback local executor is active');

-- Reproduce production history: the newest cloud row is revoked while an older
-- active enrollment remains valid. The partial uniqueness fence permits this exact history.
insert into atum.matrix_executors(id,owner,agent,kind,device,operation_id,state,created_at,updated_at)
values('21600000-0000-4000-8000-000000000002',current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,'cloud','ATUM_AGENT_21600000-0000-4000-8000-000000000002',
  '21600000-0000-4000-8000-000000000003','revoked',clock_timestamp()+interval '1 minute',clock_timestamp()+interval '1 minute');
insert into atum_private.cloud_enrollments(id,owner,agent,kind,executor,controller,request_id,request_hash,
  disclosure_version,state,trust,created_at,updated_at)
values('21600000-0000-4000-8000-000000000004',current_setting('f.owner')::uuid,
  current_setting('f.agent')::uuid,'cloud','21600000-0000-4000-8000-000000000002',
  '16100000-0000-4000-8000-000000000001','21600000-0000-4000-8000-000000000005',repeat('d',64),
  1,'revoked','trusted',clock_timestamp()+interval '1 minute',clock_timestamp()+interval '1 minute');

create temporary table active_status on commit drop as
select item from jsonb_array_elements(atum.cloud_execution_status(current_setting('f.owner')::uuid)->'agents') item
where item->>'agentPrincipal'=current_setting('f.agent');
select is((select count(*) from active_status),1::bigint,'the active agent has one status projection');
select is((select item->>'executor' from active_status),'cloud','an older active cloud enrollment beats newer revoked history');
select is((select item->'enrollment'->>'enrollmentId' from active_status),(select r->'enrollment'->>'enrollmentId' from fe),
  'the projection names the active enrollment, not the newest revoked row');
select is((select item->'enrollment'->>'state' from active_status),'active','the selected cloud enrollment remains active');
select is((select item->>'readiness' from active_status),'ready','the selected active cloud executor keeps its readiness shape');

-- Once every cloud enrollment is revoked, cloud history is absence and the
-- already-active Mac becomes the execution source.
update atum_private.cloud_enrollments set state='revoked',updated_at=clock_timestamp()
where id=(select (r->'enrollment'->>'enrollmentId')::uuid from fe);
create temporary table local_status on commit drop as
select item from jsonb_array_elements(atum.cloud_execution_status(current_setting('f.owner')::uuid)->'agents') item
where item->>'agentPrincipal'=current_setting('f.agent');
select is((select count(*) from local_status),1::bigint,'revoked history still yields one agent projection');
select is((select item->>'executor' from local_status),'local','revoked-only cloud history reveals the live local executor');
select is((select item->>'readiness' from local_status),'ready','the unleased local executor is ready');
select is((select item->'enrollment' from local_status),'null'::jsonb,'revoked-only cloud history exposes no enrollment');
select ok((select item ?& array['agentPrincipal','readiness','executor','enrollment'] from local_status),
  'the agent status response shape is unchanged');
select is(atum.cloud_execution_status(current_setting('f.owner')::uuid)->'scheduling'->>'reason','not_yet_supported',
  'the scheduling status remains unchanged');

select * from finish();
rollback;
