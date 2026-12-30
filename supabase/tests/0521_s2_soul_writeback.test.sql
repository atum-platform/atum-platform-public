\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(22);
\ir fixtures/0465_hermes_chats.seed.sql
insert into atum_private.assistant_definitions(assistant_id,definition)
 select id,'{"schema_version":1,"model_alias":"nguyet-thuc","soul":"Original persona","reasoning":null,"skills":[]}'::jsonb
 from atum.assistants where principal=current_setting('ch.agent')::uuid
 on conflict (assistant_id) do update set definition=excluded.definition;
update atum.assistants set definition_revision=7, display_name='Chat agent'
 where principal=current_setting('ch.agent')::uuid;
select set_config('soul.assistant',id::text,true), set_config('soul.identity',identity_revision::text,true)
 from atum.assistants where principal=current_setting('ch.agent')::uuid;

create function pg_temp.account() returns jsonb language sql as $$
 select atum.agent_runtime_host_account('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
create function pg_temp.write(p_soul text, p_def bigint default 7, p_identity bigint default current_setting('soul.identity')::bigint,
 p_generation bigint default 1, p_digest text default repeat('a',64),
 p_owner uuid default current_setting('ch.owner')::uuid) returns jsonb language sql as $$
 select atum.host_write_card_soul('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',p_digest,
 p_owner,current_setting('ch.agent')::uuid,p_generation,p_def,p_identity,p_soul) - 'previousDigest' $$;
create function pg_temp.card() returns jsonb language sql as $$
 select atum.matrix_read_agent_definition(current_setting('ch.owner')::uuid,current_setting('soul.assistant')::uuid) $$;

select is(pg_temp.account()->'identityRevision', pg_temp.card()->'identity_revision', 'account projects the card identity revision');
select is(pg_temp.write('Tính cách mới'), '{"definitionRevision":8}'::jsonb, 'one self-edit advances the card revision');
select is(pg_temp.card()#>>'{definition,soul}', 'Tính cách mới', 'the owner card reads the self-edit');
select is(pg_temp.card()->'identity_revision', to_jsonb(current_setting('soul.identity')::bigint), 'identity stays unchanged');
select is((pg_temp.card()->'definition')-'soul',
 '{"schema_version":1,"model_alias":"nguyet-thuc","reasoning":null,"skills":[]}'::jsonb,
 'the rest of the definition is preserved');
select is(pg_temp.write('Tính cách mới'), '{"definitionRevision":8}'::jsonb, 'an identical retry does not advance the revision');
select is(pg_temp.write('Tính cách mới',8), '{"definitionRevision":8}'::jsonb, 'an identical write at the current revision is a no-op');
select throws_ok($$select pg_temp.write('Other local edit')$$,'PT409','revision_conflict','a stale divergent write conflicts');
select throws_ok($$select pg_temp.write('Other local edit',8,current_setting('soul.identity')::bigint+1)$$,'PT409','revision_conflict','an identity race conflicts');
select throws_ok($$select pg_temp.write(E'  \n\t',8)$$,'P0001','runtime_invalid','blank text cannot clear the card');
select throws_ok($$select pg_temp.write('stale',8,current_setting('soul.identity')::bigint,2)$$,'55000','runtime_stale','stale generation is refused');
select throws_ok($$select pg_temp.write('bad host',8,current_setting('soul.identity')::bigint,1,repeat('b',64))$$,
 'P0001','runtime_host_denied','a wrong host digest cannot write');
select throws_ok($$select pg_temp.write('foreign',8,current_setting('soul.identity')::bigint,1,repeat('a',64),gen_random_uuid())$$,
 'P0001','matrix_denied','a foreign owner cannot write');
select is(pg_temp.card()#>>'{definition,soul}', 'Tính cách mới', 'all refusals preserve the card');
select is((select atum.matrix_write_agent_definition(a.owner_principal,a.id,a.definition_revision,
 a.identity_revision,a.display_name,a.avatar,jsonb_set(pg_temp.card()->'definition','{soul}','"Owner card edit"'))
 ->'definition_revision' from atum.assistants a where a.id=current_setting('soul.assistant')::uuid),
 '9'::jsonb,'the owner card can edit the same definition');
select throws_ok($$select pg_temp.write('Unsaved local edit',8)$$,'PT409','revision_conflict',
 'a self-edit based on the pre-owner-write revision conflicts');
select is(pg_temp.card()#>>'{definition,soul}', 'Owner card edit', 'the newer owner text remains intact');
select is((select atum.matrix_write_agent_definition(a.owner_principal,a.id,a.definition_revision,
 a.identity_revision,a.display_name,a.avatar,jsonb_set(pg_temp.card()->'definition','{model_alias}','"binh-minh"'))
 ->'definition_revision' from atum.assistants a where a.id=current_setting('soul.assistant')::uuid),
 '10'::jsonb,'the owner can independently change the model');
select is(pg_temp.card()#>>'{definition,soul}', 'Owner card edit', 'the model change keeps the persona');
select is(pg_temp.write('New self-edit',10), '{"definitionRevision":11}'::jsonb,
 'a self-edit at the current revision succeeds after a model change');
select is(pg_temp.card()#>>'{definition,model_alias}', 'binh-minh', 'the self-edit keeps the new model');
select ok(not has_function_privilege('authenticated',
 'atum.host_write_card_soul(uuid,uuid,text,uuid,uuid,bigint,bigint,bigint,text)','execute'), 'client role cannot execute host writes');
select * from finish();
rollback;
