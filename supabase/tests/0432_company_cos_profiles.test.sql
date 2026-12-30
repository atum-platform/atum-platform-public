-- Self-contained CI test: all fixtures and writes roll back.
begin;
set local search_path=public,extensions;
select set_config('cai.issuer','https://company-ai-tap.invalid/'||gen_random_uuid(),true);
select set_config('cai.owner_subject','owner'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cai.successor_subject','successor'||replace(gen_random_uuid()::text,'-',''),true);
select set_config('cai.owner',atum.matrix_resolve_principal(
  current_setting('cai.issuer'),current_setting('cai.owner_subject'))->>'principal',true);
select set_config('cai.successor',atum.matrix_resolve_principal(
  current_setting('cai.issuer'),current_setting('cai.successor_subject'))->>'principal',true);
select set_config('cai.tmp',atum.matrix_human_user_record(current_setting('cai.owner')::uuid,
  current_setting('cai.issuer'),current_setting('cai.owner_subject'),'@cai-owner-'||gen_random_uuid()||':matrix.invalid')::text,true);
select set_config('cai.tmp',atum.matrix_human_user_record(current_setting('cai.successor')::uuid,
  current_setting('cai.issuer'),current_setting('cai.successor_subject'),'@cai-successor-'||gen_random_uuid()||':matrix.invalid')::text,true);
select set_config('cai.company',gen_random_uuid()::text,true);
insert into atum.principals(id,kind) values(current_setting('cai.company')::uuid,'organization');
insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner)
  values(current_setting('cai.company')::uuid,current_setting('cai.issuer'),'SKINEXA',
    current_setting('cai.owner')::uuid,current_setting('cai.owner')::uuid);
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
  values(current_setting('cai.company')::uuid,current_setting('cai.owner')::uuid,'admin','active',
    current_setting('cai.owner')::uuid,clock_timestamp(),1);

select set_config('cai.ensure1',atum.company_ai_ensure(current_setting('cai.company')::uuid)::text,true);
select set_config('cai.ensure2',atum.company_ai_ensure(current_setting('cai.company')::uuid)::text,true);

