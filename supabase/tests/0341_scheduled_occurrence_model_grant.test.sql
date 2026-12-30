-- 0341: a live scheduled occurrence crosses the shared grant rewrite with the frozen response bytes.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(8);
\ir ../../scripts/cloud-file-test-fixture.sql

select atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),
    'roomId','!files:test','eventId','$files','requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,
    'admission','automatic','leaseToken',(select r->>'leaseToken' from fl),'invocationId',current_setting('f.invocation'),
    'outcome','answered','usage',jsonb_build_object('computeSeconds',0)));

select set_config('r.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid
    and principal=current_setting('f.agent')::uuid),true);
do $$ begin
  update atum_private.agent_routine_seed_settings set enabled=false where agent is null;
  delete from atum_private.agent_routines;
  delete from atum_private.agent_routine_seeds;
end $$;

select atum.cloud_controller_agent_routine_inventory(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64),
  '{"profile":"atum.controller-routine-inventory/1","generation":7,"schedules":[]}'::jsonb);
create temporary table routine_created as select atum.matrix_agent_routine_mutate(
  current_setting('f.owner')::uuid,current_setting('r.assistant')::uuid,
  jsonb_build_object('operation','create','requestId','34100000-0000-4000-8000-000000000001',
    'title','Morning brief','instruction','Summarize my priorities.',
    'schedule',jsonb_build_object('kind','once','runAt',
      to_char((clock_timestamp()+interval '10 seconds') at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')),
    'timezone','Asia/Ho_Chi_Minh','enabled',true,'notifications',true)) r;
create temporary table controller_feed as select atum.cloud_controller_agent_routines(
  '16100000-0000-4000-8000-000000000001',current_setting('f.executor')::uuid,repeat('c',64)) r;
create temporary table routine_claim as select atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','claim','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),
    'scheduleId',(select r->'routines'->0->>'scheduleId' from controller_feed),
    'occurrenceAt',(select (r->'routines'->0->>'nextOccurrenceAt')::bigint from controller_feed),
    'definitionDigest',(select r->'routines'->0->>'definitionDigest' from controller_feed),
    'catchupWindowMs',(select (r->'routines'->0->>'catchupWindowMs')::integer from controller_feed),
    'roomId','!routine:test')) r;
create temporary table routine_dispatch as select atum.cloud_controller_occurrence(
  '16100000-0000-4000-8000-000000000001',repeat('c',64),current_setting('f.executor')::uuid,
  jsonb_build_object('operation','dispatch','executorId',current_setting('f.executor'),'protocol',3,
    'leaseToken',(select r->>'leaseToken' from fl),'occurrenceId',(select r->>'occurrenceId' from routine_claim))) r;

select is((select r->>'state' from routine_dispatch),'dispatched','a current scheduled occurrence dispatches');
select is((select r#>>'{grants,model,model}' from routine_dispatch),'nguyet-thuc','the routine keeps the resolved model');
select ok((select not (r#>'{grants,model}') ? 'source' from routine_dispatch),
  'a managed routine response does not invent the subscription source discriminator');
select is((select array_agg(key order by key) from routine_dispatch,
    lateral jsonb_object_keys(r#>'{grants,model}') key),
  array['alias','aliases','ceilingMicroProtons','contextBudget','effort','expiresAt','funding',
    'maxTurnMicroProtons','model','outputBudget','policyDigest','token']::text[],
  'the model grant has exactly the frozen managed keys');
select ok((select state='dispatched' and reservation is not null from atum_private.cloud_occurrences
  where id=(select (r->>'occurrenceId')::uuid from routine_claim)),
  'the occurrence ledger records the one successful dispatch');
select is((select count(*) from atum_private.cloud_model_grants
  where invocation=(select (r->>'occurrenceId')::uuid from routine_claim)),1::bigint,
  'the routine has one model grant');
select ok(not has_function_privilege('service_role',
  'atum_private.matrix_model_apply_grant(jsonb,uuid)','EXECUTE'),
  'the response wrapper remains private');
select ok(not has_function_privilege('service_role',
  'atum_private.matrix_model_apply_grant_pre_0341(jsonb,uuid)','EXECUTE'),
  'the reviewed predecessor remains private');

select * from finish();
rollback;
