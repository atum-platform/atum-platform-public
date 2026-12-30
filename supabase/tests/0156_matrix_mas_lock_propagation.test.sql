begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

select has_function('atum','matrix_executor_mas_binding',array['uuid','uuid','uuid','uuid','boolean'],'canonical executor status-read seam exists');
select has_function('atum','matrix_app_provider_mas_binding',array['uuid','uuid','uuid'],'provider fence status-read seam exists');
select has_function('atum','matrix_suspend_mas_participant',array['uuid','uuid','text','text'],'exact MAS-binding suspension exists');
select ok(has_function_privilege(r,f,'EXECUTE')=(r='service_role'),f||case when r='service_role'
  then ' grants service-role execution' else ' refuses '||r||' execution' end)
  from unnest(array['atum.matrix_executor_mas_binding(uuid,uuid,uuid,uuid,boolean)',
    'atum.matrix_app_provider_mas_binding(uuid,uuid,uuid)','atum.matrix_suspend_mas_participant(uuid,uuid,text,text)']) f,
    unnest(array['public','anon','authenticated','service_role']) r;
select is((select count(*) from pg_proc where oid in ('atum.matrix_executor_mas_binding(uuid,uuid,uuid,uuid,boolean)'::regprocedure,
  'atum.matrix_app_provider_mas_binding(uuid,uuid,uuid)'::regprocedure,'atum.matrix_suspend_mas_participant(uuid,uuid,text,text)'::regprocedure)
  and prosecdef),0::bigint,'all new RPCs use caller rights, not public definer authority');
select is((select count(*) from pg_proc p where oid in ('atum.matrix_executor_mas_binding(uuid,uuid,uuid,uuid,boolean)'::regprocedure,
  'atum.matrix_app_provider_mas_binding(uuid,uuid,uuid)'::regprocedure,'atum.matrix_suspend_mas_participant(uuid,uuid,text,text)'::regprocedure)
  and not exists(select 1 from unnest(p.proconfig) c where c='search_path=pg_catalog, pg_temp')),0::bigint,
  'every new RPC fixes pg_catalog first and pg_temp last');
select throws_ok($$select atum.matrix_executor_mas_binding(null,null)$$,'P0001','matrix_invalid','null executor scope refused');
select throws_ok($$select atum.matrix_app_provider_mas_binding(null,null,null)$$,'P0001','matrix_invalid','null provider scope refused');
select throws_ok($$select atum.matrix_suspend_mas_participant(null,null,null,null)$$,'P0001','matrix_invalid','null suspension scope refused');

select set_config('t.owner',atum.matrix_resolve_principal('https://lock156.example/','Human156')->>'principal',true);
select set_config('t.other',atum.matrix_resolve_principal('https://lock156.example/','Other156')->>'principal',true);
select set_config('t.agent',atum.matrix_assign_agent(current_setting('t.owner')::uuid,'https://lock156.example/','Agent156','@agent156:example')::text,true);
select set_config('t.other_agent',atum.matrix_assign_agent(current_setting('t.other')::uuid,'https://lock156.example/','OtherAgent156','@otheragent156:example')::text,true);
select set_config('t.req',gen_random_uuid()::text,true);
select set_config('t.second_user','@'||(atum.matrix_agent_create_begin(current_setting('t.owner')::uuid,current_setting('t.req')::uuid,'Second')
  ->>'username')||':example',true);
select set_config('t.second',atum.matrix_agent_create_finish(current_setting('t.owner')::uuid,current_setting('t.req')::uuid,
  'https://lock156.example/','SecondAgent156',current_setting('t.second_user'))->'agent'->>'principal',true);
select set_config('t.ex','15600000-0000-4000-8000-000000000001',true);
select set_config('t.new','15600000-0000-4000-8000-000000000002',true);
select is(atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.new')::uuid,null,null,true),
  jsonb_build_object('issuer','https://lock156.example/','masUser','Agent156','agentPrincipal',current_setting('t.agent')::uuid,'appId',null),
  'preflight of a new UUID selects only the canonical default target');
select ok(not exists(select 1 from atum.matrix_executors where id=current_setting('t.new')::uuid),
  'preflight leaves no executor or pending session behind');
