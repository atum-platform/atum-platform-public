begin;
create extension if not exists pgtap with schema extensions;
select plan(66);

select atum.register_execution_request_signing_key('test-authority-1','iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w');

select has_table('atum','device_pairings','short-lived pairing truth exists');
select has_table('atum','device_installations','owner device installations exist');
select has_table('atum','device_credentials','scoped credential metadata exists');
select has_table('atum','device_presence','TTL presence exists');
select has_table('atum','device_audit_events','device audit evidence exists');
select has_column('atum','device_credentials','credential_digest','only a credential digest is stored');
select hasnt_column('atum','device_credentials','credential','raw credentials have no column');
select is((select data_type from information_schema.columns where table_schema='atum' and table_name='device_credentials' and column_name='credential_digest'),'bytea','credential digest is binary');
select ok((select relrowsecurity from pg_class where oid='atum.device_credentials'::regclass),'credential RLS is enabled');
select ok(not has_table_privilege('service_role','atum.device_credentials','SELECT'),'runtime cannot enumerate credential digests');
select ok(not has_table_privilege('authenticated','atum.device_installations','SELECT'),'browser cannot enumerate device tables');
select ok(has_function_privilege('service_role','atum.issue_device_pairing(uuid,text,bytea)','EXECUTE'),'runtime may issue pairings through RPC');
select ok(has_function_privilege('service_role','atum.claim_device_execution(bytea,text,text[],text,uuid[])','EXECUTE'),'runtime may claim through fenced RPC');
select ok(not has_function_privilege('service_role','atum.resolve_device_installation(bytea,text,uuid[])','EXECUTE'),'credential resolver remains private');
select ok(not has_function_privilege('service_role','atum.require_device_lease(bytea,uuid,text,uuid,bigint,text,uuid[])','EXECUTE'),'lease resolver remains private');
select ok(has_function_privilege('service_role','atum.reconcile_action_proposal_state(uuid,uuid)','EXECUTE'),'runtime can reconcile an owner-observed expired lease');

