begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select ok(not has_function_privilege('anon','atum.matrix_invocation_result(uuid,text,text,text)','execute')
  and not has_function_privilege('authenticated','atum.matrix_invocation_result(uuid,text,text,text)','execute'),
  'only the service boundary may read result bindings');
select ok(has_function_privilege('service_role','atum.matrix_invocation_result(uuid,text,text,text)','execute'),
  'service has read-only recovery RPC');
select set_config('test.owner',(atum.matrix_resolve_principal('https://recovery.example','owner')->>'principal'),true);
select set_config('test.other',(atum.matrix_resolve_principal('https://recovery.example','other')->>'principal'),true);
select set_config('test.agent',atum.matrix_assign_agent(current_setting('test.owner')::uuid,
  'https://recovery.example','agent-mas','@agent:recovery.example')::text,true);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,expires_at)
  values('13300000-0000-4000-8000-000000000001',current_setting('test.owner')::uuid,current_setting('test.agent')::uuid,
  'OLD-AGENT',gen_random_uuid(),'revoked',now()-interval '1 hour');
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,transaction_id)
  values('!room:recovery.example','$request',current_setting('test.agent')::uuid,current_setting('test.owner')::uuid,
  '13300000-0000-4000-8000-000000000001',repeat('a',64),'OLD-HUMAN','OLD-AGENT',
  '13300000-0000-4000-8000-000000000002','completed',now()-interval '1 hour','13300000-0000-4000-8000-000000000003');
create temporary table before_recovery as select * from atum.matrix_invocations;
set local role service_role;
select is(atum.matrix_invocation_result(current_setting('test.owner')::uuid,'!room:recovery.example','$request',repeat('a',64)),
  jsonb_build_object('state','completed','owner',current_setting('test.owner'),'roomId','!room:recovery.example',
  'eventId','$request','requestHash',repeat('a',64),'invocationId','13300000-0000-4000-8000-000000000002',
  'senderDevice','OLD-HUMAN','agentUserId','@agent:recovery.example','agentDevice','OLD-AGENT',
  'transactionId','13300000-0000-4000-8000-000000000003'),
  'expired/revoked executor does not erase original result binding; no credentials or plaintext');
select is(atum.matrix_invocation_result(current_setting('test.other')::uuid,'!room:recovery.example','$request',repeat('a',64)),
  '{"state":"unknown"}'::jsonb,'another principal cannot discover the result');
select is(atum.matrix_invocation_result(current_setting('test.owner')::uuid,'!other:recovery.example','$request',repeat('a',64)),
  '{"state":"unknown"}'::jsonb,'another room cannot resolve the result');
select is(atum.matrix_invocation_result(current_setting('test.owner')::uuid,'!room:recovery.example','$request',repeat('b',64)),
  '{"state":"unknown"}'::jsonb,'changed request cannot resolve the result');
reset role;
select results_eq('select * from atum.matrix_invocations','select * from before_recovery','recovery never mutates the durable ledger');
update atum.matrix_invocations set state='dispatched',transaction_id=null where event='$request' and room='!room:recovery.example';
select is(atum.matrix_invocation_result(current_setting('test.owner')::uuid,'!room:recovery.example','$request',repeat('a',64))->>'state',
  'dispatched','uncertain execution remains uncertain');
update atum.principals set state='suspended' where id=current_setting('test.owner')::uuid;
select throws_ok($$select atum.matrix_invocation_result(current_setting('test.owner')::uuid,'!room:recovery.example','$request',repeat('a',64))$$,
  'P0001','matrix_denied','suspended owner denied');
select * from finish();
rollback;
