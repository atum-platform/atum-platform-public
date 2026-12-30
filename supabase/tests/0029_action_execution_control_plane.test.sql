begin;
create extension if not exists pgtap with schema extensions;
select plan(73);

select has_table('atum','app_version_action_capabilities','reviewed version action policy exists');
select has_table('atum','action_proposals','durable proposals exist');
select has_table('atum','action_executions','durable executions exist');
select has_table('atum','action_execution_attempts','fenced attempts exist');
select has_table('atum','action_progress_events','ordered progress evidence exists');
select has_table('atum','action_receipts','immutable receipts exist');
select has_table('atum','action_completion_views','per-user completion views exist');
select has_table('atum','action_audit_events','append-only action audit exists');
select ok(to_regclass('atum.agent_turn_jobs') is null,'no parallel desktop job ledger exists');
select ok((select relrowsecurity from pg_class where oid='atum.action_proposals'::regclass),'proposal RLS is enabled');
select ok(not has_table_privilege('service_role','atum.action_proposals','INSERT'),'service role cannot insert proposals directly');
select ok(not has_table_privilege('service_role','atum.action_executions','UPDATE'),'service role cannot rewrite executions directly');
select ok(not has_table_privilege('service_role','atum.action_receipts','INSERT'),'service role cannot forge receipts directly');
select ok(not has_table_privilege('authenticated','atum.action_proposals','SELECT'),'browser cannot enumerate proposal tables');
select ok(not has_table_privilege('authenticated','atum.app_version_action_capabilities','SELECT'),'browser cannot select executor policy');
select ok(has_function_privilege('service_role','atum.create_action_proposal(uuid,jsonb,text,text,jsonb,jsonb)','EXECUTE'),'runtime can create proposals through one function');
select ok(has_function_privilege('service_role','atum.decide_action_proposal(uuid,uuid,text)','EXECUTE'),'runtime can apply owner decisions through one function');
select ok(has_function_privilege('service_role','atum.get_action_proposal_state(uuid,uuid)','EXECUTE'),'runtime can hydrate owner-scoped state');
select ok(has_function_privilege('service_role','atum.list_action_completions(uuid,integer)','EXECUTE'),'runtime can discover owner-scoped completions');
select ok(not has_function_privilege('authenticated','atum.resolve_action_resource_authority(uuid,text,text)','EXECUTE'),'browser cannot resolve pairwise resource authority');
select is(atum.action_canonical_json(jsonb_build_object(
  'proposal_id','22222222-2222-4222-8222-222222222222','scope',jsonb_build_object(
    'domain','outbound','constraints',jsonb_build_array(jsonb_build_object('name','action.kind','operator','equals','value','outbound.calendar.create')),
    'expires_at','2026-08-05T12:00:00.000Z','max_executions',1
  ))),'{"proposal_id":"22222222-2222-4222-8222-222222222222","scope":{"constraints":[{"name":"action.kind","operator":"equals","value":"outbound.calendar.create"}],"domain":"outbound","expires_at":"2026-08-05T12:00:00.000Z","max_executions":1}}','PostgreSQL canonical scope bytes match the published TypeScript serializer');
select is(encode(sha256(convert_to(atum.action_canonical_json(jsonb_build_object(
  'proposal_id','22222222-2222-4222-8222-222222222222','scope',jsonb_build_object(
    'domain','outbound','constraints',jsonb_build_array(jsonb_build_object('name','action.kind','operator','equals','value','outbound.calendar.create')),
    'expires_at','2026-08-05T12:00:00.000Z','max_executions',1
  ))),'UTF8')),'hex'),'63f9abeac08e32f801c31190e454e7bd1ecb1193017f53fed40c6843c16cff48','PostgreSQL scope fingerprint matches the published cross-language digest');

