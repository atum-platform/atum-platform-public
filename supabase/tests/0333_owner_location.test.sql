-- 0333: coarse owner location (all-knowing warm-up L3). One row per owner; the same value writes
-- nothing; a changed value advances the owner's cloud-enrollment change_id exactly once; the
-- assignment gains only a nested ownerLocation; a disabled owner stores nothing and loses it;
-- erasure is explicit and leaves the retained principal in place.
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

-- ── Fixture: offer, disclosure, controller, owner A (reports) and owner B (never reports) ──
insert into atum.cloud_trial_offers(
  version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
values(333,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('cloud',1,true);
insert into atum_private.cloud_controllers(id,active,capacity)
values('33300000-0000-4000-8000-000000000001',true,6);
insert into atum_private.cloud_controller_credentials(controller,digest)
values('33300000-0000-4000-8000-000000000001',repeat('c',64));
select set_config('s.controller','33300000-0000-4000-8000-000000000001',true);
select set_config('s.a',atum.matrix_resolve_principal('https://location.test/','LOC-OWNER-A')->>'principal',true);
select set_config('s.b',atum.matrix_resolve_principal('https://location.test/','LOC-OWNER-B')->>'principal',true);
select set_config('s.a_agent',atum.matrix_assign_agent(current_setting('s.a')::uuid,
  'https://location.test/','loc-a','@loc-a:location.test')::text,true);
select set_config('s.b_agent',atum.matrix_assign_agent(current_setting('s.b')::uuid,
  'https://location.test/','loc-b','@loc-b:location.test')::text,true);
select set_config('s.c',atum.matrix_resolve_principal('https://location.test/','LOC-OWNER-C')->>'principal',true);
select set_config('s.d',atum.matrix_resolve_principal('https://location.test/','LOC-OWNER-D')->>'principal',true);
select set_config('s.req_a','33300000-0000-4000-8000-0000000000a1',true);
select set_config('s.req_b','33300000-0000-4000-8000-0000000000b1',true);
select atum.cloud_trial_decide(current_setting('s.a')::uuid,gen_random_uuid(),'accept',333,1);
select atum.cloud_trial_decide(current_setting('s.b')::uuid,gen_random_uuid(),'accept',333,1);
create temporary table s_enroll_a on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.a')::uuid,jsonb_build_object('requestId',current_setting('s.req_a'),'kind','cloud',
    'agentPrincipal',current_setting('s.a_agent'),'ownerDevice','loc-a-device','disclosureVersion',1)) r;
create temporary table s_enroll_b on commit drop as select atum.cloud_enrollment_create(
  current_setting('s.b')::uuid,jsonb_build_object('requestId',current_setting('s.req_b'),'kind','cloud',
    'agentPrincipal',current_setting('s.b_agent'),'ownerDevice','loc-b-device','disclosureVersion',1)) r;
