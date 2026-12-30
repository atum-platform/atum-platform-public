begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();
\ir ../../scripts/cloud-file-test-fixture.sql

update atum_private.cloud_controllers set capacity=4 where id='16100000-0000-4000-8000-000000000001';
insert into atum_private.cloud_disclosures(kind,version,active) values('owner_reader',212,true);

-- Cloud agent: no Mac hand-off and no cross-signing, yet it becomes ready.
select set_config('f.plain_request','21200000-0000-4000-8000-000000000001',true);
create temporary table plain_agent_request as select atum.matrix_agent_create_begin(
  current_setting('f.owner')::uuid,current_setting('f.plain_request')::uuid,'Plain Agent') r;
create temporary table plain_agent as select atum.matrix_agent_create_finish(
  current_setting('f.owner')::uuid,current_setting('f.plain_request')::uuid,
  'https://authority.test/','plain-agent','@'||(r->>'username')||':authority.test') r
  from plain_agent_request;
create temporary table plain_enrollment as select atum.cloud_enrollment_create(
  current_setting('f.owner')::uuid,jsonb_build_object('requestId','21200000-0000-4000-8000-000000000002',
    'kind','cloud','agentPrincipal',(select r->'agent'->>'principal' from plain_agent),'ownerDevice','OWNER','disclosureVersion',1)) r;
select set_config('f.plain_executor',(select r->'enrollment'->>'executorId' from plain_enrollment),true);

select throws_ok($$select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.plain_executor')::uuid,'{"report":"trusted","crossSigned":false,"backupReadable":false}')$$,
  'P0001','matrix_denied','a cloud agent cannot be trusted before its first Matrix session exists');

create temporary table plain_session as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('f.plain_executor')::uuid,repeat('c',64),'create') r;
select ok(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',
  current_setting('f.plain_executor')::uuid,repeat('c',64),(select (r->>'operationId')::uuid from plain_session),
  'PlainAgentSession',clock_timestamp()+interval '30 minutes'),'the cloud agent session finishes');
select is((select state from atum_private.cloud_enrollments where executor=current_setting('f.plain_executor')::uuid),
  'awaiting_trust','the cloud session step itself is unchanged');

select throws_ok($$select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.plain_executor')::uuid,'{"report":"trusted","crossSigned":"false","backupReadable":false}')$$,
  'P0001','matrix_invalid','a non-boolean trust fact is still malformed');
select throws_ok($$select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.plain_executor')::uuid,'{"report":"trusted","crossSigned":false,"backupReadable":false,"extra":1}')$$,
  'P0001','matrix_invalid','an extra trust field is still malformed');

select is(atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.plain_executor')::uuid,'{"report":"trusted","crossSigned":false,"backupReadable":false}') ->> 'trust',
  'trusted','a cloud agent with no hand-off and no keys reports trusted');
select is((select state||'/'||trust from atum_private.cloud_enrollments where executor=current_setting('f.plain_executor')::uuid),
  'active/trusted','the plain cloud agent is active and trusted');
select is((select handoff_until from atum_private.cloud_enrollments where executor=current_setting('f.plain_executor')::uuid),
  null,'no Mac hand-off window was ever opened');
-- Since 0214 the cloud holds a lease only for an agent that answers in the cloud, so the plain
-- agent switches to cloud mode first (its enrollment is active and trusted by now).
select is(atum.matrix_agent_set_answering_mode(current_setting('f.owner')::uuid,
  (select (r->'agent'->>'principal')::uuid from plain_agent),'cloud','local')->>'mode','cloud',
  'the plain cloud agent switches to cloud answering once trusted');
create temporary table plain_lease as select atum.cloud_controller_lease(
  '16100000-0000-4000-8000-000000000001',jsonb_build_object(
    'operation','acquire','executorId',current_setting('f.plain_executor'),'protocol',3,
    'readiness',jsonb_build_object('runtimeRevision','64d4840438','capabilities','["browser","files","models","shell"]'::jsonb,
      'definitionRevision',7,'agentConversation',true))) r;
select is((select r->>'held' from plain_lease),'true','the plain cloud agent passes the lease gate with no Mac');
select is((select state||'/'||trust from atum_private.cloud_enrollments where executor=current_setting('f.executor')::uuid),
  'active/trusted','an agent trusted the old way (hand-off and true facts) keeps working');

