begin;
create extension if not exists pgtap with schema extensions;
select plan(60);

-- Round-3 device rotation. Successor credentials stay random while a
-- short-lived, server-held pending record makes a lost rotation response
-- replayable; a conflicting rotation fails the whole device closed; a rotated
-- credential keeps in-flight authority but may not claim new work; and pairing
-- miss accounting is one source-global budget rather than one per owner.

select has_column('atum','device_credentials','pending_rotation_key_digest','the server holds the rotation idempotency key');
select has_column('atum','device_credentials','pending_credential_digest','the server holds the pending successor digest');
select has_column('atum','device_credentials','pending_credential_envelope','the server holds the sealed successor envelope');
select hasnt_column('atum','device_pairing_exchange_attempts','user_id','pairing miss accounting is no longer partitioned per owner');
select col_is_pk('atum','device_pairing_exchange_attempts',array['source_digest'],'one source is exactly one pairing miss budget');
select is((select array_agg(pronargs order by pronargs)::text from pg_proc
  where proname='rotate_device_credential' and pronamespace='atum'::regnamespace),
  '{5}','the two-digest rotation entry point is replaced, not overloaded');
select ok(has_function_privilege('service_role','atum.rotate_device_credential(bytea,bytea,bytea,text,uuid[])','EXECUTE'),
  'the runtime may rotate a device credential through the RPC');
select ok(not has_function_privilege('atum_execution_request_authority','atum.rotate_device_credential(bytea,bytea,bytea,text,uuid[])','EXECUTE'),
  'the execution request signing authority holds no device rotation power');
select ok(not has_function_privilege('service_role','atum.exchange_device_pairing_transport_internal(bytea,bytea,bytea,text,text,text,text,bytea,uuid[])','EXECUTE'),
  'the raw pairing transport stays private behind the signing wrapper');
select ok(not has_table_privilege('service_role','atum.device_pairing_exchange_attempts','SELECT'),
  'the pairing miss budget is server-only state');

insert into auth.users(id,email,created_at,updated_at) values
  ('34000000-0000-4000-8000-000000000001','rotation-owner@example.test',now(),now()),
  ('34000000-0000-4000-8000-000000000002','rotation-other@example.test',now(),now());
select atum.register_execution_request_signing_key('rotation-authority-1','iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w');

select set_config('test.pairing',atum.issue_device_pairing(
  '34000000-0000-4000-8000-000000000001','Rotation Mac',decode(repeat('11',32),'hex'))::text,true);