select set_config('s.a_enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll_a),true);
select set_config('s.b_enrollment',(select r->'enrollment'->>'enrollmentId' from s_enroll_b),true);

create temporary table s_baseline on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('c',64),null) feed;
select ok(exists(select 1 from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a') and item->>'executorId' is not null),
  'fixture: both owners have a controller assignment');

-- ── Shape and privileges ──
select has_table('atum_private','owner_locations','the owner-keyed table exists');
select is((select string_agg(column_name,',' order by ordinal_position) from information_schema.columns
    where table_schema='atum_private' and table_name='owner_locations'),
  'owner,city,region,country,time_zone,source,enabled,updated_at',
  'one row per owner: coarse fields, source, the switch, and updated_at; no coordinates, IP or history');
select ok((select relrowsecurity from pg_class where oid='atum_private.owner_locations'::regclass),
  'RLS is enabled');
select ok(not exists(select 1 from unnest(array['public','anon','authenticated','service_role']) r
    where has_table_privilege(r,'atum_private.owner_locations','SELECT')
      or has_table_privilege(r,'atum_private.owner_locations','INSERT')
      or has_table_privilege(r,'atum_private.owner_locations','UPDATE')
      or has_table_privilege(r,'atum_private.owner_locations','DELETE')),
  'every role is revoked from the table directly');
select ok((select exists(select 1 from pg_constraint where conrelid='atum_private.owner_locations'::regclass
    and contype='f' and confrelid='atum.principals'::regclass)),'owner references atum.principals');
select is(left(pg_temp.err(format($q$insert into atum_private.owner_locations(owner,source,country)
    values(%L,'edge','VNM')$q$,current_setting('s.a'))),5),'23514','a country longer than two letters fails');
select is(left(pg_temp.err(format($q$insert into atum_private.owner_locations(owner,source)
    values(%L,'gps')$q$,current_setting('s.a'))),5),'23514','the source is a closed set');

select has_function('atum','owner_location_report',array['uuid','text','text','text','text','text'],
  'the report function exists');
select has_function('atum','owner_location_read',array['uuid'],'the owner read exists');
select has_function('atum','owner_location_set_enabled',array['uuid','boolean'],'the switch exists');
select has_function('atum','owner_location_erase',array['uuid'],'the erase function exists');
select ok(has_function_privilege('service_role','atum.owner_location_report(uuid,text,text,text,text,text)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.owner_location_report(uuid,text,text,text,text,text)'::regprocedure,'EXECUTE')),
  'only service_role may report a location');
select ok(has_function_privilege('service_role','atum.owner_location_read(uuid)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.owner_location_read(uuid)'::regprocedure,'EXECUTE')),
  'only service_role may read the preference');
select ok(has_function_privilege('service_role','atum.owner_location_set_enabled(uuid,boolean)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.owner_location_set_enabled(uuid,boolean)'::regprocedure,'EXECUTE')),
  'only service_role may change the switch');
select ok(has_function_privilege('service_role','atum.owner_location_erase(uuid)','EXECUTE')
    and not exists(select 1 from unnest(array['public','anon','authenticated']) r
      where has_function_privilege(r,'atum.owner_location_erase(uuid)'::regprocedure,'EXECUTE')),
  'only service_role may erase a location');
select ok((select prosecdef and proconfig='{"search_path=pg_catalog, pg_temp"}' from pg_proc
    where oid='atum.owner_location_report(uuid,text,text,text,text,text)'::regprocedure),
  'the report is security definer with the pinned search path');

-- ── The default is on, with no value yet ──
select is(atum.owner_location_read(current_setting('s.a')::uuid),'{"enabled": true}'::jsonb,
  'an owner who never reported reads as enabled with no coarse value');

-- ── Report semantics ──
select set_config('s.change_before',(select change_id::text from atum_private.cloud_enrollments
  where id=current_setting('s.a_enrollment')::uuid),true);
select set_config('s.updated_before',(select updated_at::text from atum_private.cloud_enrollments
  where id=current_setting('s.a_enrollment')::uuid),true);
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,'  Ho Chi Minh City ','Ho Chi Minh','vn',
  'Asia/Ho_Chi_Minh','edge') as first \gset
reset role;
select ok(:'first'::boolean,'the first edge report is accepted');
select is((select row(city,region,country,time_zone,source,enabled) from atum_private.owner_locations
    where owner=current_setting('s.a')::uuid),
  row('Ho Chi Minh City'::text,'Ho Chi Minh'::text,'VN'::text,'Asia/Ho_Chi_Minh'::text,'edge'::text,true),
  'the report is trimmed, the country uppercased, the zone kept');
select ok((select change_id from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid) > current_setting('s.change_before')::bigint,
  'a first report advances the enrollment change_id');

-- Same value: no write, no change_id bump.
select set_config('s.change_before',(select change_id::text from atum_private.cloud_enrollments
  where id=current_setting('s.a_enrollment')::uuid),true);
select set_config('s.updated_before',(select updated_at::text from atum_private.owner_locations
  where owner=current_setting('s.a')::uuid),true);
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,'Ho Chi Minh City','Ho Chi Minh','VN',
  'Asia/Ho_Chi_Minh','edge') as same \gset
