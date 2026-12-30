-- 0313: cloud readiness says busy only while a turn is in flight (fixture: scripts/cloud-file-test-fixture.sql, which
-- leaves a trusted cloud executor holding a live lease with one dispatched invocation).
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(8);
\ir ../../scripts/cloud-file-test-fixture.sql

create or replace function pg_temp.readiness() returns text language sql as $$
  select item->>'readiness' from jsonb_array_elements(atum.cloud_execution_status(current_setting('f.owner')::uuid)->'agents') item
  where item->>'agentPrincipal'=current_setting('f.agent');
$$;

select ok(has_function_privilege('service_role','atum.cloud_execution_status(uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_execution_status(uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_execution_status(uuid)','EXECUTE'),
  'the execution-status boundary remains service-only');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
    where oid='atum.cloud_execution_status(uuid)'::regprocedure),
  'the function keeps its definer and closed search path');

select ok(exists(select 1 from atum_private.matrix_executor_leases
  where agent=current_setting('f.agent')::uuid and executor=current_setting('f.executor')::uuid and expires_at>clock_timestamp()),
  'the fixture controller holds a live lease on the agent');
select is(pg_temp.readiness(),'busy','a dispatched turn under the live term makes the agent busy');

-- The turn ends (the owner stopped it): no work in flight.
select is(atum.cloud_controller_operation('16100000-0000-4000-8000-000000000001',repeat('c',64),'invocations',
  current_setting('f.executor')::uuid,
  jsonb_build_object('operation','complete','executorId',current_setting('f.executor'),'roomId','!files:test','eventId','$files',
    'requestHash',repeat('a',64),'senderDevice','OWNER','protocol',3,'admission','automatic',
    'invocationId',current_setting('f.invocation'),'outcome','stopped','usage',jsonb_build_object('computeSeconds',0)))->>'outcome',
  'stopped','the turn completes');
select ok(exists(select 1 from atum_private.matrix_executor_leases
  where agent=current_setting('f.agent')::uuid and executor=current_setting('f.executor')::uuid and expires_at>clock_timestamp()),
  'the lease is still held while the agent is idle');
select is(pg_temp.readiness(),'ready','an idle agent whose controller still holds the lease is ready, not busy');
select ok((select item ?& array['agentPrincipal','readiness','executor','enrollment']
  from jsonb_array_elements(atum.cloud_execution_status(current_setting('f.owner')::uuid)->'agents') item
  where item->>'agentPrincipal'=current_setting('f.agent')),
  'the agent status response shape is unchanged');

select * from finish();
rollback;
