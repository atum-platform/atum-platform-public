begin;
create extension if not exists pgtap with schema extensions;
set local search_path=public,extensions;
select no_plan();

insert into atum.cloud_trial_offers(version,disclosure_version,enabled,model_alias,model_micro_protons,compute_seconds,concurrent_tasks)
  values(210,1,true,'default',3000,120,1);
insert into atum_private.cloud_disclosures(kind,version,active) values('owner_reader',1,true);
insert into atum_private.cloud_controllers(id,active,capacity) values('21000000-0000-4000-8000-000000000001',true,2);
insert into atum_private.cloud_controller_credentials(controller,digest)
  values('21000000-0000-4000-8000-000000000001',repeat('c',64));
select set_config('f.owner',atum.matrix_resolve_principal('https://authority.test/','reader-restart-owner')->>'principal',true);
select set_config('f.agent',atum.matrix_assign_agent(current_setting('f.owner')::uuid,
  'https://authority.test/','reader-restart-agent','@reader-restart-agent:authority.test')::text,true);
select atum.cloud_trial_decide(current_setting('f.owner')::uuid,gen_random_uuid(),'accept',210,1);

create temporary table pending_reader as select atum.cloud_owner_reader_enrollment_create(
  current_setting('f.owner')::uuid,'https://authority.test/',jsonb_build_object(
    'requestId','21000000-0000-4000-8000-000000000002','kind','owner_reader',
    'ownerDevice','OWNER-ONE','disclosureVersion',1)) r;
select set_config('f.reader',(select r->'enrollment'->>'executorId' from pending_reader),true);

create temporary table first_session as select atum.cloud_controller_session_begin(
  '21000000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),'create') r;
select ok(atum.cloud_controller_session_finish(
  '21000000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),
  (select (r->>'operationId')::uuid from first_session),'Reader210',clock_timestamp()+interval '30 minutes'),
  'first reader session finishes');
select is((select state from atum_private.cloud_enrollments where executor=current_setting('f.reader')::uuid),
  'active','first session makes the reader active without waiting for cross-signing (0212)');
select is((select trust from atum_private.cloud_enrollments where executor=current_setting('f.reader')::uuid),
  'pending','session creation does not invent trust');

select throws_ok($$select atum.cloud_controller_session_begin(
  '21000000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('d',64),'rotate')$$,
  'P0001','matrix_denied','pending rotation still requires the current controller credential');
create temporary table restarted_session as select atum.cloud_controller_session_begin(
  '21000000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),'rotate') r;
select is((select r->>'sessionId' from restarted_session),'Reader210',
  'controller restart can rotate the durable reader session while trust is pending');
select throws_ok($$select atum.cloud_controller_session_begin(
  '21000000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),'rotate')$$,
  'P0001','matrix_pending','a pending rotation cannot be begun twice');
select throws_ok($$select atum.cloud_controller_session_finish(
  '21000000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),
  (select (r->>'operationId')::uuid from restarted_session),'OtherReader',clock_timestamp()+interval '30 minutes')$$,
  'P0001','matrix_conflict','pending rotation cannot replace the durable session identifier');
select ok(atum.cloud_controller_session_finish(
  '21000000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,repeat('c',64),
  (select (r->>'operationId')::uuid from restarted_session),'Reader210',clock_timestamp()+interval '30 minutes'),
  'pending reader rotation finishes through the same session fence');
select is((select state from atum_private.cloud_enrollments where executor=current_setting('f.reader')::uuid),
  'active','rotation preserves the reader state');
select is((select trust from atum_private.cloud_enrollments where executor=current_setting('f.reader')::uuid),
  'pending','rotation never promotes trust');
select is((select state from atum.matrix_executors where id=current_setting('f.reader')::uuid),
  'active','the rotated Matrix executor is usable again');

select is(atum.cloud_enrollment_trust(
  '21000000-0000-4000-8000-000000000001',current_setting('f.reader')::uuid,
  '{"report":"trusted","crossSigned":true,"backupReadable":true}') ->> 'trust',
  'trusted','real trust evidence still owns the only promotion to trusted');
select * from finish();
rollback;
