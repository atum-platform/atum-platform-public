begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql
insert into atum_private.cloud_disclosures(kind,version,active) values('owner_reader',8,true);
create temporary table reader_sas_enrollment as select atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,
  'https://authority.test/','{"requestId":"17000000-0000-4000-8000-000000000001","kind":"owner_reader","ownerDevice":"OWNER","disclosureVersion":8}') r;
create temporary table reader_sas_session as select atum.cloud_controller_session_begin('16100000-0000-4000-8000-000000000001',
  (select (r->'enrollment'->>'executorId')::uuid from reader_sas_enrollment),repeat('c',64),'create') r;
select atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',
  (select (r->'enrollment'->>'executorId')::uuid from reader_sas_enrollment),repeat('c',64),
  (select (r->>'operationId')::uuid from reader_sas_session),'Reader170',clock_timestamp()+interval '30 minutes');
-- 0212: the first session makes the reader active, and an active reader gets no
-- hand-off. A reader that reports recovery_needed is the one that compares again.
select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  (select (r->'enrollment'->>'executorId')::uuid from reader_sas_enrollment),
  '{"report":"recovery_needed","crossSigned":false,"backupReadable":false}');
select atum.cloud_enrollment_handoff(current_setting('f.owner')::uuid,(select (r->'enrollment'->>'enrollmentId')::uuid from reader_sas_enrollment),'OWNER');
create function pg_temp.reader_controller(p_input jsonb default null) returns jsonb language sql as $$
  select atum.cloud_controller_reader_verification('16100000-0000-4000-8000-000000000001',
    (select (r->'enrollment'->>'executorId')::uuid from reader_sas_enrollment),repeat('c',64),p_input);
$$;
create function pg_temp.reader_owner(p_input jsonb default null) returns jsonb language sql as $$
  select atum.cloud_owner_reader_verification(current_setting('f.owner')::uuid,
    (select (r->'enrollment'->>'enrollmentId')::uuid from reader_sas_enrollment),p_input);