insert into auth.users(id,email,created_at,updated_at) values
  ('30000000-0000-4000-8000-000000000001','device-owner@example.test',now(),now()),
  ('30000000-0000-4000-8000-000000000002','device-other@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('30000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000002');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('30000000-0000-4000-8000-000000000001', '30000000-0000-4000-8000-000000000002');
insert into atum.apps(id,slug,display_name,verification_tier)
  values('30000000-0000-4000-8000-000000000010','device-probe','Device Probe','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
  values('30000000-0000-4000-8000-000000000011','30000000-0000-4000-8000-000000000010','0.7.2','internal',0,repeat('4',64),'approved','passed',repeat('5',64));
insert into atum.app_version_action_capabilities(app_version_id,app_id,action_kind,action_domain,executor_kind,policy_expires_at)
  values('30000000-0000-4000-8000-000000000011','30000000-0000-4000-8000-000000000010','machine.repository.test','machine','device',now()+interval '1 day');
update atum.apps set active_version_id='30000000-0000-4000-8000-000000000011',status='active',disabled_reason=null
  where id='30000000-0000-4000-8000-000000000010';
select set_config('test.device_conversation',atum.ensure_specialist_conversation(
  '30000000-0000-4000-8000-000000000001','device-probe','Device Probe')::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '30000000-0000-4000-8000-000000000020',current_setting('test.device_conversation')::uuid,
  'user','30000000-0000-4000-8000-000000000001','Run a device action');
select set_config('test.device_job',(select id::text from atum.claim_specialist_turn_job(
  '30000000-0000-4000-8000-000000000020','device-probe',300)),true);
select set_config('test.device_job_lease',(select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.device_job')::uuid),true);
select is(atum.persist_specialist_turn_reply(
  current_setting('test.device_job')::uuid,current_setting('test.device_job_lease')::uuid,
  '30000000-0000-4000-8000-000000000021','Approve the device action.',null,'[]'::jsonb
)->>'state','completed','canonical source job completes');
select set_config('test.device_proposal',(
  atum.create_action_proposal(
    current_setting('test.device_job')::uuid,
    jsonb_build_object('action_id','device-action-1','kind','machine.repository.test','summary','Run tests',
      'details','[]'::jsonb,'params',jsonb_build_object('suite','all'),
      'risk',jsonb_build_object('domain','machine','reversible',true,'cancellable',true),
      'expires_at',now()+interval '15 minutes'),
    repeat('b',64),'vi-VN',jsonb_build_array('Device bounded context'),
    jsonb_build_array(jsonb_build_object('content','Concise updates','provenance',jsonb_build_object(
      'source','owner_memory','source_id','30000000-0000-4000-8000-000000000030','selected_at',now())))
  )->>'proposal_id'
),true);
select is(atum.decide_action_proposal('30000000-0000-4000-8000-000000000001',current_setting('test.device_proposal')::uuid,'approve')->>'state','queued','device execution queues after approval');
select atum.store_execution_request_signature(
  (select id from atum.action_executions where proposal_id=current_setting('test.device_proposal')::uuid),
  'test-authority-1',(select execution_request::text from atum.action_executions where proposal_id=current_setting('test.device_proposal')::uuid),repeat('A',86));

select set_config('test.pairing',atum.issue_device_pairing(
  '30000000-0000-4000-8000-000000000001','Minh MacBook',decode(repeat('11',32),'hex'))::text,true);
select ok((current_setting('test.pairing')::jsonb->>'pairing_id')::uuid is not null,'pairing is issued without storing raw code');
select is((select state from atum.device_pairings where id=(current_setting('test.pairing')::jsonb->>'pairing_id')::uuid),'issued','pairing begins issued');
select set_config('test.grant',atum.exchange_device_pairing(
  decode(repeat('11',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('33',32),'hex'),
  'Minh MacBook','0.1.0','MacBookPro','15.6',decode(repeat('01',32),'hex'),array['30000000-0000-4000-8000-000000000001'::uuid])::text,true);
select set_config('test.device_installation',(current_setting('test.grant')::jsonb->>'installation_id'),true);
select is((select state from atum.device_pairings where id=(current_setting('test.pairing')::jsonb->>'pairing_id')::uuid),'exchanged','pairing is consumed atomically');
select is((select count(*)::integer from atum.device_credentials where installation_id=current_setting('test.device_installation')::uuid),1,'one hashed credential is active');
select throws_ok(
  $$select atum.exchange_device_pairing(decode(repeat('11',32),'hex'),decode(repeat('44',32),'hex'),decode(repeat('55',32),'hex'),'Replay','0.1.0','','',decode(repeat('01',32),'hex'),array['30000000-0000-4000-8000-000000000001'::uuid])$$,
  '23505','pairing_consumed','pairing exchange never replays credential material');
select set_config('test.rotation_pairing',atum.issue_device_pairing(
  '30000000-0000-4000-8000-000000000001','Minh MacBook',decode(repeat('66',32),'hex'))::text,true);
select ok((current_setting('test.rotation_pairing')::jsonb->>'pairing_id')::uuid is not null,'owner may explicitly issue a rotation pairing');
select is(atum.exchange_device_pairing(
  decode(repeat('66',32),'hex'),decode(repeat('22',32),'hex'),decode(repeat('77',32),'hex'),
  'Minh MacBook','0.1.1','MacBookPro','15.6',decode(repeat('01',32),'hex'),array['30000000-0000-4000-8000-000000000001'::uuid]
)->>'installation_id',current_setting('test.device_installation'),'same installation nonce rotates rather than duplicating the device');
select is((select state from atum.device_credentials where credential_digest=decode(repeat('33',32),'hex')),'rotated','prior device credential becomes rotation evidence');
select is((select count(*)::integer from atum.device_credentials where installation_id=current_setting('test.device_installation')::uuid and state='active'),1,'rotation leaves exactly one active credential');
select is(atum.record_device_heartbeat(
  decode(repeat('77',32),'hex'),'boot-001','online','0.1.1',now(),null,array['30000000-0000-4000-8000-000000000001'::uuid]
)->>'credential_state','active','heartbeat derives installation from credential digest');
select throws_ok(
  $$select atum.record_device_heartbeat(decode(repeat('77',32),'hex'),'boot-001','online','0.1.1',now(),null,array[]::uuid[])$$,
  '28000','device_unauthorized','clearing the server owner allowlist stops an already-paired device');
select is((select state from atum.device_installations where id=current_setting('test.device_installation')::uuid),'online','heartbeat projects device online');
select is(jsonb_array_length(atum.list_owner_devices('30000000-0000-4000-8000-000000000002')),0,'cross-user device listing is empty');

select set_config('test.claim',atum.claim_device_execution(
  decode(repeat('77',32),'hex'),'boot-001',array['machine.repository.test'],'0.1.1',array['30000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(current_setting('test.claim')::jsonb->>'result','claimed','eligible execution claims');
select is(current_setting('test.claim')::jsonb#>>'{execution,execution_request,execution_id}',current_setting('test.claim')::jsonb#>>'{execution,execution_id}','device receives the full immutable execution request');
select ok((current_setting('test.claim')::jsonb#>>'{execution,execution_request,subject,subject_id}') ~ '^ps_[A-Za-z0-9_-]{43}$','device receives the external opaque pairwise subject token');
select is(current_setting('test.claim')::jsonb#>>'{execution,scope_fingerprint}',(select scope_fingerprint from atum.action_proposals where id=current_setting('test.device_proposal')::uuid),'device claim carries the approved scope fingerprint');
select set_config('test.execution',current_setting('test.claim')::jsonb#>>'{execution,execution_id}',true);
select set_config('test.lease_token',current_setting('test.claim')::jsonb#>>'{execution,lease_token}',true);
select set_config('test.lease_fence',current_setting('test.claim')::jsonb#>>'{execution,lease_fence}',true);
select is(atum.claim_device_execution(
  decode(repeat('77',32),'hex'),'boot-001',array['machine.repository.test'],'0.1.1',array['30000000-0000-4000-8000-000000000001'::uuid]
)->'execution'->>'lease_token',current_setting('test.lease_token'),'claim retry returns the same short-lived lease');
select throws_ok(
  $$select atum.rotate_device_credential(decode(repeat('33',32),'hex'),decode(repeat('aa',32),'hex'),decode(repeat('99',32),'hex'),'false-conflict-envelope',array['30000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','a re-pair predecessor with no pending rotation cannot create a false credential conflict');
select ok(not exists(select 1 from atum.device_audit_events
  where installation_id=current_setting('test.device_installation')::uuid and event_type='revoked'
    and details->>'reason'='credential_rotation_conflict'),
  're-pair predecessor rejection does not revoke the installation');
select set_config('test.grace_rotation',atum.rotate_device_credential(
  decode(repeat('77',32),'hex'),decode(repeat('aa',32),'hex'),decode(repeat('88',32),'hex'),'grace-envelope',
  array['30000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(atum.record_device_heartbeat(
  decode(repeat('77',32),'hex'),'boot-001','running','0.1.1',now(),current_setting('test.execution')::uuid,
  array['30000000-0000-4000-8000-000000000001'::uuid])->>'credential_state','rotate',
  'a rotated credential can heartbeat during grace and is told to rotate');
select is((atum.renew_device_execution(
  decode(repeat('77',32),'hex'),current_setting('test.execution')::uuid,'boot-001',current_setting('test.lease_token')::uuid,
  current_setting('test.lease_fence')::bigint,now(),array['30000000-0000-4000-8000-000000000001'::uuid]
)->>'lease_fence')::bigint,current_setting('test.lease_fence')::bigint,'a rotated credential can renew its in-flight lease during grace');
select is(atum.record_device_progress(
  decode(repeat('77',32),'hex'),current_setting('test.execution')::uuid,'boot-001',current_setting('test.lease_token')::uuid,
  current_setting('test.lease_fence')::bigint,1,'partial','18 kiểm thử đã đạt','Đang tiếp tục',now(),array['30000000-0000-4000-8000-000000000001'::uuid]
)->>'authoritative_state','running','a rotated credential can report in-flight progress during grace');
select is((select last_progress_sequence from atum.action_executions where id=current_setting('test.execution')::uuid),1::bigint,'progress sequence advances exactly once');
update atum.action_execution_attempts set claimed_at=now()-interval '120 seconds',lease_expires_at=now()-interval '1 second'
  where execution_id=current_setting('test.execution')::uuid;
select ok(atum.reconcile_action_proposal_state(
  '30000000-0000-4000-8000-000000000001',current_setting('test.device_proposal')::uuid
),'owner observation reconciles the expired execution');
select is((select state from atum.action_executions where id=current_setting('test.execution')::uuid),'uncertain','expired lease becomes durable uncertain truth');
select ok(exists(select 1 from atum.action_audit_events where execution_id=current_setting('test.execution')::uuid and event_type='reconciliation_required'),'lease reconciliation is audited');
select set_config('test.reconciliation_claim',atum.claim_device_execution(
  decode(repeat('88',32),'hex'),'boot-002',array['machine.repository.test'],'0.1.1',array['30000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(current_setting('test.reconciliation_claim')::jsonb#>>'{execution,execution_id}',current_setting('test.execution'),'reconciliation preserves the immutable execution id');
select ok((current_setting('test.reconciliation_claim')::jsonb#>>'{execution,lease_fence}')::bigint>current_setting('test.lease_fence')::bigint,'reconciliation advances the lease fence');
select throws_ok(
  format('select atum.renew_device_execution(decode(repeat(''77'',32),''hex''),%L::uuid,%L,%L::uuid,%L::bigint,now(),array[''30000000-0000-4000-8000-000000000001''::uuid])',
    current_setting('test.execution'),'boot-001',current_setting('test.lease_token'),current_setting('test.lease_fence')),
  'P0001','reconciliation_required','the expired fence cannot mutate the reconciled execution');
select set_config('test.lease_token',current_setting('test.reconciliation_claim')::jsonb#>>'{execution,lease_token}',true);
select set_config('test.lease_fence',current_setting('test.reconciliation_claim')::jsonb#>>'{execution,lease_fence}',true);

select throws_ok(
  format('select atum.settle_device_execution(decode(repeat(''77'',32),''hex''),%L::uuid,%L,%L::uuid,%L::bigint,%L,%L,%L::jsonb,null,now()-interval ''6 minutes'',repeat(''a'',64),array[''30000000-0000-4000-8000-000000000001''::uuid])',
    current_setting('test.execution'),'boot-002',current_setting('test.lease_token'),current_setting('test.lease_fence'),
    'succeeded','Backdated settlement','[]'),
  '22023','invalid_settlement','device cannot backdate settlement beyond bounded clock skew');

select set_config('test.settlement',atum.settle_device_execution(
  decode(repeat('77',32),'hex'),current_setting('test.execution')::uuid,'boot-002',current_setting('test.lease_token')::uuid,
  current_setting('test.lease_fence')::bigint,'failed','Repository tests failed','[]'::jsonb,
  jsonb_build_object('code','tests_failed','outcome_message','One repository test failed.','retryable',true),
  now()+interval '4 minutes',repeat('f',64),array['30000000-0000-4000-8000-000000000001'::uuid])::text,true);
select is(current_setting('test.settlement')::jsonb->>'authoritative_state','failed','a rotated credential can settle its in-flight execution during grace');
select is((select count(*)::integer from atum.action_receipts where execution_id=current_setting('test.execution')::uuid),1,'one immutable receipt is created');
select ok((select completed_at<=recorded_at from atum.action_receipts where execution_id=current_setting('test.execution')::uuid),
  'device receipt completion is clamped to server acceptance time');
select ok((select completed_at<=updated_at from atum.action_executions where id=current_setting('test.execution')::uuid),
  'device execution completion uses the same clamped timestamp');
select is((select metadata->>'copy_key' from atum.messages where metadata->>'execution_id'=current_setting('test.execution')),'failure.owner_message','failed settlement emits the frozen assistant copy key');
select is(atum.settle_device_execution(
  decode(repeat('77',32),'hex'),current_setting('test.execution')::uuid,'boot-002',current_setting('test.lease_token')::uuid,
  current_setting('test.lease_fence')::bigint,'failed','Repository tests failed','[]'::jsonb,
  jsonb_build_object('code','tests_failed','outcome_message','One repository test failed.','retryable',true),
  (select completed_at from atum.action_receipts where execution_id=current_setting('test.execution')::uuid),repeat('f',64),
  array['30000000-0000-4000-8000-000000000001'::uuid]
)->>'replayed','true','identical settlement replay returns the same receipt');
select throws_ok(
  format('select atum.settle_device_execution(decode(repeat(''77'',32),''hex''),%L::uuid,%L,%L::uuid,%L::bigint,%L,%L,%L::jsonb,%L::jsonb,now(),repeat(''e'',64),array[''30000000-0000-4000-8000-000000000001''::uuid])',
    current_setting('test.execution'),'boot-002',current_setting('test.lease_token'),current_setting('test.lease_fence'),
    'failed','Different result','[]','{"code":"tests_failed","outcome_message":"Different.","retryable":true}'),
  '23505','settlement_idempotency_conflict','settlement mismatch cannot rewrite receipt truth');
select set_config('test.scope_proposal',(atum.decide_action_proposal(
  '30000000-0000-4000-8000-000000000001',current_setting('test.device_proposal')::uuid,'retry')->>'proposal_id'),true);
select is(atum.decide_action_proposal(
  '30000000-0000-4000-8000-000000000001',current_setting('test.scope_proposal')::uuid,'approve')->>'state','queued','scope-expiry probe queues an independently approved retry');
select atum.store_execution_request_signature(
  (select id from atum.action_executions where proposal_id=current_setting('test.scope_proposal')::uuid),
  'test-authority-1',(select execution_request::text from atum.action_executions where proposal_id=current_setting('test.scope_proposal')::uuid),repeat('A',86));
select set_config('test.scope_claim',atum.claim_device_execution(
  decode(repeat('88',32),'hex'),'boot-003',array['machine.repository.test'],'0.1.1',array['30000000-0000-4000-8000-000000000001'::uuid])::text,true);
alter table atum.action_proposals disable trigger action_proposals_authority_immutable;
alter table atum.action_executions disable trigger action_executions_authority_immutable;
update atum.action_proposals set proposed_at=now()-interval '3 minutes',decided_at=now()-interval '2 minutes',approved_at=now()-interval '2 minutes',expires_at=now()-interval '1 second',
  approved_scope=jsonb_set(approved_scope,'{expires_at}',to_jsonb(to_char(now()-interval '1 second','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')))
  where id=current_setting('test.scope_proposal')::uuid;
update atum.action_executions set approved_at=now()-interval '2 minutes',approved_scope=jsonb_set(approved_scope,'{expires_at}',to_jsonb(to_char(now()-interval '1 second','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"')))
  where proposal_id=current_setting('test.scope_proposal')::uuid;
alter table atum.action_proposals enable trigger action_proposals_authority_immutable;
alter table atum.action_executions enable trigger action_executions_authority_immutable;
select throws_ok(
  format('select atum.renew_device_execution(decode(repeat(''77'',32),''hex''),%L::uuid,%L,%L::uuid,%L::bigint,now(),array[''30000000-0000-4000-8000-000000000001''::uuid])',
    current_setting('test.scope_claim')::jsonb#>>'{execution,execution_id}','boot-003',
    current_setting('test.scope_claim')::jsonb#>>'{execution,lease_token}',
    current_setting('test.scope_claim')::jsonb#>>'{execution,lease_fence}'),
  'P0001','reconciliation_required','lease renewal fails closed after the approved scope expires');
select ok(atum.reconcile_action_proposal_state(
  '30000000-0000-4000-8000-000000000001',current_setting('test.scope_proposal')::uuid
),'owner observation reconciles an expired active scope');
select is((select state from atum.action_executions where proposal_id=current_setting('test.scope_proposal')::uuid),'interrupted','expired active scope becomes terminal interrupted truth');
update atum.device_credentials set rotated_at=now()-interval '5 minutes 1 second'
  where credential_digest=decode(repeat('77',32),'hex');
select atum.record_device_heartbeat(
  decode(repeat('88',32),'hex'),'boot-cleanup','online','0.1.1',now(),null,
  array['30000000-0000-4000-8000-000000000001'::uuid]);
select ok((select pending_rotation_key_digest is null and pending_credential_digest is null and pending_credential_envelope is null
  from atum.device_credentials where credential_digest=decode(repeat('77',32),'hex')),
  'heartbeat permanently clears the complete pending credential envelope after grace');
select is(atum.revoke_device_installation(
  '30000000-0000-4000-8000-000000000002',current_setting('test.device_installation')::uuid,'cross user'),null::jsonb,'cross-user revoke finds no device');
select is(atum.revoke_device_installation(
  '30000000-0000-4000-8000-000000000001',current_setting('test.device_installation')::uuid,'owner request')->>'state','revoked','owner revocation is terminal');
select ok((select bool_and(state='revoked') from atum.device_credentials where installation_id=current_setting('test.device_installation')::uuid),'revocation invalidates every credential immediately');
select throws_ok(
  $$select atum.record_device_heartbeat(decode(repeat('77',32),'hex'),'boot-001','online','0.1.1',now(),null,array['30000000-0000-4000-8000-000000000001'::uuid])$$,
  '28000','device_unauthorized','revoked device cannot heartbeat');
select throws_ok(
  $$update atum.device_audit_events set event_type='heartbeat' where event_type='revoked'$$,
  '22023','action_evidence_is_append_only','device audit cannot be rewritten');

select * from finish();
rollback;