select is(atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.new')::uuid,current_setting('t.second')::uuid,null,true)
  ->>'masUser','SecondAgent156','new named enrollment selects its exact owned canonical agent');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.new')::uuid,
  current_setting('t.other_agent')::uuid,null,true)$$,'P0001','matrix_denied','a new enrollment never selects someone else''s agent');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.new')::uuid)$$,
  'P0001','matrix_denied','positive admission never fabricates an executor');
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,session_id,expires_at) values
  (current_setting('t.ex')::uuid,current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'LOCK156-ONE',gen_random_uuid(),'active','Session156',clock_timestamp()+interval '1 hour'),
  ('15600000-0000-4000-8000-000000000003',current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'LOCK156-CREATING',gen_random_uuid(),'creating',null,null),
  ('15600000-0000-4000-8000-000000000004',current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'LOCK156-ROTATING',gen_random_uuid(),'rotating','Rotating156',clock_timestamp()+interval '1 hour'),
  ('15600000-0000-4000-8000-000000000005',current_setting('t.owner')::uuid,current_setting('t.second')::uuid,'LOCK156-SECOND',gen_random_uuid(),'active','Second156',clock_timestamp()+interval '1 hour'),
  ('15600000-0000-4000-8000-000000000006',current_setting('t.other')::uuid,current_setting('t.other_agent')::uuid,'LOCK156-OTHER',gen_random_uuid(),'active','Other156',clock_timestamp()+interval '1 hour'),
  ('15600000-0000-4000-8000-000000000007',current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'LOCK156-EXPIRED',gen_random_uuid(),'active','Expired156',clock_timestamp()-interval '1 second'),
  ('15600000-0000-4000-8000-000000000008',current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'LOCK156-REVOKED',gen_random_uuid(),'revoked','Revoked156',null);
select is(atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.ex')::uuid)->>'agentPrincipal',
  current_setting('t.agent'),'an existing executor resolves exactly its original agent');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.other')::uuid,current_setting('t.ex')::uuid)$$,
  'P0001','matrix_denied','a different owner cannot read the canonical binding');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.ex')::uuid,
  current_setting('t.second')::uuid,null,true)$$,'P0001','matrix_denied','enrollment cannot switch an existing executor to another agent');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.ex')::uuid,
  current_setting('t.agent')::uuid)$$,'P0001','matrix_invalid','positive admission cannot supply an alternative target');
select lives_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,'15600000-0000-4000-8000-000000000003',null,null,true)$$,
  'enrollment may inspect a canonical creating executor');
select lives_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,'15600000-0000-4000-8000-000000000004',null,null,true)$$,
  'enrollment may inspect a canonical rotating executor');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,'15600000-0000-4000-8000-000000000007')$$,
  'P0001','matrix_denied','an expired executor grants no positive admission lookup');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,'15600000-0000-4000-8000-000000000008',null,null,true)$$,
  'P0001','matrix_denied','a withdrawn executor never gets a fresh enrollment preflight');

select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,
  'https://foreign.example/','Agent156')$$,'P0001','matrix_denied','wrong issuer suspends nothing');
select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,
  'https://lock156.example/','OtherAgent156')$$,'P0001','matrix_denied','wrong MAS subject suspends nothing');
select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.second')::uuid,
  'https://lock156.example/','Agent156')$$,'P0001','matrix_denied','wrong expected principal suspends nothing');
select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.other')::uuid,current_setting('t.agent')::uuid,
  'https://lock156.example/','Agent156')$$,'P0001','matrix_denied','wrong owner suspends nothing');
select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.owner')::uuid,
  'https://lock156.example/','Human156')$$,'P0001','matrix_denied','a human is never a target');
select ok((atum.matrix_executor_lease(current_setting('t.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('t.ex'),'protocol',2))->>'held')::boolean,
  'already-issued executor holds a real answering lease before lock propagation');
select ok(atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,
  'https://lock156.example/','Agent156'),'exact trusted MAS tuple suspends its canonical participant');
select ok(atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,
  'https://lock156.example/','Agent156'),'the same lock observation replays idempotently');
select is((select count(*) from atum.matrix_executors where agent=current_setting('t.agent')::uuid and state not in ('revoking','revoked')),
  0::bigint,'0153 atomically withdraws active, creating, rotating and expired executors');
select ok(not exists(select 1 from atum_private.matrix_executor_leases where agent=current_setting('t.agent')::uuid),
  '0153 releases the uncontended answering lease in the same transaction');
select is((select state from atum.principals where id=current_setting('t.owner')::uuid),'active','the human owner stays active');
select is((select count(*) from atum.matrix_executors where id in ('15600000-0000-4000-8000-000000000005',
  '15600000-0000-4000-8000-000000000006') and state='active'),2::bigint,'the sibling agent and another person remain untouched');
select throws_ok($$select atum.matrix_executor_lease(current_setting('t.owner')::uuid,
  jsonb_build_object('operation','acquire','executorId',current_setting('t.ex'),'protocol',2))$$,
  'P0001','matrix_denied','withdrawn executor cannot renew its lease');
select throws_ok($$select atum.matrix_invocation(current_setting('t.owner')::uuid,jsonb_build_object('operation','claim',
  'executorId',current_setting('t.ex'),'roomId','!lock156:example','eventId','$blocked','requestHash',repeat('a',64),
  'senderDevice','OWNER','protocol',2,'admission','interactive'))$$,'P0001','matrix_denied','withdrawn executor cannot admit an interactive turn');
select throws_ok($$select atum.matrix_agent_identity(current_setting('t.owner')::uuid,current_setting('t.ex')::uuid)$$,
  'P0001','matrix_denied','withdrawn executor cannot initialize identity');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.new')::uuid,null,null,true)$$,
  'P0001','matrix_denied','a suspended target blocks new enrollment before a session exists');
