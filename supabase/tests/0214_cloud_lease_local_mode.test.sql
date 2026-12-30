begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(24);
\ir ../../scripts/cloud-file-test-fixture.sql
-- The fixture's agent answers in the cloud and its cloud executor holds the lease `fl`.
-- This suite then reconstructs pre-0214 local/cloud switching, so keep 0361's
-- automatic saved-policy authority outside the compatibility transaction.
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

create function pg_temp.acquire(p_token text default null) returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_strip_nulls(jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',p_token,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,'definitionRevision',7))))
$$;
create function pg_temp.release(p_token text) returns jsonb language sql as $$
  select atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','release','executorId',current_setting('f.executor'),'protocol',3,'leaseToken',p_token))
$$;
create function pg_temp.cloud_leases() returns bigint language sql as $$
  select count(*) from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid and executor=current_setting('f.executor')::uuid
$$;
create function pg_temp.attestations() returns bigint language sql as $$
  select count(*) from atum_private.cloud_file_lease_attestations where agent=current_setting('f.agent')::uuid and executor=current_setting('f.executor')::uuid
$$;

-- ── The boundary is 0209's ───────────────────────────────────────────────────────────
select ok(has_function_privilege('service_role','atum.cloud_controller_lease(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_lease(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.cloud_controller_lease(uuid,jsonb)','EXECUTE'),
  'only the service composition calls the controller lease');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc where oid='atum.cloud_controller_lease(uuid,jsonb)'::regprocedure),
  'the controller lease keeps its definer and search path');

-- ── An agent that answers in the cloud: unchanged ────────────────────────────────────
create temporary table renewed on commit drop as select pg_temp.acquire((select r->>'leaseToken' from fl)) r;
select is((select r->>'held' from renewed),'true','cloud mode: the cloud holder renews its term');
select is((select r->>'leaseToken' from renewed),(select r->>'leaseToken' from fl),'cloud mode: a renewal keeps the exact term');
select ok((select r ?& array['executorId','acquiredAt','expiresAt','leaseToken','boundary','selection'] and r->'selection'->>'reason'='holder_retained' from renewed),
  'cloud mode: the renewal answer keeps its full shape');
select is(pg_temp.attestations(),1::bigint,'cloud mode: the term stays attested');
select is(pg_temp.release((select r->>'leaseToken' from fl)),'{"held":false}'::jsonb,'cloud mode: an exact-term release keeps its frozen shape');
select is(pg_temp.cloud_leases()+pg_temp.attestations(),0::bigint,'cloud mode: the release frees the lease and its attestation');
create temporary table fresh on commit drop as select pg_temp.acquire() r;
select is((select r->>'held' from fresh),'true','cloud mode: a fresh acquire takes the free lease');
select is((select r->'selection'->>'reason' from fresh),'only_eligible','cloud mode: the fresh term reports its selection');

-- ── Production on 2026-10-10: a `local` agent whose lease a cloud executor holds ──────
-- Written directly, as a pre-0214 controller left it: no switch released this term.
update atum.matrix_agents set answering_mode='local' where principal=current_setting('f.agent')::uuid;
select is(pg_temp.cloud_leases(),1::bigint,'the stuck state: a live cloud term for a local agent');
select throws_ok(format('select atum.cloud_controller_lease(%L,%L)','16100000-0000-4000-8000-000000000001',
  jsonb_build_object('operation','acquire','executorId',current_setting('f.executor'),'protocol',3)),'P0001','matrix_invalid',
  'an invalid request is still invalid before any mode check');
select is(pg_temp.acquire((select r->>'leaseToken' from fresh)),'{"held":false,"reason":"local_answering"}'::jsonb,
  'local mode: the cloud holder''s renewal is refused');
select is(pg_temp.cloud_leases(),0::bigint,'local mode: the refusal drops the cloud term at once');
select is(pg_temp.attestations(),0::bigint,'local mode: the refusal drops the term''s attestation');
select is(pg_temp.acquire(),'{"held":false,"reason":"local_answering"}'::jsonb,'local mode: a fresh cloud acquire is refused');
select is(pg_temp.cloud_leases(),0::bigint,'local mode: a refused acquire writes no lease');

-- A Mac of the owner takes the freed lease straight away, and the cloud cannot touch it.
select set_config('f.mac','21400000-0000-4000-8000-00000000000a',true);
create temporary table mac on commit drop as select atum.matrix_local_executor_begin(current_setting('f.owner')::uuid,
  current_setting('f.mac')::uuid,'enroll',current_setting('f.agent')::uuid,'MAC-A') r;
select atum.matrix_executor_finish(current_setting('f.owner')::uuid,current_setting('f.mac')::uuid,(select (r->>'operationId')::uuid from mac),
  'Session214',clock_timestamp()+interval '30 minutes');
select is(atum.matrix_executor_lease(current_setting('f.owner')::uuid,jsonb_build_object('operation','acquire','executorId',current_setting('f.mac'),'protocol',2))->>'held',
  'true','local mode: the Mac takes the lease at once');
select is(pg_temp.acquire()->>'reason','local_answering','local mode: the cloud is still refused while the Mac holds the lease');
select is(pg_temp.release((select r->>'leaseToken' from fresh)),'{"held":false}'::jsonb,'local mode: a cloud release keeps its frozen shape');
select is((select executor from atum_private.matrix_executor_leases where agent=current_setting('f.agent')::uuid),current_setting('f.mac')::uuid,
  'local mode: neither the refusal nor the release touches the Mac''s lease');

-- ── Moving to the cloud still works ──────────────────────────────────────────────────
select is(atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,current_setting('f.agent')::uuid,'cloud','local')->>'mode','cloud',
  'the switch to cloud needs only the trusted enrollment');
create temporary table moved on commit drop as select pg_temp.acquire() r;
select is((select r->>'held' from moved),'true','cloud mode again: the controller''s next acquire takes the lease');
select is(pg_temp.attestations(),1::bigint,'cloud mode again: the new term is attested');

select * from finish();
rollback;
