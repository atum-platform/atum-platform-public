\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
select has_function('atum','agent_runtime_chats_binding','Hermes chats identity seam exists');
\ir fixtures/0465_hermes_chats.seed.sql
create function pg_temp.chat_binding() returns jsonb language sql as $$
 select atum.agent_runtime_chats_binding(current_setting('ch.credential'),'https://chats.invalid')
$$;
select is(pg_temp.chat_binding()->>'owner',current_setting('ch.owner'),'owner derived only from live runtime');
select is(pg_temp.chat_binding()->>'agent',current_setting('ch.agent'),'agent derived only from live runtime');
select is(pg_temp.chat_binding()->>'ownerMasUser','CHATOWNER','existing owner identity');
select is(pg_temp.chat_binding()->>'masUser','CHATAGENT','existing agent identity');
select is(pg_temp.chat_binding()->>'generation','1','generation retained');
select ok(not (pg_temp.chat_binding() ? 'credential'),'no credential in projection');
select throws_ok($$select atum.agent_runtime_chats_binding('revoked','https://chats.invalid')$$,'P0001','runtime_credential_denied','revoked bearer refused');
select throws_ok($$select atum.agent_runtime_chats_binding(current_setting('ch.credential'),'https://foreign.invalid')$$,'42501','matrix_denied','foreign identity issuer refused');
update atum_private.agent_runtime set generation=2;
select throws_ok($$select pg_temp.chat_binding()$$,'55000','runtime_stale','stale generation refused');
update atum_private.agent_runtime set generation=1,runtime='controller';
select throws_ok($$select pg_temp.chat_binding()$$,'55000','runtime_stale','old controller path refused');
update atum_private.agent_runtime set runtime='hermes';
update atum_private.cloud_enrollments set trust='pending' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.chat_binding()$$,'P0001','runtime_ineligible','untrusted enrollment refused');
update atum_private.cloud_enrollments set trust='trusted',state='revoked' where agent=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.chat_binding()$$,'P0001','runtime_ineligible','revoked enrollment refused');
update atum_private.cloud_enrollments set state='active' where agent=current_setting('ch.agent')::uuid;
update atum.principals set state='suspended' where id=current_setting('ch.owner')::uuid;
select throws_ok($$select pg_temp.chat_binding()$$,'P0001','matrix_denied','suspended owner refused');
update atum.principals set state='active' where id=current_setting('ch.owner')::uuid;
update atum.principals set state='suspended' where id=current_setting('ch.agent')::uuid;
select throws_ok($$select pg_temp.chat_binding()$$,'42501','matrix_denied','suspended agent refused');
update atum.principals set state='active' where id=current_setting('ch.agent')::uuid;
do $$ begin perform set_config('ch.replacement',atum.agent_runtime_start('46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),current_setting('ch.agent')::uuid,'owner',1)->>'credential',true); end $$;
select throws_ok($$select pg_temp.chat_binding()$$,'P0001','runtime_credential_denied','same-generation restart refuses old bearer');
select ok(has_function_privilege('service_role','atum.agent_runtime_chats_binding(text,text)','EXECUTE'),'service-role RPC only');
select ok(not has_function_privilege('authenticated','atum.agent_runtime_chats_binding(text,text)','EXECUTE'),'authenticated client denied');
select ok(not has_function_privilege('anon','atum.agent_runtime_chats_binding(text,text)','EXECUTE'),'anonymous client denied');
select * from finish();
rollback;
