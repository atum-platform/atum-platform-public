begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

\ir ../../scripts/cloud-file-test-fixture.sql
insert into atum_private.cloud_disclosures(kind,version,active) values('owner_reader',211,true);

create temporary table reader_enrollment as select atum.cloud_owner_reader_enrollment_create(
  current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object(
    'requestId','21100000-0000-4000-8000-000000000002','kind','owner_reader',
    'ownerDevice','OWNER-READER','disclosureVersion',211)) r;
select set_config('f.reader',(select r->'enrollment'->>'executorId' from reader_enrollment),true);
create temporary table reader_session as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),'create') r;
select ok(atum.cloud_controller_session_finish(
  '16100000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),
  (select (r->>'operationId')::uuid from reader_session),'Reader211',clock_timestamp()+interval '30 minutes'),
  'reader session is active before bounded authorization');
select is(atum.cloud_enrollment_trust(
  '16100000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,
  '{"report":"trusted","crossSigned":true,"backupReadable":true}') ->> 'state',
  'active','real trust evidence promotes the production reader shape');

create temporary table reader_authorization as select atum.cloud_owner_reader_authorization(
  '16100000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64)) r;
select is((select r->>'readAllowed' from reader_authorization),'true',
  'trusted active reader receives read authority');
select is((select r->>'executorId' from reader_authorization),current_setting('f.reader'),
  'authorization remains bound to the requested reader executor');
select is((select count(*)::integer from reader_authorization cross join lateral jsonb_object_keys(r)),4,
  'authorization exposes only the four bounded contract fields');
select ok((select (r->>'validUntil')::bigint from reader_authorization) >
  floor(extract(epoch from clock_timestamp())*1000)::bigint,
  'reader authorization is live when returned');
select ok((select (r->>'validUntil')::bigint from reader_authorization) <=
  floor(extract(epoch from clock_timestamp())*1000)::bigint + 4000,
  'reader authorization leaves at least one second of transport and clock-skew headroom');
-- The shell accepts at most Date.now()+5001. Model its clock 500 ms behind the
-- database: a four-second grant passes with margin; the former five-second grant fails.
select ok((select (r->>'validUntil')::bigint from reader_authorization) <=
  floor(extract(epoch from clock_timestamp()-interval '500 milliseconds')*1000)::bigint + 5001,
  'four-second grant survives a 500 ms database-ahead skew at the shell verifier');

select * from finish();
rollback;