select throws_ok($$select atum.matrix_executor_begin(current_setting('t.owner')::uuid,current_setting('t.ex')::uuid,'enroll')$$,
  'P0001','matrix_denied','a suspended target cannot rotate a known session');
select is((select state from atum.principals where id=current_setting('t.agent')::uuid),'suspended',
  'an external unlock alone does not change the domain state');
update atum.principals set state='active' where id=current_setting('t.agent')::uuid;
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.ex')::uuid)$$,
  'P0001','matrix_denied','even a separate explicit restore revives no old executor');
select lives_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.new')::uuid,null,null,true)$$,
  'a separately restored target permits only new enrollment');
update atum.matrix_agents set mas_user='ChangedSecond156' where principal=current_setting('t.second')::uuid;
select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.second')::uuid,
  'https://lock156.example/','SecondAgent156')$$,'P0001','matrix_denied','a stale status observation cannot suspend a replaced canonical binding');
select is((select state from atum.principals where id=current_setting('t.second')::uuid),'active','CAS mismatch leaves the replacement active');

-- Legitimate MAS-bound app proxies have kind app; they are not the external provider.
select set_config('t.app','15600000-0000-4000-8000-0000000000a0',true);
select set_config('t.proxy','15600000-0000-4000-8000-0000000000a1',true);
select set_config('t.version','15600000-0000-4000-8000-0000000000a2',true);
select set_config('t.app_ex','15600000-0000-4000-8000-0000000000a3',true);
select set_config('t.fence','15600000-0000-4000-8000-0000000000a4',true);
insert into atum.apps(id,slug,display_name,verification_tier) values
  (current_setting('t.app')::uuid,'lock156-app','Lock156 external provider','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
  values(current_setting('t.version')::uuid,current_setting('t.app')::uuid,'1.0.0','internal',2,repeat('4',64),'approved','passed',repeat('5',64));
update atum.apps set active_version_id=current_setting('t.version')::uuid,status='active' where id=current_setting('t.app')::uuid;
select set_config('t.installation',(select installation_id::text from atum.matrix_app_installation(current_setting('t.owner')::uuid,
  current_setting('t.app')::uuid)),true);
insert into atum.principals(id,kind) values(current_setting('t.proxy')::uuid,'app');
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,app_id,installation_id) values
  (current_setting('t.owner')::uuid,current_setting('t.proxy')::uuid,'https://lock156.example/','Proxy156','@proxy156:example',
   current_setting('t.app')::uuid,current_setting('t.installation')::uuid);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state,session_id,expires_at,app_version,link_epoch) values
  (current_setting('t.app_ex')::uuid,current_setting('t.owner')::uuid,current_setting('t.proxy')::uuid,'LOCK156-PROXY',gen_random_uuid(),
   'active','ProxySession156',clock_timestamp()+interval '1 hour',current_setting('t.version')::uuid,1);
insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at,app_version,link_epoch) values
  ('!lock156:example','$app',current_setting('t.proxy')::uuid,current_setting('t.owner')::uuid,current_setting('t.app_ex')::uuid,
   repeat('a',64),'OWNER','LOCK156-PROXY',current_setting('t.fence')::uuid,'dispatched',clock_timestamp()+interval '120 seconds',current_setting('t.version')::uuid,1);
select is(atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.new')::uuid,null,current_setting('t.app')::uuid,true)
  ->>'masUser','Proxy156','new app enrollment reads the canonical MAS-bound proxy');
select is(atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.app_ex')::uuid,null,current_setting('t.app')::uuid)
  ->>'agentPrincipal',current_setting('t.proxy'),'an issued app executor resolves its proxy, not a local agent');
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.app_ex')::uuid)$$,
  'P0001','matrix_denied','a local route cannot borrow an app executor');
