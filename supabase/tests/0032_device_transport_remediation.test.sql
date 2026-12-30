begin;
create extension if not exists pgtap with schema extensions;
select plan(29);

select atum.register_execution_request_signing_key('test-authority-1','iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w');

select has_column('atum','device_installations','capabilities',
  'device installations expose the server-owned capabilities column');
select is((select is_nullable from information_schema.columns
  where table_schema='atum' and table_name='device_installations' and column_name='capabilities'),'NO',
  'device installation capabilities are non-null');
select is((select column_default from information_schema.columns
  where table_schema='atum' and table_name='device_installations' and column_name='capabilities'),'ARRAY[]::text[]',
  'device installation capabilities default to the empty server-owned set');
select ok(exists(select 1 from pg_constraint
  where conrelid='atum.device_installations'::regclass
    and conname='device_installations_capabilities_check'
    and convalidated
    and pg_get_constraintdef(oid)='CHECK ((cardinality(capabilities) <= 256))'),
  'device installation capabilities retain the validated 256-entry bound');

select has_table('atum','device_pairing_exchange_attempts','pairing attempt budgets are separate durable server state');
select ok(has_function_privilege('service_role','atum.rotate_device_credential(bytea,bytea,bytea,text,uuid[])','EXECUTE'),
  'service route may rotate through the credential RPC');
select ok(not has_table_privilege('service_role','atum.device_pairings','UPDATE'),
  'runtime cannot bypass pairing attempt accounting');

insert into auth.users(id,email,created_at,updated_at) values
  ('32000000-0000-4000-8000-000000000001','remediation-owner@example.test',now(),now()),
  ('32000000-0000-4000-8000-000000000002','remediation-other@example.test',now(),now());
select set_config('test.owner_pairing',atum.issue_device_pairing(
  '32000000-0000-4000-8000-000000000001','Owner Mac',decode(repeat('11',32),'hex'))::text,true);
select set_config('test.other_pairing',atum.issue_device_pairing(
  '32000000-0000-4000-8000-000000000002','Other Mac',decode(repeat('22',32),'hex'))::text,true);

select is(atum.exchange_device_pairing(
  decode(repeat('99',32),'hex'),decode(repeat('33',32),'hex'),decode(repeat('44',32),'hex'),
  'Unknown','0.1.0','','',decode(repeat('90',32),'hex'),array[
    '32000000-0000-4000-8000-000000000001'::uuid,'32000000-0000-4000-8000-000000000002'::uuid]
)->>'error','pairing_not_found','unknown code returns a narrow sentinel so attempt state can commit');
select is((select count(*)::integer from atum.device_pairing_exchange_attempts),1,
  'one unknown miss consumes exactly one source-global bucket');
delete from atum.device_pairing_exchange_attempts;
select atum.exchange_device_pairing(decode(repeat('99',32),'hex'),decode(repeat('33',32),'hex'),decode(repeat('44',32),'hex'),'Unknown','0.1.0','','',decode(repeat('90',32),'hex'),array['32000000-0000-4000-8000-000000000001'::uuid]);
select atum.exchange_device_pairing(decode(repeat('98',32),'hex'),decode(repeat('33',32),'hex'),decode(repeat('44',32),'hex'),'Unknown','0.1.0','','',decode(repeat('90',32),'hex'),array['32000000-0000-4000-8000-000000000001'::uuid]);
select atum.exchange_device_pairing(decode(repeat('97',32),'hex'),decode(repeat('33',32),'hex'),decode(repeat('44',32),'hex'),'Unknown','0.1.0','','',decode(repeat('90',32),'hex'),array['32000000-0000-4000-8000-000000000001'::uuid]);
select atum.exchange_device_pairing(decode(repeat('96',32),'hex'),decode(repeat('33',32),'hex'),decode(repeat('44',32),'hex'),'Unknown','0.1.0','','',decode(repeat('90',32),'hex'),array['32000000-0000-4000-8000-000000000001'::uuid]);
select atum.exchange_device_pairing(decode(repeat('95',32),'hex'),decode(repeat('33',32),'hex'),decode(repeat('44',32),'hex'),'Unknown','0.1.0','','',decode(repeat('90',32),'hex'),array['32000000-0000-4000-8000-000000000001'::uuid]);
select is((select state from atum.device_pairings
  where id=(current_setting('test.owner_pairing')::jsonb->>'pairing_id')::uuid),'issued','five misses do not mutate the owner pairing row');
