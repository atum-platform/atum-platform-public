\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(6);
\ir fixtures/0465_hermes_chats.seed.sql
insert into atum_private.assistant_definitions(assistant_id,definition)
 select id,'{"schema_version":1,"model_alias":"nguyet-thuc","soul":"Tính cách\nPrivate card","reasoning":null,"skills":[]}'::jsonb
 from atum.assistants where principal=current_setting('ch.agent')::uuid
 on conflict (assistant_id) do update set definition=excluded.definition;
update atum.assistants set definition_revision=7 where principal=current_setting('ch.agent')::uuid;

create function pg_temp.account(p_generation bigint default 1) returns jsonb language sql as $$
 select atum.agent_runtime_host_account('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,p_generation) $$;
select is(pg_temp.account()->'definitionRevision','7'::jsonb,'numeric revision accompanies the SOUL');
select is(pg_temp.account()->>'persona',E'Tính cách\nPrivate card','exact UTF-8 card text');
update atum_private.assistant_definitions d set definition=jsonb_set(d.definition,'{soul}','""')
 from atum.assistants a where a.id=d.assistant_id and a.principal=current_setting('ch.agent')::uuid;
update atum.assistants set definition_revision=8 where principal=current_setting('ch.agent')::uuid;
select is(pg_temp.account()->'definitionRevision','8'::jsonb,'next read picks up the committed revision');
select is(pg_temp.account()->>'persona','','explicit clear is carried as empty text');
select throws_ok('select pg_temp.account(2)','P0001','runtime_binding_invalid','stale generation is refused');
select ok(not has_function_privilege('authenticated','atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)','execute'),
 'clients cannot read the scoped account RPC');
select * from finish();
rollback;
