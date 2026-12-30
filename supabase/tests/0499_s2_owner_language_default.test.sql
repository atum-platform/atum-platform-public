\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select plan(27);
\ir fixtures/0465_hermes_chats.seed.sql
insert into atum_private.assistant_definitions(assistant_id,definition)
 select id,'{"schema_version":1,"model_alias":"nguyet-thuc","soul":"Helpful","reasoning":null,"skills":[]}'::jsonb
 from atum.assistants where principal=current_setting('ch.agent')::uuid
 on conflict (assistant_id) do nothing;
-- Preserve 0490's actual predecessor body for a complete account comparison.
create or replace function pg_temp.before_account(p_computer uuid,p_incarnation uuid,p_digest text,p_owner uuid,p_agent uuid,p_generation bigint)
returns jsonb language plpgsql security definer set search_path=pg_catalog,pg_temp as $$
declare r jsonb; result jsonb; owner_language text := 'vi';
begin
 select value into r from jsonb_array_elements(atum.agent_runtime_host_snapshot(p_computer,p_incarnation,p_digest))
 where value->>'owner'=p_owner::text and value->>'agent'=p_agent::text and (value->>'generation')::bigint=p_generation;
 if r is null then raise exception 'runtime_binding_invalid'; end if;
 -- 0441 is held in production. Read it only when installed; retain its default otherwise.
 if to_regclass('atum_private.owner_languages') is not null then
   execute 'select language from atum_private.owner_languages where owner=$1'
     into owner_language using p_owner;
 end if;
 select jsonb_build_object('ownerPrincipal',p_owner,'agentPrincipal',p_agent,'executorId',e.executor,'mxid',m.matrix_user,'agentUserId',m.matrix_user,
 'ownerUserId',(select matrix_user from atum_private.human_matrix_users where principal=p_owner),
 'ownerRoom',coalesce(p.room_id,(select room_id from atum_private.mobile_agent_lifecycle_requests where owner=p_owner and agent=p_agent and room_id is not null limit 1)),
 'isMain',a.is_default,'isNew',p.agent is not null,'activatedAt',coalesce(p.created_at,e.created_at,a.created_at),
 'ownerTimeZone',coalesce(z.zone,'Asia/Ho_Chi_Minh'),'ownerLanguage',coalesce(owner_language,'vi'),
 'googleConnected',exists(select 1 from atum_private.google_connections g where g.owner=p_owner and g.state='ready'),
 'firstLearningAdmitted',exists(select 1 from atum_private.first_run_google f where f.owner=p_owner and f.assistant=a.id and f.state='admitted'),
 'model',d.definition->>'model_alias','persona',d.definition->>'soul','privateInstructions','',
 'matrixSession',p.agent is not null)
 into result from atum.matrix_agents m join atum.assistants a on a.owner_principal=m.owner and a.principal=m.principal
 join atum_private.assistant_definitions d on d.assistant_id=a.id
 left join atum_private.agent_runtime_placements p on p.owner=m.owner and p.agent=m.principal and p.state='active'
 left join atum_private.cloud_enrollments e on e.owner=m.owner and e.agent=m.principal and e.kind='cloud' and e.state='active' and e.trust='trusted'
 left join atum_private.owner_time_zones z on z.owner=m.owner
 where m.owner=p_owner and m.principal=p_agent and a.status='active';
 if result is null then raise exception 'runtime_binding_invalid'; end if;
 return result;
end $$;

create function pg_temp.account() returns jsonb language sql as $$
 select atum.agent_runtime_host_account('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
create function pg_temp.before_account() returns jsonb language sql as $$
 select pg_temp.before_account('46500000-0000-4000-8000-000000000003',
 '46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner')::uuid,current_setting('ch.agent')::uuid,1) $$;
\ir fixtures/0467_company_host.seed.sql
create function pg_temp.company_account(p_agent uuid) returns jsonb language sql as $$
 select atum.agent_runtime_host_account(r.computer,r.incarnation,
 encode(sha256(convert_to('d0-host-secret','UTF8')),'hex'),r.owner,r.agent,r.generation)
 from atum_private.agent_runtime r where r.agent=p_agent $$;
create temporary table company_agents as
 select unnest(array[current_setting('d0.agent')::uuid,current_setting('d0.pair')::uuid]) as agent;
-- Exercise production's held-0441 shape without dropping dependent objects.
select to_regclass('atum_private.owner_languages') is not null as language_available \gset
\if :language_available
alter table atum_private.owner_languages rename to owner_languages_0499_held;
\endif
select is(pg_temp.before_account()->>'ownerLanguage','vi','predecessor reproduces held-0441 regression');
select is(pg_temp.account()->>'ownerLanguage','en','absent owner-language table defaults to English');
select is(pg_temp.account()-'ownerLanguage'-'definitionRevision'-'identityRevision'-'listingSkills'-'ownerDisplayName',pg_temp.before_account()-'ownerLanguage','all other held-0441 account fields match predecessor');
select ok(bool_and(pg_temp.company_account(agent)->>'ownerLanguage'='en'),
 'both company account kinds default to English without the language table') from company_agents;