select is((select state from atum.device_pairings
  where id=(current_setting('test.other_pairing')::jsonb->>'pairing_id')::uuid),'issued','five misses do not mutate another owner pairing row');
select ok((atum.exchange_device_pairing(
  decode(repeat('11',32),'hex'),decode(repeat('31',32),'hex'),decode(repeat('41',32),'hex'),
  'Owner Mac','0.1.0','','',decode(repeat('91',32),'hex'),array['32000000-0000-4000-8000-000000000001'::uuid]
)->>'installation_id')::uuid is not null,'a different source can exchange the owner pairing after another source exhausts its budget');
select is(atum.exchange_device_pairing(
  decode(repeat('22',32),'hex'),decode(repeat('32',32),'hex'),decode(repeat('42',32),'hex'),
  'Other Mac','0.1.0','','',decode(repeat('90',32),'hex'),array['32000000-0000-4000-8000-000000000002'::uuid]
)->>'error','pairing_not_found','five misses exhaust one source budget regardless of configured owner count');

select set_config('test.rotation_pairing',atum.issue_device_pairing(
  '32000000-0000-4000-8000-000000000001','Owner Mac',decode(repeat('55',32),'hex'))::text,true);
select set_config('test.rotation_grant',atum.exchange_device_pairing(
  decode(repeat('55',32),'hex'),decode(repeat('66',32),'hex'),decode(repeat('77',32),'hex'),
  'Owner Mac','0.1.0','MacBook','15.6',decode(repeat('92',32),'hex'),array['32000000-0000-4000-8000-000000000001'::uuid])::text,true);
select ok((current_setting('test.rotation_grant')::jsonb->>'credential_expires_at')::timestamptz <=
  (select paired_at+interval '30 days' from atum.device_installations
    where id=(current_setting('test.rotation_grant')::jsonb->>'installation_id')::uuid),
  'pairing credentials cannot outlive the installation absolute lifetime');
select is(atum.rotate_device_credential(
  decode(repeat('77',32),'hex'),decode(repeat('aa',32),'hex'),decode(repeat('88',32),'hex'),'envelope-one',
  array['32000000-0000-4000-8000-000000000001'::uuid]
)->>'installation_id',current_setting('test.rotation_grant')::jsonb->>'installation_id','rotation preserves installation identity');
select is((select state from atum.device_credentials where credential_digest=decode(repeat('77',32),'hex')),'rotated',
  'current credential enters the five-minute grace state');
select is((select encode(pending_credential_digest,'hex') from atum.device_credentials
  where credential_digest=decode(repeat('77',32),'hex')),repeat('88',32),
  'random replacement digest is retained in server-side pending rotation state');
select is((select state from atum.device_credentials where credential_digest=decode(repeat('88',32),'hex')),'active',
  'rotation creates one active replacement credential');
select is((select count(*)::integer from atum.device_credentials
  where installation_id=(current_setting('test.rotation_grant')::jsonb->>'installation_id')::uuid and state='active'),1,
  'rotation leaves exactly one active credential');
select set_config('test.rotation_replay',atum.rotate_device_credential(
  decode(repeat('77',32),'hex'),decode(repeat('aa',32),'hex'),decode(repeat('99',32),'hex'),'envelope-two',
  array['32000000-0000-4000-8000-000000000001'::uuid]
  )::text,true);