select set_config('cai.controller',gen_random_uuid()::text,true);
select set_config('cai.digest',repeat(replace(gen_random_uuid()::text,'-',''),2),true);
insert into atum_private.cloud_controllers(id) values(current_setting('cai.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('cai.controller')::uuid,current_setting('cai.digest'));
select set_config('cai.work',atum.company_ai_assignment_work(
  current_setting('cai.controller')::uuid,current_setting('cai.digest'),null)::text,true);
select set_config('cai.agent',(select agent::text from atum_private.company_ai_identity_jobs
 where company=current_setting('cai.company')::uuid),true);
select set_config('cai.executor',(select executor::text from atum_private.company_ai_identity_jobs
 where company=current_setting('cai.company')::uuid),true);
select set_config('cai.bound',atum.company_ai_identity_bound(
  current_setting('cai.controller')::uuid,current_setting('cai.digest'),current_setting('cai.company')::uuid,
  current_setting('cai.agent')::uuid,current_setting('cai.executor')::uuid,current_setting('cai.issuer'),
  'COMPANYAIMAS','@chief-of-staff-'||gen_random_uuid()||':matrix.invalid')::text,true);

create temp table cos_people(name text primary key,id uuid);
insert into cos_people select n,(atum.matrix_resolve_principal(current_setting('cai.issuer'),
 n||replace(gen_random_uuid()::text,'-',''))->>'principal')::uuid from unnest(array['admin','member']) n;
create function pg_temp.cos_person(text) returns uuid language sql as $$ select id from cos_people where name=$1 $$;
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
 select current_setting('cai.company')::uuid,id,case when name='admin' then 'admin' else 'member' end,
 'active',current_setting('cai.owner')::uuid,clock_timestamp(),1 from cos_people;

create temp table cos_profile_fixture(key text primary key,value text not null);
insert into pg_temp.cos_profile_fixture values
 ('company',current_setting('cai.company')),('owner',current_setting('cai.owner')),
 ('admin',pg_temp.cos_person('admin')::text),('member',pg_temp.cos_person('member')::text),
 ('incarnation',(select membership_incarnation::text from atum_private.company_private_cos_pairs
 where company=current_setting('cai.company')::uuid and member=pg_temp.cos_person('member') and state='uncreated'));
-- Create a real private identity through the controller RPCs.
select atum.company_private_cos_ensure(pg_temp.cos_person('member'),current_setting('cai.company')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'));
-- Bind the private pair for legacy controller/room/greeting contract assertions.
select atum.matrix_human_user_record(pg_temp.cos_person('member'),current_setting('cai.issuer'),
 (select subject from atum.principal_identities where principal=pg_temp.cos_person('member')
 and issuer=current_setting('cai.issuer')),'@cos-member-'||gen_random_uuid()||':matrix.invalid');
select atum.company_private_cos_work(current_setting('cai.controller')::uuid,current_setting('cai.digest'),null);
select set_config('cos.private.executor',(select executor::text from atum_private.company_private_cos_identity_jobs
 where company=current_setting('cai.company')::uuid and member=pg_temp.cos_person('member')),true);
select set_config('cos.private.matrix','@cos-private-'||gen_random_uuid()||':matrix.invalid',true);
select atum.company_private_cos_identity_provisioned(current_setting('cai.controller')::uuid,current_setting('cai.digest'),
 current_setting('cos.private.executor')::uuid,jsonb_build_object('schemaVersion',1,
 'membershipIncarnation',(select value from pg_temp.cos_profile_fixture where key='incarnation'),
 'issuer',current_setting('cai.issuer'),'masUser','COSPRIVATE','matrixUser',current_setting('cos.private.matrix')));
-- Isolate the singleton manager inside this rollback-only fixture transaction.
delete from atum_private.company_channel_manager;
select atum.company_channel_manager_assign(current_setting('cai.controller')::uuid,current_setting('cai.digest'),
 current_setting('cai.issuer'),'COSMANAGER','@cos-manager-'||gen_random_uuid()||':matrix.invalid');
update atum_private.company_channel_manager set session_state='active',trust='active',
 session_id='COSMANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour';
select atum.company_private_cos_identity_bound(current_setting('cai.controller')::uuid,current_setting('cai.digest'),
 current_setting('cos.private.executor')::uuid,jsonb_build_object('schemaVersion',1,
 'membershipIncarnation',(select value from pg_temp.cos_profile_fixture where key='incarnation'),
 'issuer',current_setting('cai.issuer'),'masUser','COSPRIVATE','matrixUser',current_setting('cos.private.matrix'),
 'roomId','!cos-private-'||gen_random_uuid()||':matrix.invalid','profileDigest',repeat('a',64)));
update atum_private.company_private_cos_pairs set state='ready' where company=current_setting('cai.company')::uuid
 and member=pg_temp.cos_person('member');
insert into pg_temp.cos_profile_fixture values('controller',current_setting('cai.controller')),
 ('private_executor',current_setting('cos.private.executor'));
-- Retired company fixtures exercise read/write denial.
select set_config('cos.retired',atum.company_workspace_command_v11(current_setting('cai.owner')::uuid,'create',null,
 jsonb_build_object('requestId',gen_random_uuid(),'displayName','Retired Co'))#>>'{company,id}',true);
select atum.company_ai_assignment_work(current_setting('cai.controller')::uuid,current_setting('cai.digest'),null);
select atum.company_ai_identity_bound(current_setting('cai.controller')::uuid,current_setting('cai.digest'),j.company,j.agent,j.executor,
 current_setting('cai.issuer'),'RETIREDMAS','@retired-cos-'||gen_random_uuid()||':matrix.invalid') from atum_private.company_ai_identity_jobs j
 where j.company=current_setting('cos.retired')::uuid;
update atum_private.company_workspaces set retired_at=clock_timestamp() where principal=current_setting('cos.retired')::uuid;
insert into pg_temp.cos_profile_fixture values('retired',current_setting('cos.retired'));
grant select on pg_temp.cos_profile_fixture to service_role;

-- New-company path also executes as service_role; inspect only synthetic fixture state as setup owner.
set local role service_role;
select set_config('cos.fresh',atum.company_workspace_command_v11((select value::uuid from pg_temp.cos_profile_fixture where key='owner'),
 'create',null,jsonb_build_object('requestId',gen_random_uuid(),'displayName','CARD Co'))#>>'{company,id}',true);
reset role;
create temp table cos_profile_fresh as select w.principal company,w.onboarding_locale,welcome.body,
 exists(select 1 from atum_private.company_board_cards c,jsonb_array_elements(c.checklist) item
 where c.company=w.principal and item->>'text' like '%@Trợ lý CARD Co%') named_checklist
 from atum_private.company_workspaces w join atum_private.company_onboarding_welcomes welcome on welcome.company=w.principal
 where w.principal=current_setting('cos.fresh')::uuid;
grant select on pg_temp.cos_profile_fresh to service_role;

-- Native server creation with maximal company name and a 255-character creator MXID.
create temp table cos_long_companies(locale text,company uuid);
-- Insert through real workspace triggers; locale is the already captured creator locale.
do $$ declare v_company uuid;v_locale text;v_owner uuid;v_issuer text;begin
 select value::uuid into v_owner from pg_temp.cos_profile_fixture where key='owner';
 select issuer into v_issuer from atum_private.human_matrix_users where principal=v_owner limit 1;
 v_owner:=(atum.matrix_resolve_principal(v_issuer,'COSLONGOWNER')->>'principal')::uuid;
 perform atum.matrix_human_user_record(v_owner,v_issuer,'COSLONGOWNER','@'||left(repeat(replace(gen_random_uuid()::text,'-',''),8),239)||':matrix.invalid');
 foreach v_locale in array array['en','vi','ja','zh','zh-hant'] loop
  insert into atum.principals(kind) values('organization') returning id into v_company;
  insert into atum_private.company_workspaces(principal,issuer,display_name,created_by,owner,onboarding_locale)
   values(v_company,v_issuer,repeat('界',120),v_owner,v_owner,v_locale);
  insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
   values(v_company,v_owner,'admin','active',v_owner,clock_timestamp(),1);
  -- The normal channel command fires the exact same onboarding insertion trigger.
  insert into atum_private.company_channels(id,company,display_name,state,created_by,system_key)
   values(gen_random_uuid(),v_company,'general','active',v_owner,'default');
  insert into cos_long_companies values(v_locale,v_company);
 end loop;
end $$;
create temp table cos_profile_long_welcomes as select w.display_name company_name,h.matrix_user creator_id,
 c.locale,welcome.body from cos_long_companies c join atum_private.company_workspaces w on w.principal=c.company
 join atum_private.company_onboarding_welcomes welcome on welcome.company=c.company
 join atum_private.human_matrix_users h on h.principal=w.created_by and h.issuer=w.issuer;
grant select on pg_temp.cos_profile_long_welcomes to service_role;

set local role service_role;
select no_plan();
select is(current_user::text,'service_role','RPC assertions execute as the real service role');
create function pg_temp.f(text) returns uuid language sql as $$ select value::uuid from pg_temp.cos_profile_fixture where key=$1 $$;
create function pg_temp.input(p_patch jsonb,p_revision bigint default 1,p_request uuid default gen_random_uuid()) returns jsonb
language sql as $$ select jsonb_build_object('schemaVersion',1,'requestId',p_request,'expectedRevision',p_revision)||p_patch $$;
create function pg_temp.write(p_actor uuid,p_patch jsonb,p_revision bigint default 1,p_request uuid default gen_random_uuid()) returns jsonb
language sql as $$ select atum.company_ai_profile_write(p_actor,pg_temp.f('company'),pg_temp.input(p_patch,p_revision,p_request)) $$;
create function pg_temp.private_write(p_patch jsonb,p_revision bigint default 1,p_request uuid default gen_random_uuid()) returns jsonb
language sql as $$ select atum.company_private_cos_profile_write(pg_temp.f('member'),pg_temp.f('company'),
 pg_temp.input(jsonb_build_object('membershipIncarnation',pg_temp.f('incarnation'))||p_patch,p_revision,p_request)) $$;
select is(atum.company_ai_profile_read(pg_temp.f('owner'),pg_temp.f('company'))->>'displayName','Trợ lý SKINEXA',
 'new company CoS uses canonical computed default preserving company name casing');
select is(atum.company_ai_profile_read(pg_temp.f('member'),pg_temp.f('company'))#>>'{agent,displayName}','Trợ lý SKINEXA',
 'member view also uses the effective name');
select is(atum.company_private_cos_profile_read(pg_temp.f('member'),pg_temp.f('company'))->>'displayName','Trợ lý SKINEXA',
 'private CoS pair inherits the canonical company name');
select is(atum.company_private_cos_profile_read(pg_temp.f('member'),pg_temp.f('company'))->>'nameInherited','true','inheritance is explicit');
select throws_ok(format('select atum.company_ai_profile_read(%L,%L)',pg_temp.f('owner'),pg_temp.f('retired')),
 'P0001','matrix_denied','retired company profile read is denied');
select ok((select count(*)=1 and bool_and(body like '%Trợ lý CARD Co%' and body not like '%@%' and body not like '%Chief of Staff%' and body not like '%CoS%')
 from pg_temp.cos_profile_fresh),'new name-only company seeds a bounded welcome without IDs, banned CoS copy, or an unavailable card');
select ok((select named_checklist from pg_temp.cos_profile_fresh),'new checklist uses the effective CoS name');
select ok((select count(*)=5 and bool_and(char_length(company_name)=120 and char_length(creator_id)=255
 and char_length(body)<=240 and body !~ '@|https?://|\[|\]' and body not like '%card%' and body not like '%thẻ%')
 from pg_temp.cos_profile_long_welcomes),'B2 maximal company/creator lengths fit welcome bound in every supported locale');
select ok((select count(distinct body)=1 from pg_temp.cos_profile_long_welcomes where locale in ('en','ja','zh','zh-hant')),
 'B2 ja/zh/zh-hant fall back to English');
select ok((select body like 'Chào bạn,%' and body like '%界%' from pg_temp.cos_profile_long_welcomes where locale='vi'),
 'B2 Vietnamese copy truncates the Unicode name safely');
select set_config('cos.legacy.work',atum.company_private_cos_work(pg_temp.f('controller'),current_setting('cai.digest'),null)::text,true);
select is((select item->>'displayName' from jsonb_array_elements(current_setting('cos.legacy.work')::jsonb->'items') item
 where item->>'membershipIncarnation'=pg_temp.f('incarnation')::text),'Chief of Staff','B1 ready/bound private work preserves literal displayName');
select is(atum.company_private_cos_room_plan(pg_temp.f('controller'),current_setting('cai.digest'),pg_temp.f('private_executor'),
 jsonb_build_object('schemaVersion',1,'membershipIncarnation',pg_temp.f('incarnation')))->>'roomName','Chief of Staff',
 'B1 private room plan preserves literal roomName');
select set_config('cos.legacy.greeting',atum.company_private_cos_controller(pg_temp.f('controller'),current_setting('cai.digest'),
 pg_temp.f('private_executor'),'greeting',jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),
 'membershipIncarnation',pg_temp.f('incarnation')))::text,true);
select ok(current_setting('cos.legacy.greeting')::jsonb#>>'{agentPill,displayName}'='Chief of Staff'
 and current_setting('cos.legacy.greeting')::jsonb#>>'{agentPill,label}'='@Chief of Staff'
 and current_setting('cos.legacy.greeting')::jsonb->>'text' like '%@Chief of Staff%',
 'B1 private greeting retains 0395 text and literal pill/token');
select is(atum.company_ai_read(pg_temp.f('admin'),pg_temp.f('company'))->>'canManage','false','M1 admin cannot toggle company AI');
select is(atum.company_ai_profile_read(pg_temp.f('admin'),pg_temp.f('company'))->>'canEditProfile','false','0648 D7 narrows profile editing to current owner only');
select is(atum.company_ai_profile_read(pg_temp.f('owner'),pg_temp.f('company'))->>'canEditProfile','true','0648 D7 keeps owner edit capability');
select is(atum.company_ai_profile_read(pg_temp.f('owner'),pg_temp.f('company'))->>'canManage','true','M1 owner retains toggle authority');
select is(atum.company_ai_profile_read(pg_temp.f('member'),pg_temp.f('company'))->>'canEditProfile','false','M1 member cannot edit company profile');
select ok(not (atum.company_ai_read(pg_temp.f('owner'),pg_temp.f('company')) ? 'canEditProfile'),
 'M1 canEditProfile exists only on the profile view');
select throws_ok(format('select atum.company_ai_profile_write(%L,%L,%L)',pg_temp.f('owner'),pg_temp.f('retired'),
 pg_temp.input('{"notes":"denied"}')::text),'P0001','matrix_denied','Low retired profile writes explicitly return matrix_denied');
select throws_ok(format('select pg_temp.write(%L,%L)',pg_temp.f('owner'),'{"displayName":null}'),
 'P0001','matrix_invalid','Low null displayName is rejected');
-- Held-migration absence (0190/0192/0261) is proven by the native harness, which excludes them;
-- CI replays every migration, so this file must not assert it. 0432 references none of them.
select throws_ok(format('select pg_temp.write(%L,%L)',pg_temp.f('member'),'{"displayName":"Na"}'),
 'P0001','matrix_denied','member cannot edit company profile');
select is(pg_temp.write(pg_temp.f('owner'),'{"displayName":"Na","notes":"Company work"}')->>'displayName','Na',
 'owner can name company CoS');
select throws_ok(format('select pg_temp.write(%L,%L,2)',pg_temp.f('admin'),'{"notes":"Updated"}'),
 'P0001','matrix_denied','0648 D7 refuses admin company profile write');
select is(pg_temp.write(pg_temp.f('owner'),'{"notes":"Updated"}',2)->>'profileRevision','3','owner updates notes');
select throws_ok(format('select pg_temp.write(%L,%L)',pg_temp.f('owner'),'{"notes":"stale"}'),
 'PT409','matrix_request_conflict','stale company revision is refused');
select set_config('cos.request',gen_random_uuid()::text,true);
select set_config('cos.result',pg_temp.write(pg_temp.f('owner'),'{"notes":"Replay"}',3,current_setting('cos.request')::uuid)::text,true);
select is(pg_temp.write(pg_temp.f('owner'),'{"notes":"Replay"}',3,current_setting('cos.request')::uuid)::text,
 current_setting('cos.result'),'identical request replays its exact response');
select throws_ok(format('select pg_temp.write(%L,%L,3,%L)',pg_temp.f('owner'),'{"notes":"Different"}',current_setting('cos.request')),
 'PT409','matrix_request_conflict','request id reuse with different payload is refused');
select is(atum.company_private_cos_profile_read(pg_temp.f('member'),pg_temp.f('company'))->>'displayName','Na',
 'private inherited name follows company rename');
select is(atum.company_ai_profile_read(pg_temp.f('member'),pg_temp.f('company'))->>'notes','Replay','members read company notes');
select set_config('cos.private.request',gen_random_uuid()::text,true);
select set_config('cos.private.result',pg_temp.private_write('{"nameOverride":"Bong","memberNotes":"My notes"}',1,
 current_setting('cos.private.request')::uuid)::text,true);
select is(current_setting('cos.private.result')::jsonb->>'nameInherited','false','member nameOverride remains stored without breaking private write');
select is(atum.company_private_cos_identity_plan(pg_temp.f('controller'),current_setting('cai.digest'),pg_temp.f('private_executor'),
 jsonb_build_object('schemaVersion',1,'membershipIncarnation',pg_temp.f('incarnation')))->>'displayName','Na',
 '0648 projects canonical company bot name onto private identity plan instead of member override');
select is(current_setting('cos.private.result')::jsonb->>'memberNotes' ,'My notes','own notes are stored');
select is(pg_temp.private_write('{"nameOverride":"Bong","memberNotes":"My notes"}',1,current_setting('cos.private.request')::uuid)::text,
 current_setting('cos.private.result'),'private replay is exact');
select throws_ok($$select pg_temp.private_write('{"memberNotes":"stale"}')$$,
 'PT409','matrix_request_conflict','private stale revision is refused');
select is(atum.company_private_cos_profile_read(pg_temp.f('admin'),pg_temp.f('company'))->>'memberNotes','',
 'admin cannot read another pair notes');
select throws_ok(format('select atum.company_private_cos_profile_write(%L,%L,%L)',pg_temp.f('admin'),pg_temp.f('company'),
 pg_temp.input(jsonb_build_object('membershipIncarnation',pg_temp.f('incarnation'),'memberNotes','Steal'))::text),
 'P0001','matrix_denied','admin cannot select another private pair');
select is(pg_temp.private_write('{"nameOverride":null}',2)->>'displayName','Na','reset resumes live inheritance');
select ok(not has_function_privilege('authenticated','atum.company_ai_profile_write(uuid,uuid,jsonb)','execute')
 and not has_function_privilege('anon','atum.company_private_cos_profile_read(uuid,uuid)','execute')
 and not has_table_privilege('service_role','atum_private.company_cos_profile_requests','select'), 'no ambient profile or replay access');
select * from finish();
rollback;
