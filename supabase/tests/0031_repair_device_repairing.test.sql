begin;
create extension if not exists pgtap with schema extensions;
select plan(15);

select atum.register_execution_request_signing_key('test-authority-1','iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w');

insert into auth.users(id,email,created_at,updated_at) values
  ('31000000-0000-4000-8000-000000000001','repair-owner@example.test',now(),now());

select set_config('test.initial_pairing',atum.issue_device_pairing(
  '31000000-0000-4000-8000-000000000001','Repair MacBook',decode(repeat('11',32),'hex'))::text,true);
select set_config('test.initial_grant',atum.exchange_device_pairing(
  decode(repeat('11',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('33',32),'hex'),
  'Repair MacBook','0.1.0','MacBookAir','15.6',decode(repeat('01',32),'hex'),array['31000000-0000-4000-8000-000000000001'::uuid])::text,true);
select set_config('test.installation',current_setting('test.initial_grant')::jsonb->>'installation_id',true);
select is(atum.record_device_heartbeat(
  decode(repeat('33',32),'hex'),'boot-before-revoke','online','0.1.0',now(),null,
  array['31000000-0000-4000-8000-000000000001'::uuid])->>'credential_state','active',
  'initial credential works before revocation');
select is(atum.revoke_device_installation(
  '31000000-0000-4000-8000-000000000001',current_setting('test.installation')::uuid,'repair test')->>'state','revoked',
  'owner revokes the installation');
select throws_ok(
  $$select atum.record_device_heartbeat(decode(repeat('33',32),'hex'),'boot-revoked','online','0.1.0',now(),null,array['31000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','revoked credential stops working immediately');

select set_config('test.repair_pairing',atum.issue_device_pairing(
  '31000000-0000-4000-8000-000000000001','Repair MacBook',decode(repeat('44',32),'hex'))::text,true);
select set_config('test.repair_grant',atum.exchange_device_pairing(
  decode(repeat('44',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Repair MacBook','0.1.1','MacBookAir','15.6',decode(repeat('01',32),'hex'),array['31000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(current_setting('test.repair_grant')::jsonb->>'installation_id',current_setting('test.installation'),
  'fresh pairing reuses the stable installation instead of duplicating it');
select is((select state from atum.device_installations where id=current_setting('test.installation')::uuid),'paired',
  'fresh pairing reactivates the installation');
select ok((select revoked_at is null and unpaired_at is null from atum.device_installations where id=current_setting('test.installation')::uuid),
  'reactivation clears terminal timestamps');
select is((select pairing_id::text from atum.device_installations where id=current_setting('test.installation')::uuid),
  current_setting('test.repair_pairing')::jsonb->>'pairing_id','installation records the fresh pairing authority');
select is((select state from atum.device_credentials where credential_digest=decode(repeat('33',32),'hex')),'revoked',
  'old credential remains revoked after re-pairing');
select is((select state from atum.device_credentials where credential_digest=decode(repeat('55',32),'hex')),'active',
  'fresh pairing creates one new active credential');
select is((select count(*)::integer from atum.device_credentials where installation_id=current_setting('test.installation')::uuid and state='active'),1,
  're-paired installation has exactly one active credential');
select throws_ok(
  $$select atum.record_device_heartbeat(decode(repeat('33',32),'hex'),'boot-old','online','0.1.1',now(),null,array['31000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','old credential remains unusable after re-pairing');
select is(atum.record_device_heartbeat(
  decode(repeat('55',32),'hex'),'boot-after-repair','online','0.1.1',now(),null,
  array['31000000-0000-4000-8000-000000000001'::uuid])->>'credential_state','active',
  'fresh credential can restore online presence');
select is((select state from atum.device_installations where id=current_setting('test.installation')::uuid),'online',
  'fresh heartbeat projects the re-paired installation online');
select is((select details->>'reactivated_from' from atum.device_audit_events
  where pairing_id=(current_setting('test.repair_pairing')::jsonb->>'pairing_id')::uuid and event_type='pairing_exchanged'),'revoked',
  'audit evidence records the revoked-to-paired transition');
select throws_ok(
  $$select atum.exchange_device_pairing(decode(repeat('44',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('66',32),'hex'),'Replay','0.1.1','','',decode(repeat('01',32),'hex'),array['31000000-0000-4000-8000-000000000001'::uuid])$$,
  '23505','pairing_consumed','fresh pairing code is still single-use');

select * from finish();
rollback;
