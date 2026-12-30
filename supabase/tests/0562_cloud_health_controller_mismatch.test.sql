begin;
set local search_path = public, extensions;
select plan(11);
\ir ../../scripts/cloud-file-test-fixture.sql

select ok(has_function_privilege('ledger_monitor', 'atum.cloud_health()', 'EXECUTE'),
  'the monitor retains metric access');
select ok(not has_function_privilege('anon', 'atum.cloud_health()', 'EXECUTE'),
  'anonymous callers cannot read cloud health');
select ok(not has_function_privilege('authenticated', 'atum.cloud_health()', 'EXECUTE'),
  'browser members cannot read cloud health');
select ok(not has_function_privilege('service_role', 'atum.cloud_health()', 'EXECUTE'),
  'the existing service-role restriction remains in force');

create function pg_temp.mismatches() returns integer language sql as $$
  select (atum.cloud_health() #>> '{cloud,enrollment_executor_mismatch}')::integer
$$;

select is(pg_temp.mismatches(), 0, 'an active controller executor satisfies the enrollment');
update atum.matrix_executors set state = 'revoking' where id = current_setting('f.executor')::uuid;
select is(pg_temp.mismatches(), 1, 'a revoking executor is a mismatch for an implicit controller runtime');
update atum.matrix_executors set state = 'revoked' where id = current_setting('f.executor')::uuid;
select is(pg_temp.mismatches(), 1, 'a revoked executor remains a mismatch for the controller');

-- Model a prepared cutover so 0466's trigger can verify the fixture receipt.
insert into atum_private.agent_runtime (
  owner, agent, runtime, state, desired, handover, target_runtime, ratelimit_override_receipt
)
select owner, principal, 'controller', 'moving', 'stopped', gen_random_uuid(), 'hermes',
       jsonb_build_object('matrix_user', matrix_user, 'override', '{"messages_per_second":0,"burst_count":0}'::jsonb,
                          'cleanup', 'complete')
from atum.matrix_agents where principal = current_setting('f.agent')::uuid;
select is(pg_temp.mismatches(), 1, 'a pending move to Hermes retains controller authority');

update atum_private.agent_runtime
set runtime = 'hermes', computer = gen_random_uuid(), state = 'active', desired = 'running',
    handover = null, target_runtime = null
where agent = current_setting('f.agent')::uuid;
select is(pg_temp.mismatches(), 0, 'a committed Hermes runtime needs no legacy executor');

update atum_private.agent_runtime
set state = 'moving', desired = 'draining', handover = gen_random_uuid(), target_runtime = 'controller'
where agent = current_setting('f.agent')::uuid;
select is(pg_temp.mismatches(), 0, 'a pending rollback retains committed Hermes authority');

update atum_private.agent_runtime
set runtime = 'controller', state = 'active', desired = 'running', handover = null, target_runtime = null
where agent = current_setting('f.agent')::uuid;
select is(pg_temp.mismatches(), 1, 'a committed rollback restores the controller check');

select * from finish();
rollback;
