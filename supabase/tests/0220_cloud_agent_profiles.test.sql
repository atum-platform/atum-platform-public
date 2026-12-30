-- 0220 canonical agent-profile authority.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

select set_config('p.main_assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('f.agent')::uuid),true);

-- A second owned agent with its own live trusted cloud executor. It begins with a portable
-- definition whose non-SOUL fields must survive Main and self edits exactly.
create temporary table profile_agent_begin as select atum.matrix_agent_create_begin(
  current_setting('f.owner')::uuid,'21900000-0000-4000-8000-000000000011','Scout') r;
create temporary table profile_agent_finish as select atum.matrix_agent_create_finish(
  current_setting('f.owner')::uuid,'21900000-0000-4000-8000-000000000011',
  'https://authority.test/','profile-scout','@'||(r->>'username')||':authority.test') r from profile_agent_begin;
select set_config('p.sibling',(select r->'agent'->>'principal' from profile_agent_finish),true);
select set_config('p.sibling_assistant',(select id::text from atum.assistants
  where owner_principal=current_setting('f.owner')::uuid and principal=current_setting('p.sibling')::uuid),true);
select lives_ok(format($q$select atum.matrix_write_agent_definition(%L::uuid,%L::uuid,0,1,'Scout','',
  '{"schema_version":1,"soul":"# Scout","model_alias":"nhat-thuc","reasoning":{"enabled":true,"effort":"high"},"skills":[]}')$q$,
  current_setting('f.owner'),current_setting('p.sibling_assistant')),'the sibling begins with one canonical definition');

create temporary table profile_enrollment as select atum.cloud_enrollment_create(
  current_setting('f.owner')::uuid,jsonb_build_object('requestId','21900000-0000-4000-8000-000000000012',
    'kind','cloud','agentPrincipal',current_setting('p.sibling'),'ownerDevice','OWNER','disclosureVersion',1)) r;
select set_config('p.sibling_executor',(select r->'enrollment'->>'executorId' from profile_enrollment),true);
create temporary table profile_session as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('p.sibling_executor')::uuid,repeat('c',64),'create') r;
select ok(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',
  current_setting('p.sibling_executor')::uuid,repeat('c',64),(select (r->>'operationId')::uuid from profile_session),
  'ProfileSession',clock_timestamp()+interval '30 minutes'),'the sibling executor is live');
select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('p.sibling_executor')::uuid,'{"report":"trusted","crossSigned":false,"backupReadable":false}');

create function pg_temp.profiles(executor text,input jsonb) returns jsonb language sql as $$
  select atum.cloud_controller_agent_profiles('16100000-0000-4000-8000-000000000001',
    executor::uuid,repeat('c',64),input) $$;
create function pg_temp.native_profiles(origin text,input jsonb) returns jsonb language sql as $$
  select atum.matrix_agent_profiles(current_setting('f.owner')::uuid,origin::uuid,input) $$;

-- Main sees the current owned active roster. Role is the canonical row, not a request claim.
create temporary table main_list as select pg_temp.profiles(current_setting('f.executor'),' {"operation":"list"}') r;
select is((select r->>'originPrincipal' from main_list),current_setting('f.agent'),'the executor binding supplies the origin');
select is((select r->'originIsMain' from main_list),'true'::jsonb,'the canonical default row supplies Main');
select is((select jsonb_array_length(r->'agents') from main_list),2,'Main sees both active owned agents');
select is((select count(*)::int from main_list,jsonb_array_elements(r->'agents') a where a->>'isMain'='true'),1,
  'exactly the current default assistant is marked Main');
create temporary table native_list as select pg_temp.native_profiles(current_setting('f.agent'),' {"operation":"list"}') r;
select is((select r->>'originPrincipal' from native_list),current_setting('f.agent'),
  'the native route binds the explicit active origin under the authenticated owner');
select ok(not exists(select 1 from native_list,jsonb_array_elements(r->'agents') a where a ? 'matrixUser'),
  'the native model-facing roster never exposes transport Matrix identities');
select ok(not ((select r from native_list) ? 'executorId'),'the native envelope does not invent a cloud executor');

-- Main changes a sibling name and SOUL through the existing revision-fenced card write.
create temporary table main_update as select pg_temp.profiles(current_setting('f.executor'),jsonb_build_object(
  'operation','update','target',current_setting('p.sibling'),'expectedDefinitionRevision',1,
  'expectedIdentityRevision',1,'displayName','Researcher','soul','# Researcher')) r;
select is((select r->'profile'->>'principal' from main_update),current_setting('p.sibling'),'Main may target its sibling');
select is((select r->'profile'->>'displayName' from main_update),'Researcher','the canonical name changed');
select is((select r->'profile'->>'soul' from main_update),'# Researcher','the canonical SOUL changed');
select is((select definition from atum_private.assistant_definitions
  where assistant_id=current_setting('p.sibling_assistant')::uuid)->'model_alias','"nhat-thuc"'::jsonb,
  'the existing model is preserved');
select is((select definition from atum_private.assistant_definitions
  where assistant_id=current_setting('p.sibling_assistant')::uuid)->'reasoning',
  '{"enabled":true,"effort":"high"}'::jsonb,'the existing reasoning is preserved');
