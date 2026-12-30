begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select * from no_plan();
insert into atum.principals(id,kind) values
 ('42400000-0000-4000-8000-000000000001','human'),
 ('42400000-0000-4000-8000-000000000002','organization'),
 ('42400000-0000-4000-8000-000000000003','app'),
 ('42400000-0000-4000-8000-000000000004','human');
-- An app identity is usable only once its registry binding exists. Its handle
-- is adopted verbatim, even when the display name would derive another spelling.
insert into atum.apps(id,slug,display_name,verification_tier)
 values('42400000-0000-4000-8000-000000000003','registered424','Different App Name','unverified');
insert into atum_private.app_bots(app_id,slug,principal,handle,display_name,avatar_path,avatar_sha256,
 direct_profile,group_profile,disclosure_version,open_route,purchase_route,state)
 values('42400000-0000-4000-8000-000000000003','registered424','42400000-0000-4000-8000-000000000003',
 'registered424_bot','Different App Name','/test.png',repeat('a',64),'atum.turn-memory/1','atum.turn-room/1',1,'chat','chat','active');
insert into atum.principal_identities(issuer,subject,principal) values
 ('https://names424.example','person424','42400000-0000-4000-8000-000000000004');
select atum.matrix_human_user_record('42400000-0000-4000-8000-000000000004',
 'https://names424.example','person424','@poon.nguyen:names424.example');
insert into atum_private.principal_handle_names(principal,display_name,source) values('42400000-0000-4000-8000-000000000004','Poon Nguyen','provisioning');
-- A held collision is never stolen; generation advances on a different candidate.
select atum.alias_operator_hold('op:test424',
 'poon_nguyen',
 '42400000-0000-4000-8000-000000000001','held collision',gen_random_uuid());
set constraints all immediate;
select is((select count(*)::integer from atum_private.aliases where principal::text like '42400000-%' and state='assigned'),4,'insert path assigns every supported live kind');
select ok((select handle ~ '_bot$' from atum_private.aliases where principal='42400000-0000-4000-8000-000000000003'),'apps follow bot suffix policy');
select ok((select handle !~ '_bot$' from atum_private.aliases where principal='42400000-0000-4000-8000-000000000002'),'organizations follow non-bot policy');
select is((select state from atum_private.aliases where handle='poon_nguyen'),'held_unassigned','held candidate remains held');
create temporary table before_alias as select * from atum_private.aliases where principal='42400000-0000-4000-8000-000000000001';
select atum_private.ensure_principal_alias('42400000-0000-4000-8000-000000000001');
select is((select a.handle from atum_private.aliases a join before_alias b using(handle)),(select handle from before_alias),'repeat preserves handle');
select is((select a.generation from atum_private.aliases a join before_alias b using(handle)),(select generation from before_alias),'repeat preserves generation');
insert into atum.principals(id,kind,state) values ('42400000-0000-4000-8000-000000000005','human','suspended');
select is((select count(*)::integer from atum_private.aliases where principal='42400000-0000-4000-8000-000000000005'),0,'suspended principal gets no alias');
update atum.principals set state='active' where id='42400000-0000-4000-8000-000000000005';
select is((select count(*)::integer from atum_private.aliases where principal='42400000-0000-4000-8000-000000000005'),1,'reactivation assigns missing alias');
select ok(not has_function_privilege('service_role','atum_private.ensure_principal_alias(uuid)','EXECUTE'),'private assignment cannot be called by service clients');
select is((select count(*)::integer from atum.principals p where atum_private.alias_principal_live(p)
 and not exists (select 1 from atum_private.aliases a where a.principal=p.id and a.state='assigned')),0,'backfill covers every existing live principal');
set constraints all deferred;
insert into atum.principals(id,kind) values ('42400000-0000-4000-8000-000000000006','human');
select atum.alias_operator_assign('op:test424','custom424','42400000-0000-4000-8000-000000000006',0,'preexisting claim',false,gen_random_uuid());
set constraints all immediate;
select is(atum.alias_of('42400000-0000-4000-8000-000000000006')->>'handle','custom424','trigger preserves a claimed handle');
-- Real provisioning path: separate principal/assistant writes settle at commit.
set constraints all deferred;
select set_config('t.owner424', atum.matrix_resolve_principal('https://alias424.example','owner424')->>'principal', true);
select set_config('t.agent424', atum.matrix_assign_agent(current_setting('t.owner424')::uuid,
 'https://alias424.example','agent424','@agent-aaaaaaaaaaaaaaaaaaaa:alias424.example')::text, true);