reset role;
select ok(:'same'::boolean,'a same-value re-send is accepted');
select is((select change_id::text from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid),current_setting('s.change_before'),
  'a same-value re-send does not advance change_id');
select is((select updated_at::text from atum_private.owner_locations
    where owner=current_setting('s.a')::uuid),current_setting('s.updated_before'),
  'and does not touch updated_at');

-- Changed city: one write, one change_id bump.
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,'Hanoi','Hanoi','VN',
  'Asia/Ho_Chi_Minh','edge') as changed \gset
reset role;
select ok(:'changed'::boolean,'a changed city is accepted');
select is((select city from atum_private.owner_locations where owner=current_setting('s.a')::uuid),
  'Hanoi','the latest accepted report wins');
select ok((select change_id from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid) > current_setting('s.change_before')::bigint,
  'a changed value advances the enrollment change_id');
select is((select count(*) from atum_private.owner_locations where owner=current_setting('s.a')::uuid),1::bigint,
  'one row per owner');

-- Degenerate and malformed edge reports change nothing.
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,null,null,null,null,'edge') as empty \gset
select atum.owner_location_report(current_setting('s.a')::uuid,repeat('x',97),null,null,null,'edge') as long_city \gset
select atum.owner_location_report(current_setting('s.a')::uuid,null,'',null,null,'edge') as blank_region \gset
select atum.owner_location_report(current_setting('s.a')::uuid,'Hanoi','Hanoi','VNM','Mars/Olympus','edge') as bad_country \gset
select atum.owner_location_report(current_setting('s.a')::uuid,'Hanoi',null,null,null,'gps') as bad_source \gset
reset role;
select ok(not :'empty'::boolean,'an edge report with no coarse fact is refused');
select ok(not :'long_city'::boolean,'a city longer than the bound is discarded, leaving no coarse fact');
select ok(not :'blank_region'::boolean,'a blank region leaves no coarse fact');
select ok(not :'bad_country'::boolean,'an invalid country refuses the whole report');
select is((select country from atum_private.owner_locations where owner=current_setting('s.a')::uuid),
  'VN','the stored country stays the earlier valid value');
select ok(not :'bad_source'::boolean,'a source outside edge/zone is refused');
select is((select city from atum_private.owner_locations where owner=current_setting('s.a')::uuid),
  'Hanoi','none of the refused/partial reports lost the stored city');
select is((select change_id from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid),
  current_setting('s.change_before')::bigint+1,'a partial report that changed nothing advanced nothing');

-- A zone-sourced report derives a city label and keeps the zone.
select set_config('s.change_before',(select change_id::text from atum_private.cloud_enrollments
  where id=current_setting('s.a_enrollment')::uuid),true);
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,null,null,null,'Asia/Ho_Chi_Minh','zone') as zone_city \gset
reset role;
select ok(:'zone_city'::boolean,'a zone-sourced report is accepted');
select is((select row(city,region,country,source) from atum_private.owner_locations
    where owner=current_setting('s.a')::uuid),
  row('Ho Chi Minh'::text,null::text,null::text,'zone'::text),'the city label comes from the zone and the source is zone');
select ok((select change_id from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid) > current_setting('s.change_before')::bigint,
  'the zone upgrade advances the enrollment change_id');

select is(pg_temp.err_detail(format($q$select atum.owner_location_report(null,'X',null,null,null,'edge')$q$)),
  'matrix_invalid/','a null owner is invalid');
select is(pg_temp.err_detail(format($q$select atum.owner_location_report(%L,'X',null,null,null,'edge')$q$,gen_random_uuid())),
  'matrix_denied/','an unknown owner is refused');
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,null,null,null,'Mars/Olympus','zone') as unknown_zone \gset
reset role;
select ok(not :'unknown_zone'::boolean,'a zone-sourced unknown zone is refused');