select is(atum.matrix_app_provider_mas_binding(current_setting('t.owner')::uuid,current_setting('t.app')::uuid,current_setting('t.fence')::uuid)
  ->>'masUser','Proxy156','a provider fence resolves exactly its MAS proxy through the issued executor');
select throws_ok($$select atum.matrix_app_provider_mas_binding(current_setting('t.other')::uuid,current_setting('t.app')::uuid,current_setting('t.fence')::uuid)$$,
  'P0001','matrix_denied','another owner cannot use a provider fence');
select throws_ok($$select atum.matrix_app_provider_mas_binding(current_setting('t.owner')::uuid,gen_random_uuid(),current_setting('t.fence')::uuid)$$,
  'P0001','matrix_denied','another app cannot use a provider fence');
select throws_ok($$select atum.matrix_app_provider_mas_binding(current_setting('t.owner')::uuid,current_setting('t.app')::uuid,gen_random_uuid())$$,
  'P0001','matrix_denied','unknown provider fence creates nothing');
update atum.matrix_invocations set agent=current_setting('t.second')::uuid where fence=current_setting('t.fence')::uuid;
select throws_ok($$select atum.matrix_app_provider_mas_binding(current_setting('t.owner')::uuid,current_setting('t.app')::uuid,current_setting('t.fence')::uuid)$$,
  'P0001','matrix_denied','a fence cannot change its executor''s canonical target');
update atum.matrix_invocations set agent=current_setting('t.proxy')::uuid where fence=current_setting('t.fence')::uuid;
select ok(atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.proxy')::uuid,
  'https://lock156.example/','Proxy156'),'the exact MAS app participant can be suspended too');
select is((select state from atum.matrix_executors where id=current_setting('t.app_ex')::uuid),'revoking','0153 withdraws the proxy executor');
select is((select state from atum.principals where id=current_setting('t.owner')::uuid),'active','proxy suspension never suspends its human');
select is((select state from atum.matrix_executors where id='15600000-0000-4000-8000-000000000005'),'active','proxy suspension never withdraws a local sibling');
select throws_ok($$select atum.matrix_app_provider_mas_binding(current_setting('t.owner')::uuid,current_setting('t.app')::uuid,current_setting('t.fence')::uuid)$$,
  'P0001','matrix_denied','a withdrawn proxy can no longer reach provider delivery');
select is((select status::text from atum.apps where id=current_setting('t.app')::uuid),'active','the external provider registry is never a MAS suspension target');

-- Even a corrupt trusted-service binding cannot turn this operator seam into human moderation.
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user) values
  (current_setting('t.owner')::uuid,current_setting('t.other')::uuid,'https://lock156.example/','CorruptHuman156','@corrupt156:example');
select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.other')::uuid,
  'https://lock156.example/','CorruptHuman156')$$,'P0001','matrix_denied','kind guard refuses a human even when a trusted mapping is corrupt');
select is((select state from atum.principals where id=current_setting('t.other')::uuid),'active','the corrupt mapping did not suspend a human');

set local role service_role;
select lives_ok($$select atum.matrix_executor_mas_binding(current_setting('t.other')::uuid,'15600000-0000-4000-8000-000000000006')$$,
  'real service role can read a valid canonical binding');
select ok(atum.matrix_suspend_mas_participant(current_setting('t.other')::uuid,current_setting('t.other_agent')::uuid,
  'https://lock156.example/','OtherAgent156'),'real service role can suspend its exact canonical MAS participant');
select is((select state from atum.matrix_executors where id='15600000-0000-4000-8000-000000000006'),'revoking',
  'real service-role suspension executes existing durable executor withdrawal');
select is((select state from atum.principals where id=current_setting('t.other')::uuid),'active',
  'real service-role suspension leaves its human owner active');
set local role authenticated;
select throws_ok($$select atum.matrix_executor_mas_binding(current_setting('t.owner')::uuid,current_setting('t.new')::uuid)$$,'42501',null,
  'authenticated cannot call executor lookup');
select throws_ok($$select atum.matrix_app_provider_mas_binding(current_setting('t.owner')::uuid,current_setting('t.app')::uuid,current_setting('t.fence')::uuid)$$,
  '42501',null,'authenticated cannot call provider lookup');
select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'https://lock156.example/','Agent156')$$,
  '42501',null,'authenticated cannot call suspension');
set local role anon;
select throws_ok($$select atum.matrix_suspend_mas_participant(current_setting('t.owner')::uuid,current_setting('t.agent')::uuid,'https://lock156.example/','Agent156')$$,
  '42501',null,'anon cannot call suspension');
reset role;
select * from finish();
rollback;