update atum.assistants set display_name='Wendy' where principal=current_setting('t.agent424')::uuid;
set constraints all immediate;
select ok((select handle ~ '_bot$' from atum_private.aliases where principal=current_setting('t.agent424')::uuid),'default assistant provisioning assigns bot alias');
select is(atum.alias_of(current_setting('t.agent424')::uuid)->>'handle','wendy_bot','assignment reads current assistant display name');
select is((select count(*)::integer from atum_private.alias_events where principal=current_setting('t.agent424')::uuid and actor_operator='system:default-alias'),1,'agent assignment is audited once');
select is(atum.alias_of('42400000-0000-4000-8000-000000000004')->>'handle','poon_nguyen2','human profile name skips held slug and uses numeric suffix');
select is((select h from atum_private.alias_default_candidates('  Nguyễn  Đặng!! ', 'human',gen_random_uuid()) h limit 1),'nguyen_dang','Vietnamese diacritics and separators fold to readable slug');
select is((select h from atum_private.alias_default_candidates(normalize('Nguyễn Đặng',NFD), 'human',gen_random_uuid()) h limit 1),'nguyen_dang','decomposed Vietnamese folds identically');
select is((select h from atum_private.alias_default_candidates('Wendy', 'agent',gen_random_uuid()) h limit 1),'wendy_bot','agent candidate has bot suffix');
select is((select h from atum_private.alias_default_candidates('Wendy_bot', 'agent',gen_random_uuid()) h limit 1),'wendy_bot','existing bot suffix is not doubled');
select ok((select bool_and(length(h)<=32 and atum_private.alias_normalize(h)=h) from atum_private.alias_default_candidates(repeat('Nguyễn ',20),'app',gen_random_uuid()) h),'long names and suffixes stay in policy grammar');
set constraints all deferred;
select set_config('t.company424',atum.company_workspace_command_v11(current_setting('t.owner424')::uuid,'create',null,
 jsonb_build_object('requestId',gen_random_uuid(),'displayName','Support'))#>>'{company,id}',true);
set constraints all immediate;
select ok(atum.alias_of(current_setting('t.company424')::uuid)->>'handle' ~ '^user[0-9]{1,6}$','reserved organization root and numbered family fall back without exception');
select is((select count(*)::integer from atum_private.alias_policy_exceptions where principal=current_setting('t.company424')::uuid),0,'automatic assignment never bypasses reserved root policy');
set constraints all deferred;
select set_config('t.retired_owner424',atum.matrix_resolve_principal('https://alias424.example','retired424')->>'principal',true);
select set_config('t.retired_agent424',atum.matrix_assign_agent(current_setting('t.retired_owner424')::uuid,
 'https://alias424.example','retiredagent424','@agent-bbbbbbbbbbbbbbbbbbbb:alias424.example')::text,true);
update atum.assistants set is_default=false,display_name='Old Helper',status='retired' where principal=current_setting('t.retired_agent424')::uuid;
set constraints all immediate;
select is(atum.alias_of(current_setting('t.retired_agent424')::uuid),null::jsonb,'retired agent without assignment remains untouched');

-- Alias mutation is an invariant boundary, not only principal provisioning.
set constraints all deferred;
select atum.alias_operator_quarantine('op:test424',atum.alias_of('42400000-0000-4000-8000-000000000006')->>'handle',
 (atum.alias_of('42400000-0000-4000-8000-000000000006')->>'generation')::bigint,'quarantine invariant',gen_random_uuid());
select lives_ok('set constraints all immediate','quarantine atomically allocates a replacement for a live identity');
select atum_private.ensure_principal_alias('42400000-0000-4000-8000-000000000006');
set constraints all immediate;
select ok(atum.alias_of('42400000-0000-4000-8000-000000000006') is not null,'atomic replacement satisfies quarantine invariant');
set constraints all deferred;
select set_config('t.named424',atum.matrix_resolve_principal_named('https://named424.example','human424','Nguyễn Đặng')->>'principal',true);
set constraints all immediate;
select is(atum.alias_of(current_setting('t.named424')::uuid)->>'handle','nguyen_dang','first sign-in allocates from authenticated profile before returning');
select ok(atum.matrix_identity_handle('https://named424.example','human424')->'handle' is not null,'ready identity reads handle without a Matrix network request');
-- Profile-only updates neither allocate nor change an existing assignment.
select set_config('t.events424',(select count(*)::text from atum_private.alias_events),true);
update atum.assistants set display_name='Wendy New' where principal=current_setting('t.agent424')::uuid;
select is((select count(*)::text from atum_private.alias_events),current_setting('t.events424'),'unrelated profile edit performs no allocation');
-- app_bots-only IDs resolve exactly once, including when an old matrix_agents mapping duplicates one.
update atum_private.app_bots set issuer='https://people.example',mas_user='MOON424',matrix_user='@app-moon:people.example' where slug='moon';
select is(jsonb_array_length(atum.alias_directory_contacts(current_setting('t.owner424')::uuid,array['@app-moon:people.example'])->'contacts'),1,'app bot mapping returns exactly one contact');
select is(atum.alias_directory_contacts(current_setting('t.owner424')::uuid,array['@app-moon:people.example'])->'contacts'->0->>'handle',atum.alias_of((select principal from atum_private.app_bots where slug='moon'))->>'handle','app bot mapping resolves assigned canonical alias');
select ok(atum.alias_directory_contacts(current_setting('t.owner424')::uuid,array['@app-moon:people.example'])->'contacts'->0->>'generation' is not null,'contacts include alias generation');
-- A legacy same-principal overlap across registries still yields one answer.
insert into atum.principal_identities(issuer,subject,principal)
 select 'https://duplicate424.example','MOONDUP424',principal from atum_private.app_bots where slug='moon';
insert into atum_private.human_matrix_users(principal,issuer,mas_user,matrix_user)
 select principal,'https://duplicate424.example','MOONDUP424',matrix_user from atum_private.app_bots where slug='moon';
select is(jsonb_array_length(atum.alias_directory_contacts(current_setting('t.owner424')::uuid,array['@app-moon:people.example'])->'contacts'),1,'overlapping app/human mapping resolves at most once');
set constraints all deferred;
select atum.alias_operator_quarantine('op:test424',atum.alias_of('42400000-0000-4000-8000-000000000006')->>'handle',
 (atum.alias_of('42400000-0000-4000-8000-000000000006')->>'generation')::bigint,'unavailable identity',gen_random_uuid());
update atum.principals set state='suspended' where id='42400000-0000-4000-8000-000000000006';
set constraints all immediate;
select is(atum.alias_of('42400000-0000-4000-8000-000000000006'),null::jsonb,'atomic quarantine plus unavailability is allowed');
update atum.principals set state='active' where id='42400000-0000-4000-8000-000000000006';
select ok(atum.alias_of('42400000-0000-4000-8000-000000000006') is not null,'reactivation repairs handle before usability');
select is(atum.alias_of('42400000-0000-4000-8000-000000000003')->>'handle','registered424_bot','app adopts registry handle rather than display-name slug');
select ok(not exists(select 1 from atum_private.app_bots b join atum.principals p on p.id=b.principal
 left join atum_private.aliases a on a.principal=b.principal and a.state='assigned'
 where b.state='active' and p.state='active' and a.handle is distinct from b.handle),'every active app bot agrees with its canonical alias');
select throws_ok($q$update atum_private.app_bots set handle='different424_bot' where slug='registered424'$q$,
 '23514','alias_app_bot_mismatch','app registry cannot diverge from assigned canonical alias');
select is((select h from atum_private.alias_cos_candidates('skinexa') h limit 1),'skinexa_cos_bot','shared CoS uses company handle');
select is((select h from atum_private.alias_cos_candidates('skinexa','minh') h limit 1),'skinexa_minh_bot','private CoS uses company and member handles');
select is((select h from atum_private.alias_cos_candidates('skinexa','minh') with ordinality h(h,n) where n=2),'skinexa_minh2_bot','CoS collision suffix precedes bot suffix');
select ok((select bool_and(length(h)<=30 and atum_private.alias_normalize(h)=h) from atum_private.alias_cos_candidates(repeat('c',32),repeat('m',32)) h),'long company/member CoS candidates fit 30 characters');
set constraints all deferred;
insert into atum.principals(id,kind) values('42400000-0000-4000-8000-000000000007','organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner,retired_at)
 values('42400000-0000-4000-8000-000000000007','https://retired424.example','Obsolete Test Company',
 '42400000-0000-4000-8000-000000000001','42400000-0000-4000-8000-000000000001',null);
update atum_private.company_workspaces set retired_at=clock_timestamp() where principal='42400000-0000-4000-8000-000000000007';
set constraints all immediate;
select is(atum.alias_of('42400000-0000-4000-8000-000000000007'),null::jsonb,'retired active-principal company is never allocated a handle');
select * from finish();
rollback;
