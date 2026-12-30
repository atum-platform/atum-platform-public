-- 0247: per-owner time zone (A38). One value per owner; same zone writes nothing; a changed zone
-- advances the owner's cloud-enrollment change_id exactly once; assignments gain only ownerTimeZone;
-- an unknown zone is ignored; erasure is explicit and leaves the retained principal in place.
begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
begin execute p_sql; return 'no error';
exception when others then return sqlstate||'/'||sqlerrm||'/'; end $$;
create function pg_temp.err_detail(p_sql text) returns text language plpgsql as $$
declare d text;
begin execute p_sql; return 'no error';
exception when others then get stacked diagnostics d = pg_exception_detail; return sqlerrm||'/'||coalesce(d,''); end $$;

-- ── Fixture: offer, disclosure, controller, owner A (reported) and owner B (unreported) ──
insert into atum.cloud_trial_offers(
  version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(247,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity)
values('24700000-0000-4000-8000-000000000001',true,6);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('24700000-0000-4000-8000-000000000001',repeat('e',64));
select set_config('s.controller','24700000-0000-4000-8000-000000000001',true);
select set_config('s.a',atum.matrix_resolve_principal('https://timezone.test/','TZ-OWNER-A')->>'principal',true);
select set_config('s.b',atum.matrix_resolve_principal('https://timezone.test/','TZ-OWNER-B')->>'principal',true);
select set_config('s.a_agent',atum.matrix_assign_agent(current_setting('s.a')::uuid,
  'https://timezone.test/','tz-a','@tz-a:timezone.test')::text,true);
select set_config('s.b_agent',atum.matrix_assign_agent(current_setting('s.b')::uuid,
  'https://timezone.test/','tz-b','@tz-b:timezone.test')::text,true);
select set_config('s.req_a','24700000-0000-4000-8000-0000000000a1',true);
select set_config('s.req_b','24700000-0000-4000-8000-0000000000b1',true);
select atum.cloud_trial_decide(current_setting('s.a')::uuid,gen_random_uuid(),'accept',247,1);
select atum.cloud_trial_decide(current_setting('s.b')::uuid,gen_random_uuid(),'accept',247,1);
create temporary table s_enroll_a on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.a')::uuid,jsonb_build_object('requestId',current_setting('s.req_a'),'kind','cloud',
    'agentPrincipal',current_setting('s.a_agent'),'ownerDevice','tz-a-device','disclosureVersion',1)) r;
create temporary table s_enroll_b on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.b')::uuid,jsonb_build_object('requestId',current_setting('s.req_b'),'kind','cloud',
    'agentPrincipal',current_setting('s.b_agent'),'ownerDevice','tz-b-device','disclosureVersion',1)) r;
select set_config('s.a_enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll_a),true);
select set_config('s.b_enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll_b),true);

-- The 0233 output before any report: 0247 is the only thing that changes this function.
create temporary table s_baseline on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('e',64),null) feed;
select ok(exists(select 1 from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a') and item->>'executorId' is not null),
  'fixture: both owners have a controller assignment');

-- ── Shape and privileges ──
select has_table('atum_private','owner_time_zones','the owner-keyed table exists');
select is((select string_agg(column_name,',' order by ordinal_position) from information_schema.columns
    where table_schema='atum_private' and table_name='owner_time_zones'),'owner,zone',
  'exactly owner and zone: no changed_at and no per-device column');
select ok((select relrowsecurity from pg_class where oid='atum_private.owner_time_zones'::regclass),
  'RLS is enabled');
select ok(not exists(select 1 from unnest(array['public','anon','authenticated','service_role']) r
    where has_table_privilege(r,'atum_private.owner_time_zones','SELECT')
      or has_table_privilege(r,'atum_private.owner_time_zones','INSERT')
      or has_table_privilege(r,'atum_private.owner_time_zones','UPDATE')
      or has_table_privilege(r,'atum_private.owner_time_zones','DELETE')),
  'every role is revoked from the table directly');
select ok((select exists(select 1 from pg_constraint where conrelid='atum_private.owner_time_zones'::regclass
    and contype='f' and confrelid='atum.principals'::regclass)),'owner references atum.principals');
select is(left(pg_temp.err(format($q$insert into atum_private.owner_time_zones(owner,zone)
    values(%L,'')$q$,current_setting('s.a'))),5),'23514','an empty zone violates the length check');
select is(left(pg_temp.err(format($q$insert into atum_private.owner_time_zones(owner,zone)
    values(%L,repeat('A',65))$q$,current_setting('s.a'))),5),'23514','a zone longer than 64 violates the length check');

select has_function('atum','owner_time_zone_report',array['uuid','text'],'the report function exists');
select has_function('atum','owner_time_zone_erase',array['uuid'],'the erase function exists');
select ok(has_function_privilege('service_role','atum.owner_time_zone_report(uuid,text)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.owner_time_zone_report(uuid,text)'::regprocedure,'EXECUTE')),
  'only service_role may report a zone');
select ok(has_function_privilege('service_role','atum.owner_time_zone_erase(uuid)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.owner_time_zone_erase(uuid)'::regprocedure,'EXECUTE')),
  'only service_role may erase a zone');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
    where oid='atum.owner_time_zone_report(uuid,text)'::regprocedure),
  'the report is security definer with the pinned search path');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
    where oid='atum.owner_time_zone_erase(uuid)'::regprocedure),
  'the erase is security definer with the pinned search path');

