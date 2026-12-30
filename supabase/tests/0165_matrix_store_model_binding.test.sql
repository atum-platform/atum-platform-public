begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

-- Exercise the installed migrations and real funded/trusted/dispatched cloud
-- authority. The separate blank-database fixture belongs to the isolated proof
-- runner and must never recreate schemas or functions in this canonical suite.
\ir ../../scripts/cloud-file-test-fixture.sql
select set_config('f.assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);
select set_config('f.lease',(select r->>'leaseToken' from fl),true);
select set_config('f.token_digest',(select token_digest from atum_private.cloud_model_grants where invocation=current_setting('f.invocation')::uuid),true);

create function pg_temp.native_store_binding(lease_token uuid, invocation uuid, room text default '!files:test')
returns jsonb language sql as $$
  select atum.matrix_store_model_binding(current_setting('f.owner')::uuid,
    current_setting('f.assistant')::uuid,current_setting('f.executor')::uuid,room,lease_token,invocation)
$$;
create function pg_temp.cloud_store_binding() returns jsonb language sql as $$
  select atum.matrix_store_cloud_model_binding(current_setting('f.token_digest'),
    '16100000-0000-4000-8000-000000000001',repeat('c',64))
$$;

select is(pg_temp.native_store_binding(current_setting('f.lease')::uuid,null),
  jsonb_build_object('assistantId',current_setting('f.assistant')::uuid,'agentPrincipal',current_setting('f.agent')::uuid,
    'executorId',current_setting('f.executor')::uuid,'conversationId','!files:test'),
  'current owned assistant and live lease bind the exact native execution tuple');
select is(pg_temp.native_store_binding(null,current_setting('f.invocation')::uuid)->>'conversationId','!files:test',
  'the dispatched invocation binds its actual conversation');
select is(pg_temp.cloud_store_binding(),
  jsonb_build_object('owner',current_setting('f.owner')::uuid,'assistantId',current_setting('f.assistant')::uuid,
    'executorId',current_setting('f.executor')::uuid,'conversationId','!files:test'),
  'the real live cloud model grant binds the same owner, assistant and conversation');
select throws_ok($$select pg_temp.native_store_binding(null,current_setting('f.invocation')::uuid,'!wrong:test')$$,
  '42501','matrix_denied','a client cannot select another invocation conversation');
select throws_ok($$select pg_temp.native_store_binding(current_setting('f.lease')::uuid,current_setting('f.invocation')::uuid)$$,
  '42501','matrix_denied','mixed lease and invocation proofs are refused');
select throws_ok($$select pg_temp.native_store_binding(null,null)$$,
  '42501','matrix_denied','a tuple without live execution proof is refused');
select throws_ok($$select atum.matrix_store_model_binding('00000000-0000-4000-8000-000000000000',
  current_setting('f.assistant')::uuid,current_setting('f.executor')::uuid,'!files:test',current_setting('f.lease')::uuid,null)$$,
  '42501','matrix_denied','another principal cannot use this assistant proof');
select throws_ok($$select atum.matrix_store_cloud_model_binding(repeat('d',64),
  '16100000-0000-4000-8000-000000000001',repeat('c',64))$$,
  '42501','matrix_denied','an unknown cloud model token cannot bind private instructions');
select ok(has_function_privilege('service_role','atum.matrix_store_model_binding(uuid,uuid,uuid,text,uuid,uuid)','EXECUTE')
  and has_function_privilege('ledger_service','atum.matrix_store_model_binding(uuid,uuid,uuid,text,uuid,uuid)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_store_model_binding(uuid,uuid,uuid,text,uuid,uuid)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_store_model_binding(uuid,uuid,uuid,text,uuid,uuid)','EXECUTE'),
  'native private binding is restricted to the native and gateway service authorities');
select ok(has_function_privilege('ledger_service','atum.matrix_store_cloud_model_binding(text,uuid,text)','EXECUTE')
  and not has_function_privilege('service_role','atum.matrix_store_cloud_model_binding(text,uuid,text)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_store_cloud_model_binding(text,uuid,text)','EXECUTE'),
  'only the metered gateway authority can use cloud private binding');

update atum.matrix_invocations set expires_at=clock_timestamp()-interval '1 second'
  where fence=current_setting('f.invocation')::uuid;
select throws_ok($$select pg_temp.native_store_binding(null,current_setting('f.invocation')::uuid)$$,
  '42501','matrix_denied','an expired dispatched invocation cannot bind instructions');
update atum_private.matrix_executor_leases set expires_at=clock_timestamp()-interval '1 second'
  where agent=current_setting('f.agent')::uuid;
select throws_ok($$select pg_temp.native_store_binding(current_setting('f.lease')::uuid,null)$$,
  '42501','matrix_denied','an expired lease cannot bind instructions');
select throws_ok($$select pg_temp.cloud_store_binding()$$,
  '42501','matrix_denied','a revoked live cloud grant cannot bind instructions');
select * from finish();
rollback;
