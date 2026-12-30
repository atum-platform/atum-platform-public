begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select ok(has_function_privilege('service_role','atum.matrix_app_provider_begin(uuid,uuid,uuid,uuid,text)','execute')
  and not has_function_privilege('anon','atum.matrix_app_provider_begin(uuid,uuid,uuid,uuid,text)','execute')
  and not has_function_privilege('authenticated','atum.matrix_app_provider_begin(uuid,uuid,uuid,uuid,text)','execute'),
  'provider send fence is service-only');
select throws_ok($$select atum.matrix_app_provider_begin(null,null,null,null,null)$$,'P0001','matrix_invalid','null scope rejected');
select throws_ok($$select atum.matrix_app_provider_begin(gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),repeat('a',64))$$,
  'P0001','matrix_denied','no implicit app or owner provisioning');
select ok(relrowsecurity,'invocation ledger retains RLS') from pg_class where oid='atum.matrix_invocations'::regclass;
select * from finish();
rollback;