select is((select definition from atum_private.assistant_definitions
  where assistant_id=current_setting('p.sibling_assistant')::uuid)->'skills','[]'::jsonb,'the existing skills are preserved');

-- Stale revisions do not overwrite, while the ordinary sibling may update itself at current revisions.
select is(pg_temp.profiles(current_setting('f.executor'),jsonb_build_object(
  'operation','update','target',current_setting('p.sibling'),'expectedDefinitionRevision',1,
  'expectedIdentityRevision',1,'soul','stale')),'{"error":"conflict"}'::jsonb,
  'a stale Main write returns a closed conflict');
create temporary table sibling_now as select * from atum.assistants where id=current_setting('p.sibling_assistant')::uuid;
select is(pg_temp.profiles(current_setting('p.sibling_executor'),jsonb_build_object(
  'operation','update','expectedDefinitionRevision',(select definition_revision from sibling_now),
  'expectedIdentityRevision',(select identity_revision from sibling_now),'soul','Self-edited.'))->'profile'->>'soul',
  'Self-edited.','an ordinary agent may edit itself');
select is(pg_temp.profiles(current_setting('p.sibling_executor'),jsonb_build_object(
  'operation','read','target',current_setting('f.agent'))),'{"error":"denied"}'::jsonb,
  'an ordinary agent cannot read a sibling profile through this contract');

-- A target outside the derived owner is simply absent. A forged role/owner/avatar operation is invalid.
select set_config('p.other_owner',atum.matrix_resolve_principal('https://authority.test/',
  '01JDRVCMPNXQ7R8S9T0V2W3X4Z')->>'principal',true);
select set_config('p.other_agent',atum.matrix_assign_agent(current_setting('p.other_owner')::uuid,
  'https://authority.test/','other-agent','@other-agent:authority.test')::text,true);
select is(pg_temp.profiles(current_setting('f.executor'),jsonb_build_object('operation','read',
  'target',current_setting('p.other_agent'))),'{"error":"missing"}'::jsonb,'a cross-owner target is not addressable');
select is(pg_temp.profiles(current_setting('f.executor'),'{"operation":"list","isMain":true}'),
  '{"error":"invalid"}'::jsonb,'the request cannot claim Main');
select is(pg_temp.profiles(current_setting('f.executor'),jsonb_build_object('operation','avatar',
  'target',current_setting('p.sibling'))),'{"error":"invalid"}'::jsonb,
  'avatar writes use the dedicated canonical photo authority');

-- Main is checked on every call. Demoting this origin immediately removes sibling authority.
update atum.assistants set is_default=false,display_name='Former Main',avatar='A'
  where id=current_setting('p.main_assistant')::uuid;
update atum.assistants set is_default=true where id=current_setting('p.sibling_assistant')::uuid;
select is(pg_temp.profiles(current_setting('f.executor'),jsonb_build_object('operation','read',
  'target',current_setting('p.sibling'))),'{"error":"denied"}'::jsonb,
  'a formerly-Main origin cannot use stale role authority');
select is(pg_temp.native_profiles(current_setting('f.agent'),jsonb_build_object('operation','read',
  'target',current_setting('p.sibling'))),'{"error":"denied"}'::jsonb,
  'the native route also revokes stale Main authority immediately');
select is(pg_temp.profiles(current_setting('f.executor'),'{"operation":"read"}')->'profile'->>'principal',
  current_setting('f.agent'),'the demoted origin still controls itself');

-- Current controller authority is rechecked inside the SQL transaction.
select throws_ok($$select atum.cloud_controller_agent_profiles('16100000-0000-4000-8000-000000000001',
  current_setting('f.executor')::uuid,repeat('d',64),'{"operation":"list"}')$$,
  'P0001','matrix_denied','a wrong credential has no profile authority');
update atum.matrix_executors set expires_at=clock_timestamp()-interval '1 second'
  where id=current_setting('f.executor')::uuid;
select throws_ok($$select pg_temp.profiles(current_setting('f.executor'),'{"operation":"list"}')$$,
  'P0001','matrix_denied','an expired executor has no profile authority');

select ok(has_function_privilege('service_role','atum.cloud_controller_agent_profiles(uuid,uuid,text,jsonb)','EXECUTE'),
  'the Shell service role may call the operation');
select ok(has_function_privilege('service_role','atum.matrix_agent_profiles(uuid,uuid,jsonb)','EXECUTE'),
  'the native domain service may call the shared operation');
select ok(not has_function_privilege('authenticated','atum.cloud_controller_agent_profiles(uuid,uuid,text,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.cloud_controller_agent_profiles(uuid,uuid,text,jsonb)','EXECUTE')
  and not has_function_privilege('authenticated','atum.matrix_agent_profiles(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('anon','atum.matrix_agent_profiles(uuid,uuid,jsonb)','EXECUTE')
  and not has_function_privilege('service_role','atum_private.cloud_agent_profile(jsonb)','EXECUTE'),
  'the public and private helper remain closed');

select * from finish();
rollback;
