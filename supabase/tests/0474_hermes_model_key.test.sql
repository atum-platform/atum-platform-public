\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select has_function('atum','host_bridge_start','durable start exists');
select has_function('atum','host_bridge_lease','lease exists');
select has_function('atum','host_alert_record','alert exists');
select set_config('w.owner',atum.matrix_resolve_principal('https://w3.invalid','OWNER')->>'principal',true);
select set_config('w.agent',atum.matrix_assign_agent(current_setting('w.owner')::uuid,'https://w3.invalid','w3-agent','@w3:w3.invalid')::text,true);
insert into atum_private.cloud_controllers(id,capacity) values('45800000-0000-4000-8000-000000000010',10);
insert into atum.matrix_executors(id,owner,agent,device,operation_id,state)
 values('45800000-0000-4000-8000-000000000011',current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'W3',gen_random_uuid(),'active');
insert into atum_private.cloud_enrollments(owner,agent,kind,executor,controller,request_id,request_hash,disclosure_version,state,trust)
 values(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'cloud','45800000-0000-4000-8000-000000000011','45800000-0000-4000-8000-000000000010',gen_random_uuid(),repeat('d',64),1,'active','trusted');
insert into atum_private.agent_runtime(agent,owner,runtime,generation,computer,incarnation,image,home_root,credential_binding)
 values(current_setting('w.agent')::uuid,current_setting('w.owner')::uuid,'hermes',1,'45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002','hermes:test','/agents/w3','opaque');
select atum.agent_runtime_host_register('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64));
create function pg_temp.model_check(g bigint default 1,o uuid default current_setting('w.owner')::uuid)
returns boolean language sql as $$
 select atum.host_model_key_check('45800000-0000-4000-8000-000000000001',
 '45800000-0000-4000-8000-000000000002',repeat('a',64),o,current_setting('w.agent')::uuid,g)
$$;
select ok(has_function_privilege('service_role','atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint)','EXECUTE'),'service role may check');
select ok(not has_function_privilege('authenticated','atum.host_model_key_check(uuid,uuid,text,uuid,uuid,bigint)','EXECUTE'),'client cannot check');
select ok(not has_column_privilege('authenticated','atum_private.hermes_usage_keys','sealed_key','SELECT'),'client cannot read custody');
set local role service_role;
select atum.host_model_key_check('45800000-0000-4000-8000-000000000001',
 '45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,
 current_setting('w.agent')::uuid,1) as allowed \gset
reset role;
select ok(:'allowed'::boolean,'production service-role check succeeds');
select throws_ok($$select pg_temp.model_check(0)$$,'P0001','runtime_binding_invalid','stale generation denied');
select throws_ok($$select pg_temp.model_check(1,gen_random_uuid())$$,'P0001','runtime_binding_invalid','foreign owner denied');
update atum_private.agent_runtime set desired='draining' where agent=current_setting('w.agent')::uuid;
select throws_ok($$select pg_temp.model_check()$$,'P0001','runtime_binding_invalid','draining denied');
update atum_private.agent_runtime set desired='running' where agent=current_setting('w.agent')::uuid;
insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state,sealed_key)
 values(repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'owner',current_setting('w.owner')::uuid,
 '{"final":false,"desired_rev":0}','v1.AAAAAAAAAAAAAAAA.BBBBBBBBBBBBBBBBBBBBBB.CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC');
select throws_ok($$insert into atum_private.hermes_usage_keys(key_hash,payer,agent,audience_type,audience_scope_id,state)
 values(repeat('b',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'owner',current_setting('w.owner')::uuid,'{"final":false}')$$,
 '23505',null,'one nonfinal key per owner');
set local role service_role;
insert into atum_private.hermes_billing_pages(event,key_hash) values('hermes_settlement_failure_page_required',repeat('a',64));
reset role;
select is((select count(*) from atum_private.host_alerts where code='hermes_settlement_failure_page_required'),1::bigint,'billing pages reach existing monitor sink');
select * from finish();
rollback;