select is((current_setting('test.rotation_replay')::jsonb->>'replayed')||
  (current_setting('test.rotation_replay')::jsonb->>'credential_envelope'),'trueenvelope-one',
  'same client key replays the server-held first replacement, ignoring a newly proposed secret');
select throws_ok(
  $$select atum.claim_device_execution(decode(repeat('77',32),'hex'),'rotated-cannot-claim',array[]::text[],'0.1.1',array['32000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','a rotated credential cannot claim new execution authority during grace');
select is(atum.record_device_heartbeat(
  decode(repeat('88',32),'hex'),'boot-after-rotation','online','0.1.1',now(),null,
  array['32000000-0000-4000-8000-000000000001'::uuid])->>'credential_state','active',
  'replacement credential authenticates immediately');
select ok(exists(select 1 from atum.device_audit_events
  where installation_id=(current_setting('test.rotation_grant')::jsonb->>'installation_id')::uuid and event_type='credential_rotated'),
  'credential rotation is audited');
update atum.device_installations set paired_at=now()-interval '31 days'
  where id=(current_setting('test.rotation_grant')::jsonb->>'installation_id')::uuid;
select throws_ok(
  $$select atum.record_device_heartbeat(decode(repeat('88',32),'hex'),'boot-expired','online','0.1.1',now(),null,array['32000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','credential authentication stops at the installation absolute lifetime');
update atum.device_installations set paired_at=now()-interval '1 day'
  where id=(current_setting('test.rotation_grant')::jsonb->>'installation_id')::uuid;
select is(atum.rotate_device_credential(
  decode(repeat('77',32),'hex'),decode(repeat('bb',32),'hex'),decode(repeat('99',32),'hex'),'attacker-envelope',
  array['32000000-0000-4000-8000-000000000001'::uuid]
)->>'error','credential_rotation_conflict','a different client key on the stolen predecessor emits a conflict signal');
select is((select state from atum.device_installations
  where id=(current_setting('test.rotation_grant')::jsonb->>'installation_id')::uuid),'revoked',
  'credential rotation conflict locks the device installation');
select ok((select bool_and(state='revoked') from atum.device_credentials
  where installation_id=(current_setting('test.rotation_grant')::jsonb->>'installation_id')::uuid),
  'credential rotation conflict revokes both predecessor and live successor');
select ok(exists(select 1 from atum.device_audit_events
  where installation_id=(current_setting('test.rotation_grant')::jsonb->>'installation_id')::uuid
    and event_type='revoked' and details->>'reason'='credential_rotation_conflict'),
  'credential rotation conflict is durably auditable');

delete from atum.device_pairing_exchange_attempts;
select set_config('test.cleanup_grant',atum.exchange_device_pairing(
  decode(repeat('22',32),'hex'),decode(repeat('32',32),'hex'),decode(repeat('42',32),'hex'),
  'Other Mac','0.1.0','','',decode(repeat('93',32),'hex'),array['32000000-0000-4000-8000-000000000002'::uuid])::text,true);
select atum.rotate_device_credential(
  decode(repeat('42',32),'hex'),decode(repeat('cc',32),'hex'),decode(repeat('43',32),'hex'),'cleanup-envelope',
  array['32000000-0000-4000-8000-000000000002'::uuid]);
update atum.device_credentials set rotated_at=now()-interval '5 minutes 1 second'
  where credential_digest=decode(repeat('42',32),'hex');
select atum.rotate_device_credential(
  decode(repeat('43',32),'hex'),decode(repeat('dd',32),'hex'),decode(repeat('44',32),'hex'),'next-envelope',
  array['32000000-0000-4000-8000-000000000002'::uuid]);
select ok((select pending_rotation_key_digest is null and pending_credential_digest is null and pending_credential_envelope is null
  from atum.device_credentials where credential_digest=decode(repeat('42',32),'hex')),
  'a later successful rotation clears the complete expired pending envelope for its installation');

select * from finish();
rollback;