select set_config('test.grant',atum.exchange_device_pairing(
  decode(repeat('11',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('33',32),'hex'),
  'Rotation Mac','0.1.0','MacBookPro','15.6',decode(repeat('01',32),'hex'),
  array['34000000-0000-4000-8000-000000000001'::uuid])::text,true);
select set_config('test.installation',(current_setting('test.grant')::jsonb->>'installation_id'),true);

select throws_ok(format(
  'update atum.device_credentials set pending_credential_envelope=%L where installation_id=%L::uuid',
  'half-written',current_setting('test.installation')),
  '23514',null,'a half-written pending rotation record cannot exist');

-- Rotation input fences. Every one of these must fail before any state moves.
select throws_ok(
  $$select atum.rotate_device_credential(decode(repeat('33',32),'hex'),decode(repeat('aa',32),'hex'),
    decode(repeat('33',32),'hex'),'sealed-successor-v2',array['34000000-0000-4000-8000-000000000001'::uuid])$$,
  '22023','invalid_credential_rotation','a rotation onto the presented digest is rejected');
select throws_ok(
  $$select atum.rotate_device_credential(decode(repeat('33',32),'hex'),decode(repeat('aa',32),'hex'),
    decode(repeat('44',32),'hex'),null,array['34000000-0000-4000-8000-000000000001'::uuid])$$,
  '22023','invalid_credential_rotation','a rotation without a sealed successor envelope is rejected');
select throws_ok(
  $$select atum.rotate_device_credential(decode(repeat('33',32),'hex'),decode(repeat('aa',32),'hex'),
    decode(repeat('44',32),'hex'),repeat('x',1025),array['34000000-0000-4000-8000-000000000001'::uuid])$$,
  '22023','invalid_credential_rotation','an unbounded successor envelope is rejected');
select throws_ok(
  $$select atum.rotate_device_credential(decode(repeat('33',32),'hex'),decode(repeat('aa',16),'hex'),
    decode(repeat('44',32),'hex'),'sealed-successor-v2',array['34000000-0000-4000-8000-000000000001'::uuid])$$,
  '22023','invalid_credential_rotation','a short idempotency key is rejected');
select throws_ok(
  $$select atum.rotate_device_credential(decode(repeat('99',32),'hex'),decode(repeat('aa',32),'hex'),
    decode(repeat('44',32),'hex'),'sealed-successor-v2',array['34000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','an unknown credential fails closed');
select throws_ok(
  $$select atum.rotate_device_credential(decode(repeat('33',32),'hex'),decode(repeat('aa',32),'hex'),
    decode(repeat('44',32),'hex'),'sealed-successor-v2',array['34000000-0000-4000-8000-000000000002'::uuid])$$,
  '28000','device_unauthorized','another owner may not rotate this device credential');
select is((select count(*)::integer from atum.device_credentials where installation_id=current_setting('test.installation')::uuid),
  1,'no rejected rotation minted a successor credential');

-- Happy path.
select set_config('test.rotation',atum.rotate_device_credential(
  decode(repeat('33',32),'hex'),decode(repeat('aa',32),'hex'),decode(repeat('44',32),'hex'),
  'sealed-successor-v2',array['34000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(current_setting('test.rotation')::jsonb->>'replayed','false','a first rotation is not a replay');
select is(current_setting('test.rotation')::jsonb->>'installation_id',current_setting('test.installation'),
  'rotation stays bound to the presenting installation');
select is(current_setting('test.rotation')::jsonb->>'credential_envelope','sealed-successor-v2',
  'rotation returns the sealed successor envelope the caller supplied');
select is(current_setting('test.rotation')::jsonb->>'pending_credential_digest','\x'||repeat('44',32),
  'rotation returns the pending successor digest it recorded');
select ok((current_setting('test.rotation')::jsonb->>'rotated_grace_expires_at')::timestamptz>now(),
  'the rotated predecessor is given a bounded grace window');
select is((select state from atum.device_credentials where credential_digest=decode(repeat('33',32),'hex')),
  'rotated','the presented credential is demoted to rotated');
select ok((select rotated_at is not null from atum.device_credentials where credential_digest=decode(repeat('33',32),'hex')),
  'the demotion timestamp anchors the grace window');
select is((select pending_rotation_key_digest from atum.device_credentials where credential_digest=decode(repeat('33',32),'hex')),
  decode(repeat('aa',32),'hex'),'the idempotency key is held server side, not by the device');
select is((select pending_credential_envelope from atum.device_credentials where credential_digest=decode(repeat('33',32),'hex')),
  'sealed-successor-v2','the sealed envelope is retained so a lost response is recoverable');
select is((select state from atum.device_credentials where credential_digest=decode(repeat('44',32),'hex')),
  'active','the successor credential becomes the active credential');
select is((select count(*)::integer from atum.device_credentials
  where installation_id=current_setting('test.installation')::uuid and state='active'),
  1,'exactly one credential is active after rotation');
select is((select count(*)::integer from atum.device_credentials where installation_id=current_setting('test.installation')::uuid),
  2,'rotation mints exactly one successor');
select is((select count(*)::integer from atum.device_audit_events
  where installation_id=current_setting('test.installation')::uuid and event_type='credential_rotated'),
  1,'rotation leaves exactly one audit event');

-- A rotated credential retains in-flight authority only.
select is(atum.record_device_heartbeat(decode(repeat('33',32),'hex'),'boot-rotation','online','0.1.0',now(),null,
  array['34000000-0000-4000-8000-000000000001'::uuid])->>'credential_state','rotate',
  'a rotated credential still heartbeats and is told to finish rotating');
select is(atum.record_device_heartbeat(decode(repeat('44',32),'hex'),'boot-rotation','online','0.1.0',now(),null,
  array['34000000-0000-4000-8000-000000000001'::uuid])->>'credential_state','active',
  'the successor credential reports a settled rotation');
select throws_ok(
  $$select atum.claim_device_execution(decode(repeat('33',32),'hex'),'boot-rotation',array[]::text[],'0.1.0',
    array['34000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','a rotated credential may not claim new work');

-- Replay of a lost rotation response.
select set_config('test.replay',atum.rotate_device_credential(
  decode(repeat('33',32),'hex'),decode(repeat('aa',32),'hex'),decode(repeat('44',32),'hex'),
  'sealed-successor-v2',array['34000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(current_setting('test.replay')::jsonb->>'replayed','true','the same idempotency key replays instead of rotating again');
select is(current_setting('test.replay')::jsonb->>'credential_envelope','sealed-successor-v2',
  'the replay serves the server-held envelope so the device can recover its successor');
select is(current_setting('test.replay')::jsonb->>'installation_id',current_setting('test.installation'),
  'the replay resolves the same installation');
select is((select count(*)::integer from atum.device_credentials where installation_id=current_setting('test.installation')::uuid),
  2,'a replay mints no further credential');
select is((select count(*)::integer from atum.device_audit_events
  where installation_id=current_setting('test.installation')::uuid and event_type='credential_rotated'),
  1,'a replay writes no second rotation audit event');

-- A conflicting rotation is treated as credential compromise.
select is(atum.rotate_device_credential(decode(repeat('33',32),'hex'),decode(repeat('bb',32),'hex'),
  decode(repeat('99',32),'hex'),'contending-successor',array['34000000-0000-4000-8000-000000000001'::uuid])->>'error',
  'credential_rotation_conflict','a second idempotency key on a rotated credential is a conflict, not an error the device can retry');
select is((select state from atum.device_installations where id=current_setting('test.installation')::uuid),
  'revoked','a rotation conflict revokes the whole installation');
select is((select count(*)::integer from atum.device_credentials
  where installation_id=current_setting('test.installation')::uuid and state='revoked'),
  2,'a rotation conflict revokes both the predecessor and the successor');
select is((select count(*)::integer from atum.device_credentials
  where installation_id=current_setting('test.installation')::uuid and state='active'),
  0,'no credential survives a rotation conflict');
select is((select count(*)::integer from atum.device_presence where installation_id=current_setting('test.installation')::uuid),
  0,'a rotation conflict drops device presence');
select is((select details->>'reason' from atum.device_audit_events
  where installation_id=current_setting('test.installation')::uuid and event_type='revoked'),
  'credential_rotation_conflict','the revocation records why the device was cut off');
select is((select count(*)::integer from atum.device_credentials where credential_digest=decode(repeat('99',32),'hex')),
  0,'the contending successor is never minted');
select throws_ok(
  $$select atum.record_device_heartbeat(decode(repeat('44',32),'hex'),'boot-rotation','online','0.1.0',now(),null,
    array['34000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','the revoked device cannot heartbeat afterwards');

-- Source-global pairing miss accounting.
select is(atum.exchange_device_pairing(
  decode(repeat('ee',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Miss Probe','0.1.0','','',decode(repeat('02',32),'hex'),
  array['34000000-0000-4000-8000-000000000001'::uuid])->>'error','pairing_not_found',
  'an unknown pairing code is refused without leaking that the code was wrong');
select is((select failed_attempts from atum.device_pairing_exchange_attempts where source_digest=decode(repeat('02',32),'hex')),
  1,'the first miss opens one budget row keyed by source alone');

select atum.exchange_device_pairing(decode(repeat('ee',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Miss Probe','0.1.0','','',decode(repeat('02',32),'hex'),array['34000000-0000-4000-8000-000000000001'::uuid]);
select atum.exchange_device_pairing(decode(repeat('ee',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Miss Probe','0.1.0','','',decode(repeat('02',32),'hex'),array['34000000-0000-4000-8000-000000000001'::uuid]);
select atum.exchange_device_pairing(decode(repeat('ee',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Miss Probe','0.1.0','','',decode(repeat('02',32),'hex'),array['34000000-0000-4000-8000-000000000001'::uuid]);
select atum.exchange_device_pairing(decode(repeat('ee',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Miss Probe','0.1.0','','',decode(repeat('02',32),'hex'),array['34000000-0000-4000-8000-000000000001'::uuid]);
select is((select failed_attempts from atum.device_pairing_exchange_attempts where source_digest=decode(repeat('02',32),'hex')),
  5,'consecutive misses inside the window accumulate to the budget ceiling');
select atum.exchange_device_pairing(decode(repeat('ee',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Miss Probe','0.1.0','','',decode(repeat('02',32),'hex'),array['34000000-0000-4000-8000-000000000001'::uuid]);
select is((select failed_attempts from atum.device_pairing_exchange_attempts where source_digest=decode(repeat('02',32),'hex')),
  5,'a further miss saturates rather than violating the budget bound');
select is((select count(*)::integer from atum.device_pairing_exchange_attempts),
  1,'all misses share one source budget row rather than one row per owner');

select set_config('test.pairing_a2',atum.issue_device_pairing(
  '34000000-0000-4000-8000-000000000001','Rotation Mac Two',decode(repeat('cc',32),'hex'))::text,true);
select set_config('test.pairing_b',atum.issue_device_pairing(
  '34000000-0000-4000-8000-000000000002','Other Owner Mac',decode(repeat('dd',32),'hex'))::text,true);
select is(atum.exchange_device_pairing(
  decode(repeat('cc',32),'hex'),decode(repeat('88',32),'hex'),decode(repeat('77',32),'hex'),
  'Rotation Mac Two','0.1.0','','',decode(repeat('02',32),'hex'),
  array['34000000-0000-4000-8000-000000000001'::uuid])->>'error','pairing_not_found',
  'an exhausted source is refused even when it finally presents a valid code');
select is((select state from atum.device_pairings where id=(current_setting('test.pairing_a2')::jsonb->>'pairing_id')::uuid),
  'issued','the refused pairing code is not burned by the lockout');
select is(atum.exchange_device_pairing(
  decode(repeat('dd',32),'hex'),decode(repeat('b2',32),'hex'),decode(repeat('66',32),'hex'),
  'Other Owner Mac','0.1.0','','',decode(repeat('02',32),'hex'),
  array['34000000-0000-4000-8000-000000000002'::uuid])->>'error','pairing_not_found',
  'the budget is source-global: one owner''s misses lock the source for every owner');
select ok((atum.exchange_device_pairing(
  decode(repeat('dd',32),'hex'),decode(repeat('b2',32),'hex'),decode(repeat('66',32),'hex'),
  'Other Owner Mac','0.1.0','','',decode(repeat('03',32),'hex'),
  array['34000000-0000-4000-8000-000000000002'::uuid])->>'installation_id') is not null,
  'a different source carries its own untouched budget');

update atum.device_pairing_exchange_attempts set window_started_at=now()-interval '61 seconds'
  where source_digest=decode(repeat('02',32),'hex');
select is(atum.exchange_device_pairing(
  decode(repeat('ee',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Miss Probe','0.1.0','','',decode(repeat('02',32),'hex'),
  array['34000000-0000-4000-8000-000000000001'::uuid])->>'error','pairing_not_found',
  'a miss after the window lapses is still refused');
select is((select failed_attempts from atum.device_pairing_exchange_attempts where source_digest=decode(repeat('02',32),'hex')),
  1,'a lapsed window restarts the budget at one instead of staying saturated');
select ok((atum.exchange_device_pairing(
  decode(repeat('cc',32),'hex'),decode(repeat('88',32),'hex'),decode(repeat('77',32),'hex'),
  'Rotation Mac Two','0.1.0','','',decode(repeat('02',32),'hex'),
  array['34000000-0000-4000-8000-000000000001'::uuid])->>'installation_id') is not null,
  'the source recovers and may pair again once its window lapses');
select is((select state from atum.device_pairings where id=(current_setting('test.pairing_a2')::jsonb->>'pairing_id')::uuid),
  'exchanged','the recovered pairing is consumed exactly once');

select * from finish();
rollback;