-- ── Report semantics ──
set local role service_role;
select atum.owner_time_zone_report(current_setting('s.a')::uuid,'Asia/Ho_Chi_Minh') as first \gset
reset role;
select ok(:'first'::boolean,'the first report is accepted');
select is((select zone from atum_private.owner_time_zones where owner=current_setting('s.a')::uuid),
  'Asia/Ho_Chi_Minh','the first report is stored');
select set_config('s.change_before',(select change_id::text from atum_private.cloud_enrollments
  where id=current_setting('s.a_enrollment')::uuid),true);
select set_config('s.updated_before',(select updated_at::text from atum_private.cloud_enrollments
  where id=current_setting('s.a_enrollment')::uuid),true);

-- Same zone: no write, no change_id bump.
set local role service_role;
select atum.owner_time_zone_report(current_setting('s.a')::uuid,'Asia/Ho_Chi_Minh') as same \gset
reset role;
select ok(:'same'::boolean,'a same-zone re-send is accepted');
select is((select change_id::text from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid),current_setting('s.change_before'),
  'a same-zone re-send does not advance change_id');
select is((select updated_at::text from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid),current_setting('s.updated_before'),
  'and writes the enrollment not at all');

-- Changed zone: one write, one change_id bump.
set local role service_role;
select atum.owner_time_zone_report(current_setting('s.a')::uuid,'Asia/Tokyo') as changed \gset
reset role;
select ok(:'changed'::boolean,'a changed known zone is accepted');
select is((select zone from atum_private.owner_time_zones where owner=current_setting('s.a')::uuid),
  'Asia/Tokyo','the latest accepted report wins');
select is((select change_id from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid),
  current_setting('s.change_before')::bigint+1,'a changed zone advances change_id exactly once');
select is((select count(*) from atum_private.owner_time_zones where owner=current_setting('s.a')::uuid),1::bigint,
  'one row per owner');

-- Unknown, malformed and boundary values.
set local role service_role;
select atum.owner_time_zone_report(current_setting('s.a')::uuid,'Mars/Olympus') as unknown \gset
select atum.owner_time_zone_report(current_setting('s.a')::uuid,'+07:00') as offset \gset
select atum.owner_time_zone_report(current_setting('s.a')::uuid,'asia/tokyo') as lowercase \gset
select atum.owner_time_zone_report(current_setting('s.a')::uuid,'') as empty \gset
select atum.owner_time_zone_report(current_setting('s.a')::uuid,repeat('A',65)) as long \gset
select atum.owner_time_zone_report(current_setting('s.a')::uuid,null) as missing \gset
reset role;
select ok(not :'unknown'::boolean,'a lexically valid but unknown zone is ignored');
select ok(not :'offset'::boolean,'an offset is not an IANA name');
select ok(not :'lowercase'::boolean,'a lowercase name is refused');
select ok(not :'empty'::boolean,'an empty value is refused');
select ok(not :'long'::boolean,'a value longer than 64 is refused');
select ok(not :'missing'::boolean,'a missing value is refused');
select is((select zone from atum_private.owner_time_zones where owner=current_setting('s.a')::uuid),
  'Asia/Tokyo','none of the refused values changed the stored zone');
