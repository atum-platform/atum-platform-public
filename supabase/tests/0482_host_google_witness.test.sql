\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
select ok(exists(select 1 from atum_private.provider_connection_policy where provider='atum_nguyet_thuc_zdr' and google_data='allowed'),'only certified Atum route approved');
select ok(not has_function_privilege('authenticated','atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean)','execute'),'client cannot attest');
select ok(not has_table_privilege('service_role','atum_private.google_model_routes','INSERT'),'bridge role cannot write route tables directly');
select ok(has_function_privilege('service_role','atum.host_google_route(uuid,uuid,text,uuid,uuid,bigint,text,text,text,boolean)','execute'),'trusted bridge can call narrow publisher');
select is(atum_private.agent_runtime_google_refusal(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid),'not_eligible','missing witness refuses');
-- Exercise raw selection while this agent is still unlatched.
create function pg_temp.selection() returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
select is(pg_temp.selection()->>'provider','openrouter','empty selection uses funded default');
insert into atum_private.matrix_chatgpt_model_choices(owner,agent,model,effort)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'gpt-owner-choice','high');
set local role service_role;
select is(pg_temp.selection()->>'provider','openai-codex','native ChatGPT selection survives absent desktop relay');
select is(pg_temp.selection()->>'model','gpt-owner-choice','saved model preserved');
select is(pg_temp.selection()->>'effort','high','saved effort preserved');
reset role;
delete from atum_private.matrix_chatgpt_model_choices
 where owner=current_setting('ch.owner')::uuid and agent=current_setting('ch.agent')::uuid;
insert into atum_private.provider_connections(owner,provider,revision,state,secret_ciphertext,key_version,connected_at)
 values(current_setting('ch.owner')::uuid,'opencode_go',1,'connected',
 'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',32),1,now());
insert into atum_private.matrix_subscription_model_choices(owner,agent,provider,model,effort,connection_revision)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'opencode_go','glm-5.2','high',1);
set local role service_role;
select is(pg_temp.selection(),jsonb_build_object('provider','opencode-go','model','glm-5.2','effort','high'),
 'connected active subscription preserves choice and effort');
reset role;
update atum_private.provider_connections set state='revoked',secret_ciphertext=null,key_version=null,
 connected_at=null,revoked_at=now() where owner=current_setting('ch.owner')::uuid;
set local role service_role;
select is(pg_temp.selection()-'subscription_fallback',jsonb_build_object('provider','openrouter','model','nguyet-thuc','effort','medium'),
 'disconnected subscription resolves to Nguyệt Thực default');
reset role;
update atum_private.provider_connections set state='connected',secret_ciphertext=
 'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',32),key_version=1,
 connected_at=now(),revoked_at=null where owner=current_setting('ch.owner')::uuid;
update atum_private.provider_connection_models set active=false where provider='opencode_go' and model='glm-5.2';
set local role service_role;
select is(pg_temp.selection()->>'model','nguyet-thuc','inactive subscription model resolves to default');
reset role;
update atum_private.provider_connection_models set active=true where provider='opencode_go' and model='glm-5.2';
update atum_private.provider_connections set revision=2 where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.selection()->>'model','nguyet-thuc','stale connection revision resolves to default');
select set_config('ch.other_owner',atum.matrix_resolve_principal('https://chats.invalid','OTHEROWNER')->>'principal',true);
update atum_private.matrix_subscription_model_choices set owner=current_setting('ch.other_owner')::uuid
 where owner=current_setting('ch.owner')::uuid and agent=current_setting('ch.agent')::uuid;
set local role service_role;
select is(pg_temp.selection()->>'provider','openrouter','another owner subscription row is never selected');
select throws_ok($$select atum.host_model_selection(
 '46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.other_owner')::uuid,current_setting('ch.agent')::uuid,1)$$,
 'P0001','runtime_binding_invalid','another owner cannot resolve the agent selection');
reset role;

create function pg_temp.witness(pub boolean default false, g bigint default 1, d text default repeat('b',64))
returns boolean language sql as $$
 select atum.host_google_route('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,g,
 'hermes:test','http://127.0.0.1:18793/v1',d,pub) $$;
select ok(not pg_temp.witness(),'check cannot invent missing witness');
set local role service_role;
select ok(pg_temp.witness(true),'trusted service-role publication succeeds');
select ok(pg_temp.witness(),'exact current witness checked');
reset role;
select ok(not pg_temp.witness(false,1,repeat('c',64)),'route digest mismatch refuses');
select throws_ok($$select pg_temp.witness(false,0)$$,'P0001','runtime_binding_invalid','stale generation refuses');
update atum_private.provider_connection_policy set google_data='unchecked' where provider='atum_nguyet_thuc_zdr';
select ok(not pg_temp.witness(),'revocation immediately blocks replies');
select ok(not pg_temp.witness(true),'publisher cannot override approval revocation');
update atum_private.provider_connection_policy set google_data='allowed' where provider='atum_nguyet_thuc_zdr';
update atum_private.agent_runtime_google_fences set verified_until=now()-interval '1 second';
select ok(not pg_temp.witness(),'expiry refuses');
select throws_ok($$select pg_temp.selection()$$,'42501','google_route_unavailable',
 'latched unattested agent refuses raw selection while MCP is off');
select ok(has_function_privilege('service_role','atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)','execute')
 and not exists(select 1 from unnest(array['anon','authenticated','ledger_service','atum_drive_ingress','public']) r
 where has_function_privilege(r,'atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)','execute')),
 'selection remains service-role-only');
select * from finish();
rollback;
