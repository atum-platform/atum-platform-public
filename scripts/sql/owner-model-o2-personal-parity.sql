-- Real personal creation, routine seeds and tombstones; rollback all fixture rows.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
insert into atum.principals(id,kind) values
 ('44900000-0000-4000-8000-000000000011','human'),
 ('44900000-0000-4000-8000-000000000012','agent');
insert into atum_private.owner_time_zones(owner,zone)
 values('44900000-0000-4000-8000-000000000011','Asia/Ho_Chi_Minh');
update atum_private.agent_routine_seed_settings set enabled=true where agent is null;
insert into atum.matrix_agents(owner,principal,issuer,mas_user,matrix_user,answering_mode)
 values('44900000-0000-4000-8000-000000000011','44900000-0000-4000-8000-000000000012',
 'https://o2-personal.test','personal','@personal:o2-personal.test','local');
-- Review reproduction: auth-user ownership has no principal to join.
insert into auth.users(id,email,created_at,updated_at)
 values('44900000-0000-4000-8000-000000000013','o2-legacy@example.test',now(),now());
create temp table o2_admin_before as select atum.admin_report_assistants(1) report;
insert into atum.assistants(id,owner_user_id,display_name)
 values('44900000-0000-4000-8000-000000000014','44900000-0000-4000-8000-000000000013','Legacy personal');
select is((atum.admin_report_assistants(1)#>>'{assistants,total}')::bigint,
 (select (report#>>'{assistants,total}')::bigint+1 from o2_admin_before),
 'review reproduction: legacy personal assistant increments total');
-- Exercise both status buckets and the legacy retirement trigger path.
update atum.assistants set status='retired' where id='44900000-0000-4000-8000-000000000014';
insert into atum.assistants(id,owner_user_id,display_name)
 values('44900000-0000-4000-8000-000000000015','44900000-0000-4000-8000-000000000013','Legacy active');
select is((select count(*) from atum.assistants where owner_user_id='44900000-0000-4000-8000-000000000013' and owner_principal is null),2::bigint,
 'fixtures retain the legacy null-principal ownership shape');
select is((atum.admin_report_assistants(1)#>>'{assistants,by_status,active}')::bigint,
 (select coalesce((report#>>'{assistants,by_status,active}')::bigint,0)+1 from o2_admin_before),
 'legacy active assistant increments active status count');
select is((atum.admin_report_assistants(1)#>>'{assistants,by_status,retired}')::bigint,
 (select coalesce((report#>>'{assistants,by_status,retired}')::bigint,0)+1 from o2_admin_before),
 'legacy retired assistant increments retired status count');
select to_regprocedure('atum.admin_report_assistants_pre_0449(integer)') is not null as o2_has_predecessor \gset
\if :o2_has_predecessor
select is(atum.admin_report_assistants(days),atum.admin_report_assistants_pre_0449(days),
 'complete personal admin output matches retained predecessor, days='||coalesce(days::text,'default'))
 from unnest(array[1,14,90,null,0,100]) days;
\endif
-- Normalize generated IDs and clock-derived fields only. Compare all authored
-- assistant/routine fields and both receipt -> routine relationships.
select jsonb_build_object(
 'reports',(select jsonb_agg(atum.admin_report_assistants(days) order by ord)
   from unnest(array[1,14,90,null,0,100]) with ordinality d(days,ord)),
 'legacy_assistants',(select jsonb_agg(to_jsonb(a)-array['identity_id','created_at','updated_at','mark_shape','mark_color'] order by id)
   from atum.assistants a where owner_user_id='44900000-0000-4000-8000-000000000013'),
 'assistants',(select jsonb_agg(to_jsonb(a)-array['id','identity_id','created_at','updated_at','mark_shape','mark_color'])
   from atum.assistants a where principal='44900000-0000-4000-8000-000000000012'),
 'routines',(select jsonb_agg(to_jsonb(r)-array['id','assistant','created_at','updated_at','next_run_at'] order by title)
   from atum_private.agent_routines r where agent='44900000-0000-4000-8000-000000000012'),
 'receipts',(select jsonb_agg(jsonb_build_object('key',s.seed_key,'title',r.title,'linked',r.id is not null) order by s.seed_key)
   from atum_private.agent_routine_seeds s left join atum_private.agent_routines r on r.id=s.routine
   where s.agent='44900000-0000-4000-8000-000000000012'))::text as o2_personal_snapshot \gset
-- Retain personal tombstones, exactly as before O2.
delete from atum.assistants where principal='44900000-0000-4000-8000-000000000012';
select count(*)::text as o2_personal_tombstones from atum_private.agent_routine_seeds
 where agent='44900000-0000-4000-8000-000000000012' \gset
select * from finish();
rollback;
insert into public.o2_personal_parity(snapshot,tombstones) values(:'o2_personal_snapshot'::jsonb,:'o2_personal_tombstones'::integer);
