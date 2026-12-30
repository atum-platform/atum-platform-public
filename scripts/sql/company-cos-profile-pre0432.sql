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
  current_setting('cai.issuer'),current_setting('cai.owner_subject'),'@cai-owner:matrix.invalid')::text,true);
select set_config('cai.tmp',atum.matrix_human_user_record(current_setting('cai.successor')::uuid,
  current_setting('cai.issuer'),current_setting('cai.successor_subject'),'@cai-successor:matrix.invalid')::text,true);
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
insert into atum_private.cloud_controllers(id) values(current_setting('cai.controller')::uuid);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values(current_setting('cai.controller')::uuid,repeat('c',64));
select set_config('cai.work',atum.company_ai_assignment_work(
  current_setting('cai.controller')::uuid,repeat('c',64),null)::text,true);
select set_config('cai.agent',current_setting('cai.work')::jsonb#>>'{_identityWork,0,agentPrincipal}',true);
select set_config('cai.executor',current_setting('cai.work')::jsonb#>>'{_identityWork,0,executorId}',true);
select set_config('cai.bound',atum.company_ai_identity_bound(
  current_setting('cai.controller')::uuid,repeat('c',64),current_setting('cai.company')::uuid,
  current_setting('cai.agent')::uuid,current_setting('cai.executor')::uuid,current_setting('cai.issuer'),
  'COMPANYAIMAS','@chief-of-staff:matrix.invalid')::text,true);

create temp table cos_people(name text primary key,id uuid);
insert into cos_people select n,(atum.matrix_resolve_principal(current_setting('cai.issuer'),
 n||replace(gen_random_uuid()::text,'-',''))->>'principal')::uuid from unnest(array['admin','member']) n;
create function pg_temp.cos_person(text) returns uuid language sql as $$ select id from cos_people where name=$1 $$;
insert into atum_private.company_memberships(company,member,role,state,invited_by,accepted_at,admission_epoch)
 select current_setting('cai.company')::uuid,id,case when name='admin' then 'admin' else 'member' end,
 'active',current_setting('cai.owner')::uuid,clock_timestamp(),1 from cos_people;

create table public.cos_profile_fixture(key text primary key,value text not null);
insert into public.cos_profile_fixture values
 ('company',current_setting('cai.company')),('owner',current_setting('cai.owner')),
 ('admin',pg_temp.cos_person('admin')::text),('member',pg_temp.cos_person('member')::text),
 ('incarnation',(select membership_incarnation::text from atum_private.company_private_cos_pairs
 where company=current_setting('cai.company')::uuid and member=pg_temp.cos_person('member') and state='uncreated'));
-- Queue a real private CoS identity before upgrade (no fake bound rows).
select atum.company_private_cos_ensure(pg_temp.cos_person('member'),current_setting('cai.company')::uuid,
 jsonb_build_object('schemaVersion',1,'requestId',gen_random_uuid(),'action','ensure','trigger','dm_open'));
-- A real ready/bound private pair models the deployed controller's existing pair.
select atum.matrix_human_user_record(pg_temp.cos_person('member'),current_setting('cai.issuer'),
 (select subject from atum.principal_identities where principal=pg_temp.cos_person('member')
 and issuer=current_setting('cai.issuer')),'@cos-member:matrix.invalid');
select atum.company_private_cos_work(current_setting('cai.controller')::uuid,repeat('c',64),null);
select set_config('cos.private.executor',(select executor::text from atum_private.company_private_cos_identity_jobs
 where company=current_setting('cai.company')::uuid and member=pg_temp.cos_person('member')),true);
select atum.company_private_cos_identity_provisioned(current_setting('cai.controller')::uuid,repeat('c',64),
 current_setting('cos.private.executor')::uuid,jsonb_build_object('schemaVersion',1,
 'membershipIncarnation',(select value from public.cos_profile_fixture where key='incarnation'),
 'issuer',current_setting('cai.issuer'),'masUser','COSPRIVATE','matrixUser','@cos-private:matrix.invalid'));
select atum.company_channel_manager_assign(current_setting('cai.controller')::uuid,repeat('c',64),
 current_setting('cai.issuer'),'COSMANAGER','@cos-manager:matrix.invalid');
update atum_private.company_channel_manager set session_state='active',trust='active',
 session_id='COSMANAGERSESSION',session_expires=clock_timestamp()+interval '1 hour';
select atum.company_private_cos_identity_bound(current_setting('cai.controller')::uuid,repeat('c',64),
 current_setting('cos.private.executor')::uuid,jsonb_build_object('schemaVersion',1,
 'membershipIncarnation',(select value from public.cos_profile_fixture where key='incarnation'),
 'issuer',current_setting('cai.issuer'),'masUser','COSPRIVATE','matrixUser','@cos-private:matrix.invalid',
 'roomId','!cos-private:matrix.invalid','profileDigest',repeat('a',64)));
update atum_private.company_private_cos_pairs set state='ready' where company=current_setting('cai.company')::uuid
 and member=pg_temp.cos_person('member');
insert into public.cos_profile_fixture values('controller',current_setting('cai.controller')),
 ('private_executor',current_setting('cos.private.executor'));
-- Pin every deployed name-bearing seam to its actual predecessor body.
create table public.cos_private_legacy_bodies as select oid::regprocedure::text signature,md5(prosrc) body_md5
 from pg_proc where oid in ('atum.company_private_cos_work(uuid,text,uuid)'::regprocedure,
 'atum.company_private_cos_room_plan(uuid,text,uuid,jsonb)'::regprocedure,
 'atum.company_private_cos_controller(uuid,text,uuid,text,jsonb)'::regprocedure);
grant select on public.cos_private_legacy_bodies to service_role;
-- A second populated company is retired before upgrade. Its old name must survive.
select set_config('cos.retired',atum.company_workspace_command_v11(current_setting('cai.owner')::uuid,'create',null,
 jsonb_build_object('requestId',gen_random_uuid(),'displayName','Retired Co'))#>>'{company,id}',true);
select atum.company_ai_assignment_work(current_setting('cai.controller')::uuid,repeat('c',64),null);
select atum.company_ai_identity_bound(current_setting('cai.controller')::uuid,repeat('c',64),j.company,j.agent,j.executor,
 current_setting('cai.issuer'),'RETIREDMAS','@retired-cos:matrix.invalid') from atum_private.company_ai_identity_jobs j
 where j.company=current_setting('cos.retired')::uuid;
update atum_private.company_workspaces set retired_at=clock_timestamp() where principal=current_setting('cos.retired')::uuid;
insert into public.cos_profile_fixture values('retired',current_setting('cos.retired'));
-- Save observable pre-upgrade state, including greeting counts.
create table public.cos_profile_pre as select a.company,a.agent,w.retired_at,
 (select count(*) from atum_private.company_onboarding_welcomes where company=a.company) welcomes,
 (select count(*) from atum_private.company_private_cos_greetings where company=a.company) greetings,
 (select state from atum_private.company_onboarding_welcomes where company=a.company) welcome_state
 from atum_private.company_ai_agents a join atum_private.company_workspaces w on w.principal=a.company;
grant select on public.cos_profile_fixture,public.cos_profile_pre to service_role;
commit;