create temporary table company_baseline as select agent,pg_temp.company_account(agent) as account from company_agents;
\if :language_available
alter table atum_private.owner_languages_0499_held rename to owner_languages;
\else
-- Transaction-local fixture only, matching 0441's table shape when it is held.
create table atum_private.owner_languages (
 owner uuid primary key references atum.principals(id),
 language text not null check (language in ('en','vi','ja','zh','zh-hant')),
 source text not null check (source in ('explicit','reported'))
);
alter table atum_private.owner_languages enable row level security;
revoke all on atum_private.owner_languages from public,anon,authenticated,service_role;
\endif

delete from atum_private.owner_languages where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.account()->>'ownerLanguage','en','installed authority with no owner row defaults to English');
select is(pg_temp.account()-'ownerLanguage'-'definitionRevision'-'identityRevision'-'listingSkills'-'ownerDisplayName',pg_temp.before_account()-'ownerLanguage','all other no-row account fields match predecessor');
insert into atum_private.owner_languages(owner,language,source)
 values(current_setting('ch.owner')::uuid,'ja','explicit');
select is(pg_temp.account()->>'ownerLanguage','ja','explicit owner preference wins');
select is(pg_temp.account()-'definitionRevision'-'identityRevision'-'listingSkills'-'ownerDisplayName',pg_temp.before_account(),'complete explicit-preference account matches predecessor');
update atum_private.owner_languages set language='vi' where owner=current_setting('ch.owner')::uuid;
select is(pg_temp.account()->>'ownerLanguage','vi','explicit Vietnamese preference wins');
select is(pg_temp.account()-'definitionRevision'-'identityRevision'-'listingSkills'-'ownerDisplayName',pg_temp.before_account(),'complete Vietnamese-preference account matches predecessor');
select ok((select prosecdef from pg_proc where oid='atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure),'personal helper retains SECURITY DEFINER');
select is((select proconfig from pg_proc where oid='atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure),array['search_path=pg_catalog, pg_temp'],'personal helper retains restricted search_path');
select ok(not has_function_privilege('service_role','atum.s2_personal_host_account(uuid,uuid,text,uuid,uuid,bigint)','execute'),'personal helper remains inaccessible to service role');
select ok(not has_function_privilege('authenticated','atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)','execute'),'client cannot read host account');
select ok(has_function_privilege('service_role','atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)','execute'),'service role retains wrapper access');
select throws_ok(format('select atum.agent_runtime_host_account(%L,%L,%L,%L,%L,2)',
 '46500000-0000-4000-8000-000000000003','46500000-0000-4000-8000-000000000004',repeat('a',64),
 current_setting('ch.owner'),current_setting('ch.agent')),'P0001','runtime_binding_invalid','stale generation remains refused');

-- Both company kinds use the company's owning human, never the private-pair member.
delete from atum_private.owner_languages where owner in
 (current_setting('d0.company')::uuid,current_setting('d0.owner')::uuid,current_setting('d0.member')::uuid);
select ok(bool_and(pg_temp.company_account(agent)->>'ownerLanguage'='en'),
 'both company account kinds default to English with no preference rows') from company_agents;
insert into atum_private.owner_languages(owner,language,source)
 values(current_setting('d0.member')::uuid,'zh','explicit');
select ok(bool_and(pg_temp.company_account(agent)->>'ownerLanguage'='en'),
 'private-pair member language is not the company owner preference') from company_agents;
insert into atum_private.owner_languages(owner,language,source)
 values(current_setting('d0.owner')::uuid,'ja','explicit');
select ok(bool_and(pg_temp.company_account(agent)->>'ownerLanguage'='ja'),
 'both company kinds inherit the owning human language without a company row') from company_agents;
select ok(bool_and(pg_temp.company_account(agent)-'ownerLanguage'=account-'ownerLanguage'),
 'owning human preference leaves every other company account field unchanged') from company_baseline;
insert into atum_private.owner_languages(owner,language,source)
 values(current_setting('d0.company')::uuid,'vi','explicit');
select ok(bool_and(pg_temp.company_account(agent)->>'ownerLanguage'='vi'),
 'explicit company language wins over the owning human for both company kinds') from company_agents;
select ok(bool_and(pg_temp.company_account(agent)-'ownerLanguage'=account-'ownerLanguage'),
 'company preference leaves every other company account field unchanged') from company_baseline;
select ok(bool_and(pg_temp.company_account(agent)->>'ownerTimeZone'='Asia/Ho_Chi_Minh'),
 'both company kinds retain the documented default timezone') from company_agents;
delete from atum_private.owner_languages where owner in
 (current_setting('d0.company')::uuid,current_setting('d0.owner')::uuid);
select ok(bool_and(pg_temp.company_account(agent)=account),
 'removing company and owning human preferences restores the full baseline account') from company_baseline;
select ok((select prosecdef from pg_proc where oid='atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure),'company wrapper retains SECURITY DEFINER');
select is((select proconfig from pg_proc where oid='atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)'::regprocedure),array['search_path=pg_catalog, pg_temp'],'company wrapper retains restricted search_path');
select ok(not has_function_privilege('anon','atum.agent_runtime_host_account(uuid,uuid,text,uuid,uuid,bigint)','execute'),'anonymous client cannot read host account');
select * from finish();
rollback;
