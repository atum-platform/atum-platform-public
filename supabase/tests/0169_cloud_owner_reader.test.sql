begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

insert into atum_private.cloud_disclosures(kind,version,active) values('owner_reader',8,true);
create temporary table reader_enrollment as select atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,
  'https://authority.test/',jsonb_build_object('requestId','16800000-0000-4000-8000-000000000001','kind','owner_reader','ownerDevice','OWNER-READER','disclosureVersion',8)) r;
select is((select r->'enrollment'->>'kind' from reader_enrollment),'owner_reader','native owner enrollment creates the distinct reader kind');
select is((select agent::text from atum_private.cloud_enrollments where id=(select (r->'enrollment'->>'enrollmentId')::uuid from reader_enrollment)),null,'reader has no agent principal');
select is((select device from atum.matrix_executors where id=(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment)) like 'ATUM_COMPANION_%',true,'reader receives only the companion device family');
select is((select subject from atum_private.cloud_owner_reader_bindings where enrollment=(select (r->'enrollment'->>'enrollmentId')::uuid from reader_enrollment)),
  '01JDRVCMPNXQ7R8S9T0V2W3X4Y','reader subject is derived from the configured owner issuer binding');
select is(atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object('requestId','16800000-0000-4000-8000-000000000001','kind','owner_reader','ownerDevice','OWNER-READER','disclosureVersion',8)),
  (select r from reader_enrollment),'exact request replay returns the original reader enrollment');
select is(atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object('requestId','16800000-0000-4000-8000-000000000002','kind','owner_reader','ownerDevice','SECOND','disclosureVersion',8))->'enrollment'->>'enrollmentId',
  (select r->'enrollment'->>'enrollmentId' from reader_enrollment),'a new request converges on the one live reader');
select throws_ok($$select atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object('requestId','16800000-0000-4000-8000-000000000001','kind','owner_reader','ownerDevice','CHANGED','disclosureVersion',8))$$,
  'P0001','matrix_conflict','a replay cannot change its body');
select throws_ok($$select atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,'https://other.test/',jsonb_build_object('requestId','16800000-0000-4000-8000-000000000001','kind','owner_reader','ownerDevice','OWNER-READER','disclosureVersion',8))$$,
  'P0001','matrix_conflict','a replay cannot change the recorded issuer');
select throws_ok($$select atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,'https://other.test/',jsonb_build_object('requestId','16800000-0000-4000-8000-000000000004','kind','owner_reader','ownerDevice','OWNER','disclosureVersion',8))$$,
  'P0001','matrix_denied','an unbound issuer cannot select a reader subject');
create temporary table reader_session as select atum.cloud_controller_session_begin('16100000-0000-4000-8000-000000000001',
  (select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),repeat('c',64),'create') r;
select is((select r->>'masUser' from reader_session),'01JDRVCMPNXQ7R8S9T0V2W3X4Y','reader session acts as the owner MAS user');
select throws_ok($$select atum.cloud_controller_session_begin('16100000-0000-4000-8000-000000000001',(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),repeat('c',64),'create')$$,
  'P0001','matrix_pending','unknown reader create is durably pending and never retried blindly');
select throws_ok($$select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),'{"report":"trusted","crossSigned":true,"backupReadable":true}')$$,
  'P0001','matrix_denied','phantom trusted report is denied before a current reader session exists');
select ok(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),repeat('c',64),
  (select (r->>'operationId')::uuid from reader_session),'Reader169',clock_timestamp()+interval '30 minutes'),'owner reader session finishes through its dedicated fence');
select is(atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),
  '{"report":"recovery_needed","crossSigned":false,"backupReadable":false}') ->> 'trust','recovery_needed','false recovery evidence is accepted without pretending it is trusted');
select is(atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),
  '{"report":"trusted","crossSigned":true,"backupReadable":true}') ->> 'state','active','trusted reader reaches active only with both verified facts');
select is(atum.cloud_owner_reader_authorization('16100000-0000-4000-8000-000000000001',(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),repeat('c',64))->>'readAllowed','true','active trusted reader receives only a bounded read authorization');
-- Wallet access has no trial/paid-through deadline; the native five-second
-- read authorization and executor expiry still bound each refresh.
create temporary table reader_wallet_authorization as select
  atum.cloud_owner_reader_authorization('16100000-0000-4000-8000-000000000001',
    (select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),repeat('c',64)) r;
select ok((select (r->>'validUntil')::bigint <= floor(extract(epoch from clock_timestamp()+interval '5 seconds')*1000)::bigint
  and (r->>'validUntil')::bigint > floor(extract(epoch from clock_timestamp())*1000)::bigint
  from reader_wallet_authorization),'wallet reader authorization remains bounded to five seconds');
select ok((select (r->>'validUntil')::bigint <= (select floor(extract(epoch from expires_at)*1000)::bigint
  from atum.matrix_executors where id=(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment))
  from reader_wallet_authorization),'wallet reader authorization cannot exceed its executor lifetime');
create temporary table reader_rotate as select atum.cloud_controller_session_begin('16100000-0000-4000-8000-000000000001',
  (select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),repeat('c',64),'rotate') r;
select is((select r->>'sessionId' from reader_rotate),'Reader169','rotation preserves the same session identifier');
select throws_ok($$select atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',(select (r->'enrollment'->>'executorId')::uuid from reader_enrollment),repeat('c',64),(select (r->>'operationId')::uuid from reader_rotate),'OtherReader',clock_timestamp()+interval '30 minutes')$$,
  'P0001','matrix_conflict','rotation cannot replace the durable session identifier');
select is(atum.cloud_controller_lease('16100000-0000-4000-8000-000000000001',jsonb_build_object('operation','acquire','executorId',(select r->'enrollment'->>'executorId' from reader_enrollment),'protocol',3,'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser"]'::jsonb,'definitionRevision',7))) ->> 'reason',
  'not_eligible','owner reader cannot hold a task lease');
select ok(not has_table_privilege('service_role','atum_private.cloud_owner_reader_bindings','SELECT,INSERT,UPDATE,DELETE'),'reader owner binding is private even to service direct table access');
select atum.cloud_enrollment_revoke(current_setting('f.owner')::uuid,(select (r->'enrollment'->>'enrollmentId')::uuid from reader_enrollment));
select atum.cloud_enrollment_revoked(current_setting('f.owner')::uuid,(select (r->'enrollment'->>'enrollmentId')::uuid from reader_enrollment),'Reader169');
create temporary table reader_reenrollment as select atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object('requestId','16800000-0000-4000-8000-000000000003','kind','owner_reader','ownerDevice','NEW','disclosureVersion',8)) r;
select isnt((select r->'enrollment'->>'enrollmentId' from reader_reenrollment),(select r->'enrollment'->>'enrollmentId' from reader_enrollment),'revoked reader permits a new logical enrollment');
select is(atum.cloud_owner_reader_enrollment_create(current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object('requestId','16800000-0000-4000-8000-000000000001','kind','owner_reader','ownerDevice','OWNER-READER','disclosureVersion',8))->'enrollment'->>'enrollmentId',
  (select r->'enrollment'->>'enrollmentId' from reader_enrollment),'old request replay remains bound to its original revoked enrollment');
select * from finish();
rollback;
