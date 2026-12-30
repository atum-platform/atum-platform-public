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
create function pg_temp.start_attempt(k uuid default '45800000-0000-4000-8000-000000000003',g bigint default 1) returns jsonb language sql as $$
 select atum.host_bridge_start('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'owner',g,k)
$$;
create function pg_temp.lease(action text) returns jsonb language sql as $$
 select atum.host_bridge_lease('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,1,'45800000-0000-4000-8000-000000000004',action)
$$;
select throws_ok($$select atum.host_bridge_start('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),gen_random_uuid(),current_setting('w.agent')::uuid,'owner',1,gen_random_uuid())$$,'P0001','runtime_binding_invalid','foreign owner denied');
select throws_ok($$select atum.host_bridge_lease('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,1,gen_random_uuid(),'invalid')$$,'P0001','runtime_invalid','invalid lease action');
do $$ begin perform set_config('w.start',pg_temp.start_attempt()::text,true); end $$;
select is(pg_temp.start_attempt(),current_setting('w.start')::jsonb,'identical key returns same credential');
select ok((current_setting('w.start')::jsonb->>'expires_at')::timestamptz between clock_timestamp()+interval '298 seconds' and clock_timestamp()+interval '301 seconds','300 second start');
select throws_ok($$select pg_temp.start_attempt('45800000-0000-4000-8000-000000000003',2)$$,'P0001','idempotency_conflict','key body conflict');
select throws_ok($$select pg_temp.start_attempt(gen_random_uuid(),2)$$,'55000','runtime_stale','stale generation');
select throws_ok($$select atum.agent_runtime_host_snapshot('45800000-0000-4000-8000-000000000001',gen_random_uuid(),repeat('a',64))$$,'P0001','runtime_host_denied','old incarnation');
select throws_ok($$select atum.agent_runtime_credential_check('bad')$$,'P0001','runtime_credential_denied','bad credential');
select is(atum.agent_runtime_credential_check(current_setting('w.start')::jsonb->>'credential')->>'agent',current_setting('w.agent'),'bearer check');
select ok(not (atum.agent_runtime_credential_renew(current_setting('w.start')::jsonb->>'credential') ? 'credential'),'renew same token');
select lives_ok($$select pg_temp.lease('acquire')$$,'lease acquire');
select lives_ok($$select pg_temp.lease('renew')$$,'lease renew');
select throws_ok($$select pg_temp.start_attempt(gen_random_uuid())$$,'P0001','runtime_busy','lease excludes start');
select throws_ok($$select atum.agent_runtime_begin(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,1,'controller',null)$$,'P0001','runtime_busy','lease excludes handover');
select lives_ok($$select pg_temp.lease('release')$$,'lease release');
select lives_ok($$select pg_temp.lease('release')$$,'lease release replay');
select throws_ok($$select pg_temp.lease('renew')$$,'55000','runtime_stale','released lease cannot renew');
select lives_ok($$select atum.host_alert_record('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'runtime_fenced','2026-11-13T00:00:00Z',false)$$,'record alert');
select lives_ok($$select atum.host_alert_record('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'runtime_fenced','2026-11-13T00:00:00Z',false)$$,'replay alert');
select is((select count(*)::integer from atum_private.host_alerts),1,'one authoritative alert');
update atum_private.agent_runtime_credentials set expires_at=clock_timestamp()-interval '1 second';
select throws_ok($$select atum.agent_runtime_credential_renew(current_setting('w.start')::jsonb->>'credential')$$,'P0001','runtime_credential_denied','expired bearer cannot renew');
update atum_private.host_start_receipts set expires_at=clock_timestamp()-interval '1 second';
select throws_ok($$select pg_temp.start_attempt()$$,'P0001','attempt_expired','expired attempt cannot replay');
select lives_ok($$select atum.host_bridge_stop('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,1)$$,'stop');
select lives_ok($$select atum.host_bridge_stop('45800000-0000-4000-8000-000000000001','45800000-0000-4000-8000-000000000002',repeat('a',64),current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,1)$$,'stop replay');
select throws_ok($$select pg_temp.start_attempt(gen_random_uuid())$$,'55000','runtime_stale','stopped runtime refuses start');

update atum_private.agent_runtime set desired='running';
update atum_private.cloud_enrollments set trust='pending' where agent=current_setting('w.agent')::uuid;
select throws_ok($$select atum.agent_runtime_guard(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'hermes',1,'45800000-0000-4000-8000-000000000001')$$,'P0001','runtime_ineligible','removed enrollment');
update atum_private.cloud_enrollments set trust='trusted' where agent=current_setting('w.agent')::uuid;
update atum.principals set state='suspended' where id=current_setting('w.owner')::uuid;
select throws_ok($$select atum.agent_runtime_guard(current_setting('w.owner')::uuid,current_setting('w.agent')::uuid,'hermes',1,'45800000-0000-4000-8000-000000000001')$$,'P0001','matrix_denied','suspended owner');
select ok(not has_table_privilege('authenticated','atum_private.host_start_receipts','SELECT'),'receipt client deny');
select ok(not has_table_privilege('service_role','atum_private.host_start_receipts','SELECT'),'RPC-only secret custody');
select ok(not has_function_privilege('authenticated','atum.host_bridge_start(uuid,uuid,text,uuid,uuid,text,bigint,uuid)','EXECUTE'),'start RPC client deny');
select ok((select relrowsecurity from pg_class where oid='atum_private.host_alerts'::regclass),'alert RLS');
select * from finish();
rollback;