-- Owner reader: the first session makes it active; trust only adds keys.
create temporary table reader_enrollment as select atum.cloud_owner_reader_enrollment_create(
  current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object(
    'requestId','21200000-0000-4000-8000-000000000003','kind','owner_reader',
    'ownerDevice','OWNER-READER','disclosureVersion',212)) r;
select set_config('f.reader',(select r->'enrollment'->>'executorId' from reader_enrollment),true);
create temporary table reader_session as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),'create') r;
select ok(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,repeat('c',64),(select (r->>'operationId')::uuid from reader_session),
  'Reader212',clock_timestamp()+interval '30 minutes'),'the reader session finishes');
select is((select state||'/'||trust from atum_private.cloud_enrollments where executor=current_setting('f.reader')::uuid),
  'active/pending','the first reader session goes straight to active without inventing trust');
select is(atum.cloud_owner_reader_authorization('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,repeat('c',64))->>'readAllowed','true','an active reader may read without trust');
select set_config('f.reader_device',(select owner_device from atum_private.cloud_enrollments
  where executor=current_setting('f.reader')::uuid),true);
select throws_ok($$select atum.cloud_enrollment_handoff(current_setting('f.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from reader_enrollment),'OTHER-MAC')$$,
  'P0001','matrix_denied','an active reader gets no hand-off, so another Mac cannot rebind and restart it');
select is((select owner_device from atum_private.cloud_enrollments where executor=current_setting('f.reader')::uuid),
  current_setting('f.reader_device'),'the refused hand-off leaves the reader bound to its Mac');
select throws_ok($$select atum.cloud_enrollment_handoff(current_setting('f.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from plain_enrollment),'OWNER')$$,
  'P0001','matrix_denied','an active cloud agent needs no hand-off');

create temporary table reader_rotate as select atum.cloud_controller_session_begin(
  '16100000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),'rotate') r;
select is((select r->>'action' from reader_rotate),'rotate','an active untrusted reader can still rotate its session');
select ok(atum.cloud_controller_session_finish('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,repeat('c',64),(select (r->>'operationId')::uuid from reader_rotate),
  'Reader212',clock_timestamp()+interval '30 minutes'),'the reader rotation finishes');
select is((select state||'/'||trust from atum_private.cloud_enrollments where executor=current_setting('f.reader')::uuid),
  'active/pending','rotation keeps the reader active and untrusted');

select throws_ok($$select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,'{"report":"trusted","crossSigned":false,"backupReadable":false}')$$,
  'P0001','matrix_invalid','a reader trusted report still needs real cross-signing and a readable backup');
select throws_ok($$select atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,'{"report":"trusted","crossSigned":true,"backupReadable":false}')$$,
  'P0001','matrix_invalid','a reader trusted report needs both facts');

select is(atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,'{"report":"recovery_needed","crossSigned":false,"backupReadable":false}') ->> 'state',
  'awaiting_trust','a recovery report still parks the reader');
select is(atum.cloud_owner_reader_authorization('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,repeat('c',64))->>'readAllowed','false','a reader that needs recovery may not read');
select is(atum.cloud_enrollment_handoff(current_setting('f.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from reader_enrollment),'OWNER-READER')->'enrollment'->>'state',
  'awaiting_trust','a reader that needs recovery can still open the Mac comparison');

select is(atum.cloud_enrollment_trust('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,'{"report":"trusted","crossSigned":true,"backupReadable":true}') ->> 'trust',
  'trusted','real trust evidence still promotes the reader');
select throws_ok($$select atum.cloud_enrollment_handoff(current_setting('f.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from reader_enrollment),'OWNER-READER')$$,
  'P0001','matrix_denied','a trusted reader needs no further comparison');
select is(atum.cloud_owner_reader_authorization('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,repeat('c',64))->>'readAllowed','true','a trusted active reader may read');

select atum.cloud_enrollment_revoke(current_setting('f.owner')::uuid,
  (select (r->'enrollment'->>'enrollmentId')::uuid from reader_enrollment));
select throws_ok($$select atum.cloud_owner_reader_authorization('16100000-0000-4000-8000-000000000001',
  current_setting('f.reader')::uuid,repeat('c',64))$$,'P0001','matrix_denied','a revoked reader is refused');

select ok(not has_function_privilege('authenticated','atum.cloud_enrollment_trust(uuid,uuid,jsonb)','EXECUTE'),
  'browsers still cannot report trust');
select ok(has_function_privilege('service_role','atum.cloud_enrollment_trust(uuid,uuid,jsonb)','EXECUTE'),
  'the server keeps its trust grant');

select * from finish();
rollback;
