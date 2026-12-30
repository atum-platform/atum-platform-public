\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir fixtures/0465_hermes_chats.seed.sql
create function pg_temp.selection() returns jsonb language sql as $$
 select atum.host_model_selection('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',
 repeat('a',64),current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
select is(pg_temp.selection(),jsonb_build_object('provider','openrouter','model','nguyet-thuc','effort','medium'),
 'empty selection uses funded default without marker');
insert into atum_private.matrix_chatgpt_model_choices(owner,agent,model,effort)
 values(current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,'gpt-owner-choice','high');
set local role service_role;
select is(pg_temp.selection()->>'provider','openai-codex','native ChatGPT selection survives absent desktop relay');
select is(pg_temp.selection()->>'model','gpt-owner-choice','saved model preserved');
select is(pg_temp.selection()->>'effort','high','saved effort preserved');
select ok(not (pg_temp.selection() ? 'subscription_fallback'),'ChatGPT has no fallback marker');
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
select is(pg_temp.selection(),jsonb_build_object('provider','openrouter','model','nguyet-thuc','effort','medium',
 'subscription_fallback',jsonb_build_object('plan','opencode_go','reason','unavailable','servedBy','nguyet-thuc')),
 'disconnected subscription resolves to Nguyệt Thực default');
reset role;
update atum_private.provider_connections set state='connected',secret_ciphertext=
 'v1.'||repeat('a',16)||'.'||repeat('b',22)||'.'||repeat('c',32),key_version=1,
 connected_at=now(),revoked_at=null where owner=current_setting('ch.owner')::uuid;
update atum_private.provider_connection_models set active=false where provider='opencode_go' and model='glm-5.2';
set local role service_role;
select is(pg_temp.selection()->>'model','nguyet-thuc','inactive subscription model resolves to default');
select is(pg_temp.selection()->'subscription_fallback'->>'reason','unavailable','inactive model carries resolver reason');
reset role;
update atum_private.provider_connection_models set active=true where provider='opencode_go' and model='glm-5.2';
update atum_private.provider_connections set revision=2 where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.selection()->>'model','nguyet-thuc','stale connection revision resolves to default');
select is(pg_temp.selection()->'subscription_fallback'->>'reason','unavailable','stale revision carries resolver reason');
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
select ok(has_function_privilege('service_role','atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)','execute')
 and not exists(select 1 from unnest(array['anon','authenticated','ledger_service','atum_drive_ingress','public']) r
 where has_function_privilege(r,'atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)','execute')),
 'selection remains service-role-only');
insert into atum_private.matrix_model_choices(owner,agent,revision,model,effort,policy_digest)
 select current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1,'nguyet-thuc','high',policy_digest
 from atum_private.matrix_model_policy;
set local role service_role;
select is(pg_temp.selection(),jsonb_build_object('provider','openrouter','model','nguyet-thuc','effort','high'),
 'plain Atum choice is unchanged and has no marker');
reset role;
set local role anon;
select throws_ok($$select pg_temp.selection()$$,'42501',null,'anon cannot execute host selection');
reset role;
set local role authenticated;
select throws_ok($$select pg_temp.selection()$$,'42501',null,'authenticated cannot execute host selection');
reset role;
-- CI's test role cannot SET ROLE to these service roles; check the grant directly.
select ok(not has_function_privilege('ledger_service','atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)','EXECUTE'),
 'ledger_service cannot execute host selection');
select ok(not has_function_privilege('atum_drive_ingress','atum.host_model_selection(uuid,uuid,text,uuid,uuid,bigint)','EXECUTE'),
 'atum_drive_ingress cannot execute host selection');
select * from finish();
rollback;