-- ── The owner's read and the one switch ──
select is(atum.owner_location_read(current_setting('s.a')::uuid),
  jsonb_build_object('enabled',true,'city','Ho Chi Minh'),
  'the owner read carries the enabled coarse value and no source/zone internals');
set local role service_role;
select atum.owner_location_set_enabled(current_setting('s.a')::uuid,false) as off \gset
reset role;
select is(:'off'::jsonb,'{"enabled": false}'::jsonb,'turning it off returns the off view and no value');
select is((select row(city,region,country,time_zone,enabled) from atum_private.owner_locations
    where owner=current_setting('s.a')::uuid),row(null::text,null::text,null::text,null::text,false),
  'off clears every coarse value immediately and keeps the choice');
select set_config('s.change_before',(select change_id::text from atum_private.cloud_enrollments
  where id=current_setting('s.a_enrollment')::uuid),true);
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,'Hanoi','Hanoi','VN','Asia/Ho_Chi_Minh','edge') as while_off \gset
reset role;
select ok(not :'while_off'::boolean,'a report while off is not accepted');
select is((select city from atum_private.owner_locations where owner=current_setting('s.a')::uuid),null::text,
  'a report while off stores no value');
select is((select change_id::text from atum_private.cloud_enrollments
    where id=current_setting('s.a_enrollment')::uuid),current_setting('s.change_before'),
  'a report while off bumps nothing');
set local role service_role;
select atum.owner_location_set_enabled(current_setting('s.a')::uuid,true) as on \gset
reset role;
select is(:'on'::jsonb,'{"enabled": true}'::jsonb,'turning it back on stores no location by itself');
select is(atum.owner_location_set_enabled(current_setting('s.c')::uuid,true),'{"enabled": true}'::jsonb,
  'enabling an owner with no row is the default view');
-- Off with no row must be durable: an UPDATE-only switch would no-op and the read would report the
-- default on, so the next roster read would store a city again for an owner who said off.
select is(atum.owner_location_set_enabled(current_setting('s.d')::uuid,false),'{"enabled": false}'::jsonb,
  'turning it off with no row records the off choice');
select is(atum.owner_location_read(current_setting('s.d')::uuid),'{"enabled": false}'::jsonb,
  'the read stays off after an off with no row');
set local role service_role;
select atum.owner_location_report(current_setting('s.d')::uuid,'Hanoi','Hanoi','VN','Asia/Ho_Chi_Minh','edge') as d_while_off \gset
reset role;
select ok(not :'d_while_off'::boolean,'a report for an owner who turned it off with no row is refused');
select is((select row(enabled,city,region,country,time_zone) from atum_private.owner_locations
    where owner=current_setting('s.d')::uuid),row(false,null::text,null::text,null::text,null::text),
  'the no-row off writes one disabled, valueless row');
select is(atum.owner_location_read(current_setting('s.d')::uuid),'{"enabled": false}'::jsonb,
  'the refused report did not flip the off choice');

