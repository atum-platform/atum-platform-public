begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(3);
\ir ../../scripts/cloud-file-test-fixture.sql

create temporary table status_samples on commit drop as
  select atum.matrix_execution_status(
    current_setting('f.owner')::uuid,current_setting('f.agent')::uuid
  ) value
  from generate_series(1,25);

select is((select value->>'profile' from status_samples limit 1),'atum.execution-status/1',
  'the hotfix preserves the frozen status profile');
select ok(not exists(
    select 1 from status_samples s
    cross join lateral jsonb_each(s.value->'destinations') destination
    where (destination.value->>'observedAt')::bigint>(s.value->>'asOf')::bigint
  ),'every destination observation is at or before its enclosing asOf clock');
select ok(has_function_privilege('service_role','atum.matrix_execution_status(uuid,uuid)','EXECUTE')
    and not has_function_privilege('authenticated','atum.matrix_execution_status(uuid,uuid)','EXECUTE'),
  'the clock repair preserves the private service composition boundary');

select * from finish();
rollback;
