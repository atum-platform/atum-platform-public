begin;
create extension if not exists pgtap with schema extensions;
select plan(27);

select has_table('atum','execution_request_signing_keys','public signing-key registry exists outside claim rows');
select has_column('atum','action_executions','execution_request_signature','detached signatures are durable authority state');
select has_column('atum','action_executions','execution_request_canonical','the exact authority-signed bytes are durable state');
select has_column('atum','device_installations','execution_request_signing_key_id','pairing pins one signing key id');
select has_column('atum','device_installations','capabilities','device claim capabilities are server-owned installation state');
select ok(not has_function_privilege('service_role','atum.store_execution_request_signature(uuid,text,text,text)','EXECUTE')
  and not has_function_privilege('service_role','atum.get_next_execution_request_for_signing(text)','EXECUTE'),
  'claim-serving service role cannot request, mint, or store signatures');
select ok(has_function_privilege('atum_execution_request_authority','atum.store_execution_request_signature(uuid,text,text,text)','EXECUTE'),
  'separate execution authority alone may store signatures');
select atum.register_execution_request_signing_key('authority-2026-08','iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w');
insert into auth.users(id,email,created_at,updated_at) values
  ('33000000-0000-4000-8000-000000000001','signing-owner@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('33000000-0000-4000-8000-000000000001');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('33000000-0000-4000-8000-000000000001');
insert into atum.apps(id,slug,display_name,verification_tier)
  values('33000000-0000-4000-8000-000000000010','signing-probe','Signing Probe','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
  values('33000000-0000-4000-8000-000000000011','33000000-0000-4000-8000-000000000010','0.7.2','internal',0,repeat('4',64),'approved','passed',repeat('5',64));
insert into atum.app_version_action_capabilities(app_version_id,app_id,action_kind,action_domain,executor_kind,policy_expires_at)
  values('33000000-0000-4000-8000-000000000011','33000000-0000-4000-8000-000000000010','machine.repository.test','machine','device',now()+interval '1 day');
update atum.apps set active_version_id='33000000-0000-4000-8000-000000000011',status='active',disabled_reason=null
  where id='33000000-0000-4000-8000-000000000010';
insert into atum.apps(id,slug,display_name,verification_tier)
  values('33000000-0000-4000-8000-000000000012','uninstalled-probe','Uninstalled Probe','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
  values('33000000-0000-4000-8000-000000000013','33000000-0000-4000-8000-000000000012','0.7.2','internal',0,repeat('6',64),'approved','passed',repeat('7',64));
insert into atum.app_version_action_capabilities(app_version_id,app_id,action_kind,action_domain,executor_kind,policy_expires_at)
  values('33000000-0000-4000-8000-000000000013','33000000-0000-4000-8000-000000000012','machine.uninstalled.test','machine','device',now()+interval '1 day');
update atum.apps set active_version_id='33000000-0000-4000-8000-000000000013',status='active',disabled_reason=null
  where id='33000000-0000-4000-8000-000000000012';
select set_config('test.signing_conversation',atum.ensure_specialist_conversation(
  '33000000-0000-4000-8000-000000000001','signing-probe','Signing Probe')::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '33000000-0000-4000-8000-000000000020',current_setting('test.signing_conversation')::uuid,
  'user','33000000-0000-4000-8000-000000000001','Run the signed device action');
select set_config('test.signing_job',(select id::text from atum.claim_specialist_turn_job(
  '33000000-0000-4000-8000-000000000020','signing-probe',300)),true);
select set_config('test.signing_job_lease',(select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.signing_job')::uuid),true);
select atum.persist_specialist_turn_reply(current_setting('test.signing_job')::uuid,current_setting('test.signing_job_lease')::uuid,
  '33000000-0000-4000-8000-000000000021','Approve the signed action.',null,'[]'::jsonb);
select set_config('test.signing_proposal',(atum.create_action_proposal(
  current_setting('test.signing_job')::uuid,
  jsonb_build_object('action_id','signed-action-1','kind','machine.repository.test','summary','Run signed tests',
    'details','[]'::jsonb,'params',jsonb_build_object('message','Tiếng Việt','suite','all'),
    'risk',jsonb_build_object('domain','machine','reversible',true,'cancellable',true),
    'expires_at',now()+interval '15 minutes'),repeat('b',64),'vi-VN','[]'::jsonb,'[]'::jsonb
)->>'proposal_id'),true);
select atum.decide_action_proposal('33000000-0000-4000-8000-000000000001',current_setting('test.signing_proposal')::uuid,'approve');
select set_config('test.signing_execution',(select id::text from atum.action_executions where proposal_id=current_setting('test.signing_proposal')::uuid),true);
select set_config('test.signing_canonical',(select execution_request::text
  from atum.action_executions where id=current_setting('test.signing_execution')::uuid),true);

select set_config('test.signing_pairing',atum.issue_device_pairing(
  '33000000-0000-4000-8000-000000000001','Signing Mac',decode(repeat('11',32),'hex'))::text,true);
select set_config('test.signing_grant',atum.exchange_device_pairing(
  decode(repeat('11',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('33',32),'hex'),
  'Signing Mac','0.1.0','MacBook','15.6',decode(repeat('01',32),'hex'),array['33000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(current_setting('test.signing_grant')::jsonb->>'execution_request_signing_public_key',
  'iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w','pairing returns the canonical raw Ed25519 public key');
select is(current_setting('test.signing_grant')::jsonb->>'execution_request_signing_key_id','authority-2026-08',
  'pairing returns the pinned printable key id');

select is(atum.claim_device_execution(
  decode(repeat('33',32),'hex'),'boot-unsigned',array['client.lie'],'0.1.0',array['33000000-0000-4000-8000-000000000001'::uuid]
)->>'result','none','an unsigned queue head is skipped without turning a normal poll into a server error');
select throws_ok(format(
  'select atum.store_execution_request_signature(%L::uuid,%L,%L,%L)',current_setting('test.signing_execution'),'unknown-key',current_setting('test.signing_canonical'),repeat('A',86)),
  '22023','unknown_execution_request_key','wrong or unknown signing key ids are rejected');
select throws_ok(format(
  'select atum.store_execution_request_signature(%L::uuid,%L,%L,%L)',current_setting('test.signing_execution'),'authority-2026-08',replace(current_setting('test.signing_canonical'),'signed-action-1','mutated-action'),repeat('A',86)),
  '22023','execution_request_mismatch','a mutated execution request cannot receive a signature');
select throws_ok(format(
  'select atum.store_execution_request_signature(%L::uuid,%L,%L,%L)',current_setting('test.signing_execution'),'authority-2026-08',current_setting('test.signing_canonical'),repeat('A',86)||'='),
  '22023','invalid_execution_request_signature','padded non-canonical base64url is rejected');

insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '33000000-0000-4000-8000-000000000022',current_setting('test.signing_conversation')::uuid,
  'user','33000000-0000-4000-8000-000000000001','Run a later signed device action');
select set_config('test.later_job',(select id::text from atum.claim_specialist_turn_job(
  '33000000-0000-4000-8000-000000000022','signing-probe',300)),true);
select set_config('test.later_job_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.later_job')::uuid),true);
select atum.persist_specialist_turn_reply(current_setting('test.later_job')::uuid,current_setting('test.later_job_lease')::uuid,
  '33000000-0000-4000-8000-000000000023','Approve the later signed action.',null,'[]'::jsonb);
select set_config('test.later_proposal',(atum.create_action_proposal(
  current_setting('test.later_job')::uuid,
  jsonb_build_object('action_id','signed-action-2','kind','machine.repository.test','summary','Run later signed tests',
    'details','[]'::jsonb,'params',jsonb_build_object('message','Tiếng Việt','suite','later','precise',9007199254740993::numeric),
    'risk',jsonb_build_object('domain','machine','reversible',true,'cancellable',true),
    'expires_at',now()+interval '15 minutes'),repeat('c',64),'vi-VN','[]'::jsonb,'[]'::jsonb
)->>'proposal_id'),true);
select atum.decide_action_proposal('33000000-0000-4000-8000-000000000001',current_setting('test.later_proposal')::uuid,'approve');
select set_config('test.later_execution',(select id::text from atum.action_executions
  where proposal_id=current_setting('test.later_proposal')::uuid),true);
select set_config('test.later_canonical',(select execution_request::text from atum.action_executions
  where id=current_setting('test.later_execution')::uuid),true);
select ok(strpos(current_setting('test.later_canonical'),'9007199254740993')>0,
  'PostgreSQL exact request bytes retain an integer beyond IEEE-754 safe precision');
select is(atum.get_execution_request_for_signing(current_setting('test.later_execution')::uuid,'authority-2026-08')->>'canonical_execution_request',
  current_setting('test.later_canonical'),'authority fetch returns exact JSON text rather than a parsed object');
select throws_ok(format(
  'select atum.store_execution_request_signature(%L::uuid,%L,%L,%L)',current_setting('test.later_execution'),'authority-2026-08',' '||current_setting('test.later_canonical'),repeat('A',86)),
  '22023','execution_request_mismatch','semantically equal but byte-different request text cannot be signed');
select ok(atum.store_execution_request_signature(current_setting('test.later_execution')::uuid,'authority-2026-08',
  current_setting('test.later_canonical'),repeat('A',86)),'a later request is signed while the older queue head stays poisoned');
select is((select execution_request_canonical from atum.action_executions where id=current_setting('test.later_execution')::uuid),
  current_setting('test.later_canonical'),'signature storage preserves the authority canonical string verbatim');

select atum.register_execution_request_signing_key('authority-2026-09','gTl3Dqh9F19Wo1Rmw0x-zMuNipG07jeiXfYPW4_Js5Q');
select set_config('test.rotation_pairing',atum.issue_device_pairing(
  '33000000-0000-4000-8000-000000000001','Signing Mac',decode(repeat('44',32),'hex'))::text,true);
select atum.exchange_device_pairing(decode(repeat('44',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('55',32),'hex'),
  'Signing Mac','0.1.1','MacBook','15.6',decode(repeat('01',32),'hex'),array['33000000-0000-4000-8000-000000000001'::uuid]);
select throws_ok(
  $$select atum.claim_device_execution(decode(repeat('55',32),'hex'),'boot-wrong-key',array['machine.repository.test'],'0.1.1',array['33000000-0000-4000-8000-000000000001'::uuid])$$,
  '22023','execution_request_key_mismatch','a claim signed by a key other than the pairing-pinned key is rejected');

select atum.register_execution_request_signing_key('authority-2026-08','iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w');
select set_config('test.repair_pairing',atum.issue_device_pairing(
  '33000000-0000-4000-8000-000000000001','Signing Mac',decode(repeat('66',32),'hex'))::text,true);
select atum.exchange_device_pairing(decode(repeat('66',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('77',32),'hex'),
  'Signing Mac','0.1.2','MacBook','15.6',decode(repeat('01',32),'hex'),array['33000000-0000-4000-8000-000000000001'::uuid]);
select set_config('test.signed_claim',atum.claim_device_execution(
  decode(repeat('77',32),'hex'),'boot-signed',array[]::text[],'0.1.2',array['33000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(current_setting('test.signed_claim')::jsonb->>'result','claimed','later signed execution bypasses an older unsigned queue head');
select is(current_setting('test.signed_claim')::jsonb#>>'{execution,execution_id}',current_setting('test.later_execution'),
  'the signed later execution, not the poisoned head, receives the lease');
select is(current_setting('test.signed_claim')::jsonb#>>'{execution,execution_request_key_id}','authority-2026-08','claim key id exactly matches the re-paired pin');
select is(current_setting('test.signed_claim')::jsonb#>>'{execution,execution_request_signature}',repeat('A',86),'claim returns the canonical detached signature');
select is(current_setting('test.signed_claim')::jsonb#>'{execution,execution_request}',
  (select execution_request from atum.action_executions where id=current_setting('test.later_execution')::uuid),
  'claim returns the complete immutable request that authority signed');
select is(current_setting('test.signed_claim')::jsonb#>>'{execution,execution_request_canonical}',current_setting('test.later_canonical'),
  'claim serves the exact persisted canonical string as an opaque field');
select is((select capabilities from atum.device_installations
  where id=(current_setting('test.signing_grant')::jsonb->>'installation_id')::uuid),
  array['machine.repository.test']::text[],
  'device capabilities include only active apps installed for that device owner');
select ok(not has_table_privilege('service_role','atum.action_executions','UPDATE'),
  'server-owned signing columns cannot be client-written');

select * from finish();
rollback;