-- ── Assignments: only the reported owner gains the field, and only while on ──
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,'Hanoi','Hanoi','VN','Asia/Ho_Chi_Minh','edge') as restored \gset
reset role;
create temporary table s_after on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('c',64),null) feed;
select is((select item from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b')),
  (select item from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b')),
  'an unreported owner''s assignment is byte-identical to 0247''s output');
select ok(not exists(select 1 from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.b') and item ? 'ownerLocation'),
  'an unreported owner carries no ownerLocation key');
select is((select item - 'ownerLocation' - 'changeId' from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),
  (select item - 'changeId' from jsonb_array_elements((select feed from s_baseline)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),
  'a reported owner''s assignment gains only ownerLocation');
select is((select item->'ownerLocation' from jsonb_array_elements((select feed from s_after)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a')),
  '{"city": "Hanoi", "region": "Hanoi", "country": "VN"}'::jsonb,
  'the field carries the coarse value and nothing else');

set local role service_role;
select atum.owner_location_set_enabled(current_setting('s.a')::uuid,false) as off_again \gset
reset role;
create temporary table s_off on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('c',64),null) feed;
select ok(not exists(select 1 from jsonb_array_elements((select feed from s_off)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a') and item ? 'ownerLocation'),
  'an owner who turned it off carries no ownerLocation key');

-- ── Direct reads are closed; anon and authenticated cannot execute ──
set local role authenticated;
select is(left(pg_temp.err($$select city from atum_private.owner_locations$$),5),'42501',
  'authenticated cannot read the table directly');
select is(left(pg_temp.err(format($q$select atum.owner_location_report(%L,'X',null,null,null,'edge')$q$,
  current_setting('s.a'))),5),'42501','authenticated cannot execute the report');
select is(left(pg_temp.err(format($q$select atum.owner_location_set_enabled(%L,false)$q$,
  current_setting('s.a'))),5),'42501','authenticated cannot change the switch');
reset role;
set local role anon;
select is(left(pg_temp.err($$select city from atum_private.owner_locations$$),5),'42501',
  'anon cannot read the table directly');
reset role;
set local role service_role;
select is(left(pg_temp.err($$select city from atum_private.owner_locations$$),5),'42501',
  'even service_role cannot read the table directly');
reset role;

-- ── Explicit erasure with a retained (tombstoned) principal ──
update atum.principals set state='suspended' where id=current_setting('s.a')::uuid;
set local role service_role;
select atum.owner_location_erase(current_setting('s.a')::uuid) as erased \gset
select atum.owner_location_erase(current_setting('s.a')::uuid) as erased_again \gset
reset role;
select ok(:'erased'::boolean,'erasure removes a stored row');
select ok(not exists(select 1 from atum_private.owner_locations where owner=current_setting('s.a')::uuid),
  'the owner has no location row after erasure');
select ok(exists(select 1 from atum.principals where id=current_setting('s.a')::uuid),
  'the principal is retained as a tombstone');
select ok(not :'erased_again'::boolean,'a repeated erasure reports nothing removed');
select is(atum.owner_location_read(current_setting('s.b')::uuid),'{"enabled": true}'::jsonb,
  'another owner''s state is untouched');

-- ── Erasure leaves no row; off must still be durable, and on again resumes reporting ──
set local role service_role;
select atum.owner_location_set_enabled(current_setting('s.a')::uuid,false) as off_after_erase \gset
reset role;
select is(:'off_after_erase'::jsonb,'{"enabled": false}'::jsonb,
  'off after erasure writes the off choice with no row to update');
set local role service_role;
select atum.owner_location_report(current_setting('s.a')::uuid,'Hanoi','Hanoi','VN','Asia/Ho_Chi_Minh','edge') as report_after_erase \gset
reset role;
select ok(not :'report_after_erase'::boolean,'a report after erase then off is not accepted');
select is(atum.owner_location_read(current_setting('s.a')::uuid),'{"enabled": false}'::jsonb,
  'erase -> off -> report stays off with no value');
create temporary table s_after_erase on commit drop as
  select atum.cloud_controller_assignments(current_setting('s.controller')::uuid,repeat('c',64),null) feed;
select ok(not exists(select 1 from jsonb_array_elements((select feed from s_after_erase)->'assignments') item
    where item->>'ownerPrincipal'=current_setting('s.a') and item ? 'ownerLocation'),
  'an erased, off, then reporting owner carries no ownerLocation');
set local role service_role;
select atum.owner_location_set_enabled(current_setting('s.a')::uuid,true) as on_after_erase \gset
select atum.owner_location_report(current_setting('s.a')::uuid,'Hanoi','Hanoi','VN','Asia/Ho_Chi_Minh','edge') as report_after_on \gset
reset role;
select is(:'on_after_erase'::jsonb,'{"enabled": true}'::jsonb,
  'turning it on again stores no location by itself');
select ok(:'report_after_on'::boolean,'the next report after on again is accepted');
select is(atum.owner_location_read(current_setting('s.a')::uuid),
  jsonb_build_object('enabled',true,'city','Hanoi','region','Hanoi','country','VN'),
  'on again then report records the coarse value');

select * from finish();
rollback;