select is((select change_id from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid),
  current_setting('s.change_before')::bigint+1,'and none of them advanced change_id');
select is(pg_temp.err_detail(format($q$select atum.owner_time_zone_report(null,%L)$q$,'UTC')),
  'matrix_invalid/','a null owner is invalid');
select is(pg_temp.err_detail(format($q$select atum.owner_time_zone_report(%L,'UTC')$q$,gen_random_uuid())),
  'matrix_denied/','an unknown owner is refused');

-- ── Assignments: only the reported owner gains the field ──
create temporary table s_after on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('e',64),null) feed;
select is((select item from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b')),
  (select item from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b')),
  'an unreported owner''s assignment is byte-identical to 0233''s output');
select ok(not exists(select 1 from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b') and item ? 'ownerTimeZone'),
  'an unreported owner carries no ownerTimeZone key');
select is((select item - 'ownerTimeZone' - 'changeId' from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),
  (select item - 'changeId' from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),
  'a reported owner''s assignment gains only ownerTimeZone');
select is((select item->>'ownerTimeZone' from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),'Asia/Tokyo',
  'and the field is the stored zone');

-- ── Direct reads are closed; anon and authenticated cannot execute ──
set local role authenticated;
select is(left(pg_temp.err($$select zone from atum_private.owner_time_zones$$),5),'42501',
  'authenticated cannot read the table directly');
select is(left(pg_temp.err(format($q$select atum.owner_time_zone_report(%L,'UTC')$q$,current_setting('s.a'))),5),
  '42501','authenticated cannot execute the report');
select is(left(pg_temp.err(format($q$select atum.owner_time_zone_erase(%L)$q$,current_setting('s.a'))),5),
  '42501','authenticated cannot execute the erase');
reset role;
set local role anon;
select is(left(pg_temp.err($$select zone from atum_private.owner_time_zones$$),5),'42501',
  'anon cannot read the table directly');
select is(left(pg_temp.err(format($q$select atum.owner_time_zone_report(%L,'UTC')$q$,current_setting('s.a'))),5),
  '42501','anon cannot execute the report');
reset role;
set local role service_role;
select is(left(pg_temp.err($$select zone from atum_private.owner_time_zones$$),5),'42501',
  'even service_role cannot read the table directly');
reset role;

-- ── Explicit erasure with a retained (tombstoned) principal ──
-- The account-deletion contract keeps the principal row and erases its data; a suspension is the
-- closest state this tree can express today (there is no 'deleted' principal state yet).
update atum.principals set state='suspended' where id=current_setting('s.a')::uuid;
set local role service_role;
select atum.owner_time_zone_report(current_setting('s.b')::uuid,'UTC') as seed_b \gset
select atum.owner_time_zone_report(current_setting('s.a')::uuid,'Asia/Tokyo') as restore \gset
select atum.owner_time_zone_erase(current_setting('s.a')::uuid) as erased \gset
select atum.owner_time_zone_erase(current_setting('s.a')::uuid) as erased_again \gset
reset role;
select ok(:'erased'::boolean,'erasure removes a stored row');
select ok(not exists(select 1 from atum_private.owner_time_zones where owner=current_setting('s.a')::uuid),
  'the owner has no time-zone row after erasure');
select ok(exists(select 1 from atum.principals where id=current_setting('s.a')::uuid),
  'the principal is retained as a tombstone');
select ok(not :'erased_again'::boolean,'a repeated erasure reports nothing removed');
select is((select zone from atum_private.owner_time_zones where owner=current_setting('s.b')::uuid),
  'UTC','another owner''s zone is untouched');

select * from finish();
rollback;
