begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select ok(has_function_privilege('service_role',name,'execute')
  and not has_function_privilege('anon',name,'execute')
  and not has_function_privilege('authenticated',name,'execute'),name||' is service-only')
from unnest(array[
  'atum.matrix_app_proxy_context(uuid,uuid)',
  'atum.matrix_assign_participant(uuid,text,text,text,uuid)',
  'atum.matrix_assign_app_proxy(uuid,uuid,text,text,text)',
  'atum.matrix_participant_executor_begin(uuid,uuid,text,uuid,uuid)',
  'atum.matrix_app_executor_begin(uuid,uuid,uuid,uuid,text)',
  'atum.matrix_participant_invocation(uuid,jsonb,uuid,uuid)',
  'atum.matrix_app_invocation(uuid,uuid,jsonb,uuid)',
  'atum.matrix_participant_invocation_result(uuid,text,text,text,uuid)',
  'atum.matrix_app_invocation_result(uuid,uuid,text,text,text)',
  'atum.matrix_app_proxy_revocations(uuid,uuid)'
]) name;
select ok(relrowsecurity,relname||' still has RLS') from pg_class
  where oid in ('atum.matrix_agents'::regclass,'atum.matrix_executors'::regclass,'atum.matrix_invocations'::regclass);
select is(atum.matrix_app_proxy_context(gen_random_uuid(),gen_random_uuid()),null::jsonb,
  'no implicit identity, installation or proxy enrollment');
select * from finish();
rollback;