insert into auth.users(id,email,created_at,updated_at) values
  ('29000000-0000-4000-8000-000000000001','p1-owner@example.test',now(),now()),
  ('29000000-0000-4000-8000-000000000002','p1-other@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('29000000-0000-4000-8000-000000000001', '29000000-0000-4000-8000-000000000002');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('29000000-0000-4000-8000-000000000001', '29000000-0000-4000-8000-000000000002');
insert into atum.apps(id,slug,display_name,verification_tier)
  values('29000000-0000-4000-8000-000000000010','p1-probe','P1 Probe','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
  values('29000000-0000-4000-8000-000000000011','29000000-0000-4000-8000-000000000010','0.7.2','internal',0,repeat('2',64),'approved','passed',repeat('3',64));
insert into atum.app_version_action_capabilities(app_version_id,app_id,action_kind,action_domain,executor_kind,policy_expires_at)
  values('29000000-0000-4000-8000-000000000011','29000000-0000-4000-8000-000000000010','machine.repository.test','machine','device',now()+interval '1 day');
update atum.apps set active_version_id='29000000-0000-4000-8000-000000000011',status='active',disabled_reason=null
  where id='29000000-0000-4000-8000-000000000010';
select set_config('test.p1_conversation',atum.ensure_specialist_conversation(
  '29000000-0000-4000-8000-000000000001','p1-probe','P1 Probe')::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '29000000-0000-4000-8000-000000000020',current_setting('test.p1_conversation')::uuid,
  'user','29000000-0000-4000-8000-000000000001','Run the bounded P1 action');
select set_config('test.p1_job',(select id::text from atum.claim_specialist_turn_job(
  '29000000-0000-4000-8000-000000000020','p1-probe',300)),true);
select set_config('test.p1_lease',(select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.p1_job')::uuid),true);
select is(atum.persist_specialist_turn_reply(
  current_setting('test.p1_job')::uuid,current_setting('test.p1_lease')::uuid,
  '29000000-0000-4000-8000-000000000021','I can perform this action.',null,'[]'::jsonb
)->>'state','completed','source specialist job completes through its canonical finalizer');

select set_config('test.p1_proposal',(
  atum.create_action_proposal(
    current_setting('test.p1_job')::uuid,
    jsonb_build_object(
      'action_id','p1-action-1','kind','machine.repository.test','summary','Run repository tests',
      'details',jsonb_build_array(jsonb_build_object('label','Repository','value','Atum')),
      'params',jsonb_build_object('suite','all'),
      'risk',jsonb_build_object('domain','machine','reversible',true,'cancellable',true),
      'expires_at',(now()+interval '15 minutes')
    ),repeat('a',64),'vi-VN',jsonb_build_array('Bounded owner context'),
    jsonb_build_array(jsonb_build_object('content','Prefer concise updates','provenance',jsonb_build_object(
      'source','owner_memory','source_id','29000000-0000-4000-8000-000000000030','selected_at',now())))
  )->>'proposal_id'
),true);
select is((select state from atum.action_proposals where id=current_setting('test.p1_proposal')::uuid),'proposed','proposal begins proposed');
select is((select count(*)::integer from atum.action_proposals),1,'one proposal is durable');
select ok((select identity_installation_id is not null and identity_subject_id is not null from atum.action_proposals where id=current_setting('test.p1_proposal')::uuid),'proposal pins pairwise identity');
select is(atum.get_action_proposal_state('29000000-0000-4000-8000-000000000002',current_setting('test.p1_proposal')::uuid),null::jsonb,'cross-user hydration returns no truth');
select is(atum.decide_action_proposal('29000000-0000-4000-8000-000000000001',current_setting('test.p1_proposal')::uuid,'approve')->>'state','queued','approval atomically projects to queued execution');
select is((select count(*)::integer from atum.action_executions),1,'approval creates exactly one execution');
select is((select executor_kind from atum.action_executions limit 1),'device','executor is derived from pinned version policy');
select ok((select approved_at is not null and approved_scope is not null and scope_fingerprint is not null from atum.action_proposals where id=current_setting('test.p1_proposal')::uuid),'approval persists the complete authority atom');
select is((select (approved_scope->>'max_executions')::integer from atum.action_proposals where id=current_setting('test.p1_proposal')::uuid),1,'approved scope permits exactly one execution');
select is((select request_fingerprint from atum.action_executions limit 1),repeat('a',64),'execution copies the immutable request fingerprint');
select ok((atum.get_action_proposal_state('29000000-0000-4000-8000-000000000001',current_setting('test.p1_proposal')::uuid) ?& array['conversation_id','source_message_id','assistant_message_id','copy_key','workspace_path','progress','resource_refs','reconciliation_deadline']),'detail returns the frozen live projection keys');
select is(atum.decide_action_proposal('29000000-0000-4000-8000-000000000001',current_setting('test.p1_proposal')::uuid,'approve')->>'state','queued','decision replay returns authoritative state');
select is((select count(*)::integer from atum.action_executions),1,'decision replay creates no duplicate execution');
select throws_ok(
  format('select atum.decide_action_proposal(%L::uuid,%L::uuid,%L)',
    '29000000-0000-4000-8000-000000000001',current_setting('test.p1_proposal'),'retry'),
  '55000','action_retry_not_terminal','retry cannot duplicate nonterminal work');
select ok(not atum.mark_action_completion_viewed('29000000-0000-4000-8000-000000000001',(select id from atum.action_executions limit 1)),'nonterminal completion cannot be marked viewed');
select is(atum.decide_action_proposal(
  '29000000-0000-4000-8000-000000000001',current_setting('test.p1_proposal')::uuid,'cancel'
)->>'state','cancelled','cancellable approved work can be stopped cooperatively');
select is((select state from atum.action_executions where proposal_id=current_setting('test.p1_proposal')::uuid),'cancelled','cancellation is terminal server truth');
select is(jsonb_array_length(atum.list_action_completions('29000000-0000-4000-8000-000000000002',20)),0,'cross-user completion discovery is empty');
select is(jsonb_array_length(atum.list_action_completions('29000000-0000-4000-8000-000000000001',20)),1,'owner discovers completion outside conversation hydration');
select is(atum.list_action_completions('29000000-0000-4000-8000-000000000001',20)->0->>'viewed','false','completion begins unviewed');
select ok(atum.mark_action_completion_viewed('29000000-0000-4000-8000-000000000001',(select id from atum.action_executions limit 1)),'owner can mark terminal completion viewed');
select is(atum.list_action_completions('29000000-0000-4000-8000-000000000001',20)->0->>'viewed','true','viewed state is server persisted per user');
select set_config('test.p1_retry',(atum.decide_action_proposal(
  '29000000-0000-4000-8000-000000000001',current_setting('test.p1_proposal')::uuid,'retry'
)->>'proposal_id'),true);
select isnt(current_setting('test.p1_retry'),current_setting('test.p1_proposal'),'terminal user retry creates a new proposal identity');
select is((select count(*)::integer from atum.action_proposals),2,'retry preserves the old proposal and adds one new proposal');
select is(atum.decide_action_proposal(
  '29000000-0000-4000-8000-000000000001',current_setting('test.p1_proposal')::uuid,'retry'
)->>'proposal_id',current_setting('test.p1_retry'),'retry replay returns the already-created child proposal');
select is((select count(*)::integer from atum.action_proposals),2,'retry replay creates no duplicate proposal');
select throws_ok(
  $$update atum.action_audit_events set event_type='cancelled' where event_type='approved'$$,
  '22023','action_evidence_is_append_only','action audit cannot be rewritten');
select is((select source_job_id::text from atum.action_executions limit 1),current_setting('test.p1_job'),'execution extends the canonical specialist job');
select throws_ok(
  format('update atum.action_proposals set scope_fingerprint=repeat(''e'',64) where id=%L::uuid',current_setting('test.p1_proposal')),
  '22023','action_authority_is_immutable','approved authority cannot be rewritten');
delete from atum.app_version_action_capabilities where app_version_id='29000000-0000-4000-8000-000000000011';
select is(atum.decide_action_proposal('29000000-0000-4000-8000-000000000001',current_setting('test.p1_retry')::uuid,'approve')->>'state','policy_denied','missing pinned capability fails closed as policy denied');
select is((select count(*)::integer from atum.action_executions where proposal_id=current_setting('test.p1_retry')::uuid),0,'policy denial never mints an execution');

insert into atum.apps(id,slug,display_name,verification_tier)
  values('29000000-0000-4000-8000-000000000110','provider-probe','Provider Probe','unverified');
insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,config_digest,status,conformance_status,conformance_evidence_digest)
  values('29000000-0000-4000-8000-000000000111','29000000-0000-4000-8000-000000000110','0.7.2','remote','http://127.0.0.1:4400',0,repeat('4',64),'approved','passed',repeat('5',64));
insert into atum.app_service_credentials(app_id,direction,secret_hash,scopes)
  values('29000000-0000-4000-8000-000000000110','platform_to_app',repeat('9',64),array['invoke']);
insert into atum.app_version_action_capabilities(app_version_id,app_id,action_kind,action_domain,executor_kind,policy_expires_at)
  values('29000000-0000-4000-8000-000000000111','29000000-0000-4000-8000-000000000110','outbound.calendar.create','outbound','provider',now()+interval '1 day');
update atum.apps set active_version_id='29000000-0000-4000-8000-000000000111',status='active',disabled_reason=null
  where id='29000000-0000-4000-8000-000000000110';
select set_config('test.provider_conversation',atum.ensure_specialist_conversation(
  '29000000-0000-4000-8000-000000000001','provider-probe','Provider Probe')::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '29000000-0000-4000-8000-000000000120',current_setting('test.provider_conversation')::uuid,
  'user','29000000-0000-4000-8000-000000000001','Create the bounded event');
select set_config('test.provider_job',(select id::text from atum.claim_specialist_turn_job(
  '29000000-0000-4000-8000-000000000120','provider-probe',300)),true);
select set_config('test.provider_lease',(select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.provider_job')::uuid),true);
select atum.persist_specialist_turn_reply(current_setting('test.provider_job')::uuid,current_setting('test.provider_lease')::uuid,
  '29000000-0000-4000-8000-000000000121','I can create the event.',null,'[]'::jsonb);
select set_config('test.provider_proposal',(atum.create_action_proposal(
  current_setting('test.provider_job')::uuid,
  jsonb_build_object('action_id','provider-action-1','kind','outbound.calendar.create','summary','Create review event',
    'details','[]'::jsonb,'params',jsonb_build_object('title','Review'),
    'risk',jsonb_build_object('domain','outbound','reversible',true,'cancellable',true),
    'expires_at',now()+interval '15 minutes'),repeat('c',64),'vi-VN','[]'::jsonb,'[]'::jsonb
)->>'proposal_id'),true);
select is(atum.decide_action_proposal('29000000-0000-4000-8000-000000000001',current_setting('test.provider_proposal')::uuid,'approve')->>'state','queued','provider authority queues through the same approval atom');
select is((select executor_kind from atum.action_executions where proposal_id=current_setting('test.provider_proposal')::uuid),'provider','reviewed provider policy selects provider execution');
select set_config('test.provider_dispatch',atum.begin_provider_action_dispatch(
  '29000000-0000-4000-8000-000000000001',current_setting('test.provider_proposal')::uuid,repeat('9',64))::text,true);
select is(current_setting('test.provider_dispatch')::jsonb#>>'{request,execution_id}',current_setting('test.provider_dispatch')::jsonb->>'execution_id','provider request preserves the immutable execution id');
select is(current_setting('test.provider_dispatch')::jsonb#>>'{request,subject,subject_id}',
  (select subject_token from atum.app_subjects where id=(select identity_subject_id from atum.action_proposals where id=current_setting('test.provider_proposal')::uuid)),
  'provider receives the external opaque pairwise subject token');
select is((select state from atum.action_executions where proposal_id=current_setting('test.provider_proposal')::uuid),'waiting','provider dispatch projects waiting truth');
select ok((select reconciliation_deadline is not null from atum.action_executions where proposal_id=current_setting('test.provider_proposal')::uuid),'provider dispatch sets a bounded reconciliation deadline');
select set_config('test.provider_execution',current_setting('test.provider_dispatch')::jsonb->>'execution_id',true);
select is(atum.settle_provider_action_execution(
  '29000000-0000-4000-8000-000000000001',current_setting('test.provider_execution')::uuid,
  jsonb_build_object('protocol',0,'receipt',jsonb_build_object(
    'receipt_id','29000000-0000-4000-8000-000000000130','proposal_id',current_setting('test.provider_proposal')::uuid,
    'execution_id',current_setting('test.provider_execution')::uuid,'action_id','provider-action-1',
    'app_id','29000000-0000-4000-8000-000000000110','app_version_id','29000000-0000-4000-8000-000000000111',
    'subject_id',(select subject_token from atum.app_subjects where id=(select identity_subject_id from atum.action_proposals where id=current_setting('test.provider_proposal')::uuid)),
    'request_fingerprint',repeat('c',64),'scope_fingerprint',(select scope_fingerprint from atum.action_proposals where id=current_setting('test.provider_proposal')::uuid),
    'outcome','succeeded','result',jsonb_build_object('code','event_created','message','Created the event','resource_refs',jsonb_build_array(
      jsonb_build_object('kind','artifact','resource_id','profile-1','type','psychological_profile','title','Profile','status','ready')
    )),
    'proposed_at',now()-interval '1 minute','approved_at',(select approved_at from atum.action_proposals where id=current_setting('test.provider_proposal')::uuid),
    'started_at',now()+interval '2 days','completed_at',now()+interval '3 days','replayed',false)),repeat('d',64)
)->>'authoritative_state','succeeded','provider receipt settles terminal truth');
select is((select scope_fingerprint from atum.action_receipts where execution_id=current_setting('test.provider_execution')::uuid),(select scope_fingerprint from atum.action_proposals where id=current_setting('test.provider_proposal')::uuid),'provider receipt preserves approved scope identity');
select isnt((select id::text from atum.action_receipts where execution_id=current_setting('test.provider_execution')::uuid),
  '29000000-0000-4000-8000-000000000130','provider cannot choose the append-only receipt primary key');
select ok((select completed_at<=recorded_at from atum.action_receipts where execution_id=current_setting('test.provider_execution')::uuid),
  'provider completion time is clamped to server acceptance time');
select ok((select started_at<=completed_at from atum.action_executions where id=current_setting('test.provider_execution')::uuid),
  'provider start time is clamped into the server-owned execution interval');
select is(atum.settle_provider_action_execution(
  '29000000-0000-4000-8000-000000000001',current_setting('test.provider_execution')::uuid,'{}'::jsonb,repeat('d',64)
)->>'replayed','true','provider settlement replay returns the immutable receipt');
select is((select count(*)::integer from atum.action_receipts where execution_id=current_setting('test.provider_execution')::uuid),1,'provider replay creates no duplicate receipt');
select is(atum.resolve_action_resource_authority(
  '29000000-0000-4000-8000-000000000001','provider-probe','profile-1'
)->>'installation_id',(select identity_installation_id::text from atum.action_proposals where id=current_setting('test.provider_proposal')::uuid),'artifact proxy resolves the receipt to the minted pairwise installation');
select is(atum.resolve_action_resource_authority(
  '29000000-0000-4000-8000-000000000002','provider-probe','profile-1'
),null::jsonb,'cross-owner resource authority resolution returns no identity');
select set_config('test.provider_failure_proposal',atum.decide_action_proposal(
  '29000000-0000-4000-8000-000000000001',current_setting('test.provider_proposal')::uuid,'retry'
)->>'proposal_id',true);
select is(atum.decide_action_proposal(
  '29000000-0000-4000-8000-000000000001',current_setting('test.provider_failure_proposal')::uuid,'approve'
)->>'state','queued','provider retry mints a new execution identity');
select set_config('test.provider_failure_dispatch',atum.begin_provider_action_dispatch(
  '29000000-0000-4000-8000-000000000001',current_setting('test.provider_failure_proposal')::uuid,repeat('9',64))::text,true);
select ok(atum.fail_provider_action_execution(
  '29000000-0000-4000-8000-000000000001',(current_setting('test.provider_failure_dispatch')::jsonb->>'execution_id')::uuid,'policy_denied'
),'published non-retryable provider rejection is accepted as terminal truth');
select is((select state from atum.action_executions where proposal_id=current_setting('test.provider_failure_proposal')::uuid),'failed','non-retryable provider rejection terminalizes failed');
select ok(exists(select 1 from atum.messages where metadata->>'execution_id'=current_setting('test.provider_failure_dispatch')::jsonb->>'execution_id' and metadata->>'action_failure'='true'),'provider rejection emits the normal owner failure message');

select * from finish();
rollback;