$$;
select is(pg_temp.reader_controller(),'{"verification":null}'::jsonb,'no invented pending verification');
select throws_ok($$select pg_temp.reader_controller('{"flowId":123,"decimal":[1000,1000,1000]}')$$,'P0001','matrix_invalid','flow must be string');
select throws_ok($$select pg_temp.reader_controller('{"flowId":"a","decimal":[999,1000,1000]}')$$,'P0001','matrix_invalid','actual SAS lower bound');
select throws_ok($$select pg_temp.reader_controller('{"flowId":"a","decimal":[1000,9192,1000]}')$$,'P0001','matrix_invalid','actual SAS upper bound');
select throws_ok($$select pg_temp.reader_controller('{"flowId":"a","decimal":[1000,1000,1000],"trusted":true}')$$,'P0001','matrix_invalid','comparison accepts no trust injection');
create temporary table reader_sas_first as select pg_temp.reader_controller('{"flowId":"first","decimal":[1000,9191,4000]}') r;
select is((select r->'verification'->>'state' from reader_sas_first),'pending','actual flow is pending');
select ok((select (r->'verification'->>'expiresAt')::bigint from reader_sas_first)<=floor(extract(epoch from clock_timestamp()+interval '120 seconds')*1000),'flow is short lived');
select is(pg_temp.reader_controller('{"flowId":"first","decimal":[1000,9191,4000]}'),(select r from reader_sas_first),'exact publish replay retains original expiry');
select throws_ok($$select pg_temp.reader_controller('{"flowId":"first","decimal":[1001,9191,4000]}')$$,'P0001','matrix_conflict','flow tuple cannot change');
select throws_ok($$select pg_temp.reader_controller('{"flowId":"second","decimal":[1000,9191,4000]}')$$,'P0001','matrix_pending','no simultaneous pending flows');
select is(pg_temp.reader_owner()->'verification'->>'ownerDevice','OWNER','owner view pins designated native device');
select is(pg_temp.reader_owner()->'verification'->'decimal','[1000,9191,4000]'::jsonb,'owner receives actual reader tuple only on private endpoint');
select throws_ok($$select pg_temp.reader_owner('{"flowId":"first","ownerDevice":"OTHER","decimal":[1000,9191,4000]}')$$,'P0001','matrix_denied','another owner device cannot compare');
select is(pg_temp.reader_owner('{"flowId":"first","ownerDevice":"OWNER","decimal":[1001,9191,4000]}')->'verification'->>'state','cancelled','mismatch permanently cancels');
select is(pg_temp.reader_owner('{"flowId":"first","ownerDevice":"OWNER","decimal":[1001,9191,4000]}')->'verification'->>'state','cancelled','exact mismatch replay remains cancelled');
select throws_ok($$select pg_temp.reader_owner('{"flowId":"first","ownerDevice":"OWNER","decimal":[1000,9191,4000]}')$$,'P0001','matrix_conflict','cancelled result cannot be reinterpreted as match');
select pg_temp.reader_controller('{"flowId":"second","decimal":[1000,9191,4000]}');
select is(pg_temp.reader_owner('{"flowId":"second","ownerDevice":"OWNER","decimal":[1000,9191,4000]}')->'verification'->>'state','confirmed','exact SDK tuple comparison confirms receipt');
select is(pg_temp.reader_controller()->'verification'->>'state','confirmed','controller observes native comparison');
select is((select trust from atum_private.cloud_enrollments where id=(select (r->'enrollment'->>'enrollmentId')::uuid from reader_sas_enrollment)),'recovery_needed','SAS receipt never marks Matrix trust');
select pg_temp.reader_controller('{"flowId":"expired","decimal":[1000,9191,4000]}');
update atum_private.cloud_reader_verifications set expires_at=clock_timestamp()-interval '1 second' where flow_id='expired';
select is(pg_temp.reader_controller()->'verification'->>'state','expired','expired receipt cannot be revived');
select throws_ok($$select pg_temp.reader_owner('{"flowId":"expired","ownerDevice":"OWNER","decimal":[1000,9191,4000]}')$$,'P0001','matrix_denied','late comparison fails');
select is(pg_temp.reader_controller('{"flowId":"expired","decimal":[1000,9191,4000]}')->'verification'->>'state','expired','exact expired replay cannot renew expiry');
select throws_ok($$select atum.cloud_controller_reader_verification('16100000-0000-4000-8000-000000000001',(select (r->'enrollment'->>'executorId')::uuid from reader_sas_enrollment),repeat('d',64),null)$$,'P0001','matrix_denied','stale controller credential cannot read receipt');
select ok(not has_table_privilege('service_role','atum_private.cloud_reader_verifications','SELECT,INSERT,UPDATE,DELETE'),'server owns receipt rows');
select ok(not has_function_privilege('authenticated','atum.cloud_owner_reader_verification(uuid,uuid,jsonb)','EXECUTE'),'browser cannot bypass authenticated HTTP boundary');
select pg_temp.reader_controller('{"flowId":"devicechange","decimal":[1000,9191,4000]}');
update atum_private.cloud_enrollments set owner_device='CHANGED' where id=(select (r->'enrollment'->>'enrollmentId')::uuid from reader_sas_enrollment);
select is(pg_temp.reader_owner(),'{"verification":null}'::jsonb,'old-device receipt not visible after owner device change');
select throws_ok($$select pg_temp.reader_controller('{"flowId":"devicechange","decimal":[1000,9191,4000]}')$$,'P0001','matrix_conflict','device change cannot revive original flow');
update atum_private.cloud_enrollments set handoff_until=clock_timestamp()-interval '1 second' where id=(select (r->'enrollment'->>'enrollmentId')::uuid from reader_sas_enrollment);
select throws_ok($$select pg_temp.reader_owner()$$,'P0001','matrix_denied','handoff expiry fences reads');
select * from finish();
rollback;
