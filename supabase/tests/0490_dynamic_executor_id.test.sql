\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(10);
\ir fixtures/0465_hermes_chats.seed.sql
insert into atum_private.assistant_definitions(assistant_id,definition)
 select id,'{"schema_version":1,"model_alias":"nguyet-thuc","soul":"Helpful","reasoning":null,"skills":[]}'::jsonb
 from atum.assistants where principal=current_setting('ch.agent')::uuid
 on conflict (assistant_id) do nothing;
create function pg_temp.account() returns jsonb language sql as $$
 select atum.agent_runtime_host_account('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
select is(pg_temp.account()->>'executorId','46500000-0000-4000-8000-000000000011','projects the retained cloud enrollment executor');
select isnt(pg_temp.account()->>'executorId',current_setting('ch.agent'),'never substitutes the S2 agent principal');
update atum.matrix_executors set state='revoked' where id='46500000-0000-4000-8000-000000000011';
select is(pg_temp.account()->>'executorId','46500000-0000-4000-8000-000000000011','outgoing Matrix session revocation does not remove device registry identity');
select is(pg_temp.account()->>'agentPrincipal',current_setting('ch.agent'),'exact admitted agent preserved');
select ok(not(pg_temp.account() ?| array['sealedSession','sealed_session','digest']),'projection exposes no custody');
select throws_ok(format('select atum.agent_runtime_host_account(%L,%L,%L,%L,%L,2)',
 '46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner'),current_setting('ch.agent')),'P0001','runtime_binding_invalid','stale runtime generation still refused');
select ok(not has_function_privilege('authenticated','atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)','execute'),'clients still cannot read host accounts');
select ok(has_function_privilege('service_role','atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)','execute'),'service role retains access');
-- Active placement remains admitted without a trusted cloud enrollment (0479).
insert into atum_private.agent_runtime_placement_hosts(computer,capacity,enabled,image,home_root,credential_binding)
 values('46500000-0000-4000-8000-000000000003',1,false,'hermes:test','/agents','opaque');
insert into atum_private.agent_runtime_placements(agent,owner,computer,disclosure_version,state,room_id)
 values(current_setting('ch.agent')::uuid,current_setting('ch.owner')::uuid,
 '46500000-0000-4000-8000-000000000003',1,'active','!room:chats.invalid');
update atum_private.cloud_enrollments set state='revoked' where agent=current_setting('ch.agent')::uuid;
select is(pg_temp.account()->'executorId','null'::jsonb,'placement without eligible enrollment does not fabricate device authority');
select is(pg_temp.account()->>'ownerRoom','!room:chats.invalid','placement account still available without device authority');
select * from finish();
rollback;
