begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(20);

-- One answering executor per assistant: acquired per session, renewed, released,
-- taken over only after it lapses, and never by a foreign or retired executor.
select has_function('atum','matrix_executor_lease',array['uuid','jsonb'],'the lease is exposed');
select ok(has_function_privilege('service_role','atum.matrix_executor_lease(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_executor_lease(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_executor_lease(uuid,jsonb)','EXECUTE')
  and not has_function_privilege('public','atum.matrix_executor_lease(uuid,jsonb)','EXECUTE'),
  'only the service authority can use the lease');
select ok(not has_table_privilege('service_role','atum_private.matrix_executor_leases','SELECT'),
  'leases are reachable only through the function');
select is((select count(*) from pg_proc p where p.oid = 'atum.matrix_executor_lease(uuid,jsonb)'::regprocedure
  and not exists (select 1 from unnest(coalesce(p.proconfig, '{}')) c where c like 'search_path=%pg_temp')), 0::bigint,
  'the lease function searches pg_temp last');

select set_config('test.owner',(atum.matrix_resolve_principal('https://lease.example','owner')->>'principal'),true);
select set_config('test.other',(atum.matrix_resolve_principal('https://lease.example','other')->>'principal'),true);
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://lease.example','agent-mas','@agent:lease.example')::text,true);
select set_config('test.other_agent',atum.matrix_assign_agent(current_setting('test.other')::uuid,
  'https://lease.example','agent-other','@agent-other:lease.example')::text,true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at) values
  ('14500000-0000-4000-8000-00000000000a',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,'MAC-A',gen_random_uuid(),'active',now()+interval '1 hour'),
  ('14500000-0000-4000-8000-00000000000b',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,'MAC-B',gen_random_uuid(),'active',now()+interval '1 hour'),
  ('14500000-0000-4000-8000-00000000000c',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,'MAC-OLD',gen_random_uuid(),'revoked',now()-interval '1 hour'),
  ('14500000-0000-4000-8000-00000000000d',current_setting('test.other')::uuid,current_setting('test.other_agent')::uuid,'OTHER-MAC',gen_random_uuid(),'active',now()+interval '1 hour');

create temporary table first_grant on commit drop as
  select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
    '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000a"}') as g;
select is((select (g->>'held')::boolean from first_grant), true, 'a free lease is granted');
select ok((select (g->>'expiresAt')::bigint - (g->>'acquiredAt')::bigint between 89000 and 91000 from first_grant),
  'it lasts about 90 seconds');

select is((atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000b"}')->>'held')::boolean, false,
  'a second executor stays quiet while the lease is held');
select ok((atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000b"}')->>'until') is not null,
  'it learns when the lease could lapse');

create temporary table renewed on commit drop as
  select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
    '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000a"}') as g;
select is((select (g->>'held')::boolean from renewed), true, 'the holder renews');
select is((select g->>'acquiredAt' from renewed), (select g->>'acquiredAt' from first_grant),
  'renewal keeps the session start, so earlier messages stay this executor''s');

-- The holder goes quiet: the lease lapses and the other executor takes over as a new session.
update atum_private.matrix_executor_leases set expires_at = now() - interval '1 second';
create temporary table takeover on commit drop as
  select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
    '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000b"}') as g;
select is((select (g->>'held')::boolean from takeover), true, 'a lapsed lease can be taken over');
select is((select executor::text from atum_private.matrix_executor_leases),
  '14500000-0000-4000-8000-00000000000b', 'the new holder is recorded');
select is((atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000a"}')->>'held')::boolean, false,
  'the former holder now stays quiet');

select is((atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"release","executorId":"14500000-0000-4000-8000-00000000000a"}')->>'held')::boolean, false,
  'a non-holder''s release changes nothing');
select is((select count(*) from atum_private.matrix_executor_leases), 1::bigint, 'the holder keeps the lease');
select is((atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"release","executorId":"14500000-0000-4000-8000-00000000000b"}')->>'held')::boolean, false,
  'the holder releases');
select is((select count(*) from atum_private.matrix_executor_leases), 0::bigint, 'a released lease is free');

select throws_ok($$select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000c"}')$$,
  'matrix_denied', 'a retired executor cannot take the lease');
select throws_ok($$select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000d"}')$$,
  'matrix_denied', 'another person''s executor cannot take the lease');
select throws_ok($$select atum.matrix_executor_lease(current_setting('test.owner')::uuid,
  '{"operation":"acquire","executorId":"14500000-0000-4000-8000-00000000000a","roomId":"!x"}')$$,
  'matrix_invalid', 'unexpected fields are refused');

select * from finish();
rollback;
