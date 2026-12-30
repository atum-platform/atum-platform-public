begin;
create extension if not exists pgtap with schema extensions;
select plan(22);

select ok(
  has_function_privilege('service_role','atum.persist_andy_canary_turn_reply(uuid,uuid,uuid,text,jsonb)','EXECUTE'),
  'forward replacement retains the existing runtime grant'
);

insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest
) values(
  '43000000-0000-4000-8000-000000000010','00000000-0000-4000-8000-000000000003',
  '0.7.6-render-test','remote',0,repeat('4',64),'approved','passed',repeat('5',64)
);
update atum.apps set active_version_id='43000000-0000-4000-8000-000000000010',
  launch_policy='linked_only',connection_required=true
where id='00000000-0000-4000-8000-000000000003';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri) values (
  '00000000-0000-4000-8000-000000000003',
  '43000000-0000-4000-8000-000000000010','https://andy.example/render-linked'
);
select atum.configure_app_launch_eligibility(
  '00000000-0000-4000-8000-000000000003',true,'Andy render authority fixture',true
);
create function pg_temp.connect_andy(target_user_id uuid, external_ref text)
returns void language plpgsql as $$
declare target_claim_id uuid;
begin
  perform atum.set_app_launch_cohort_member(
    '00000000-0000-4000-8000-000000000003',target_user_id,true,'Andy render authority fixture'
  );
  select (atum.create_app_claim(
    '00000000-0000-4000-8000-000000000003',
    '43000000-0000-4000-8000-000000000010',external_ref,
    'andy-render-claim:' || target_user_id::text,600,'https://andy.example/render-linked',
    encode(extensions.digest('claim:' || target_user_id::text,'sha256'),'hex'),
    encode(extensions.digest('redeem:' || target_user_id::text,'sha256'),'hex')
  )->>'claim_id')::uuid into target_claim_id;
  perform atum.redeem_app_claim(target_claim_id,target_user_id,
    'andy-render-redeem:' || target_user_id::text,
    encode(extensions.digest('replay:' || target_user_id::text,'sha256'),'hex')
  );
  update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
  where app_claim_lifecycle_outbox.claim_id=target_claim_id;
end;
$$;

-- Supplied: projection is exact, content-free, and preserves canonical metadata.
insert into auth.users(id,email,created_at,updated_at) values
  ('43000000-0000-4000-8000-000000000001','p4a-render-supplied@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('43000000-0000-4000-8000-000000000001');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('43000000-0000-4000-8000-000000000001');
select pg_temp.connect_andy('43000000-0000-4000-8000-000000000001',repeat('A',43));
select set_config('test.p4a43_supplied_conversation',atum.ensure_specialist_conversation(
  '43000000-0000-4000-8000-000000000001','andy','Andy')::text,true);
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000001','andy','life_event','normal');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000001','andy','relationship','normal');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000001','andy','concern','sensitive');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000001','andy','health','sensitive');
insert into atum.memory_entries(
  id,user_id,content,category,sensitivity,source_app_id,source_specialist,source_kind,source_date
) values(
  '43000000-0000-4000-8000-000000000020','43000000-0000-4000-8000-000000000001',
  'Private render-authority fixture.','life_event','normal',
  '00000000-0000-4000-8000-000000000002','moon','user_stated','2026-08-10'
);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '43000000-0000-4000-8000-000000000021',current_setting('test.p4a43_supplied_conversation')::uuid,
  'user','43000000-0000-4000-8000-000000000001','Use authorized memory');
select set_config('test.p4a43_supplied_job',(select id::text from atum.claim_specialist_turn_job(
  '43000000-0000-4000-8000-000000000021','andy',300)),true);
select set_config('test.p4a43_supplied_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.p4a43_supplied_job')::uuid),true);
select is(atum.load_andy_canary_turn_context(
  current_setting('test.p4a43_supplied_job')::uuid,current_setting('test.p4a43_supplied_lease')::uuid)#>>'{memory,state}',
  'supplied','supplied fixture prepares provider memory');
select is((select outcome from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.p4a43_supplied_job')::uuid),'supplied','host records supplied');
select is(atum.persist_andy_canary_turn_reply(
  current_setting('test.p4a43_supplied_job')::uuid,current_setting('test.p4a43_supplied_lease')::uuid,
  '43000000-0000-4000-8000-000000000022','Projected safely.','[]'::jsonb)->>'state',
  'completed','supplied reply completes');
select is((select metadata->'andy_memory' from atum.messages where id='43000000-0000-4000-8000-000000000022'),
  '{"v":1,"used":true,"outcome":"supplied"}'::jsonb,'supplied projection is exact');
select is((select metadata->'provider_memory' from atum.messages where id='43000000-0000-4000-8000-000000000022'),
  '{"v":1,"used":true,"outcome":"supplied"}'::jsonb,
  'generic projection is exact alongside the legacy Andy compatibility projection');
select is((select metadata->>'turn_id' from atum.messages where id='43000000-0000-4000-8000-000000000022'),
  '43000000-0000-4000-8000-000000000021','projection preserves canonical turn metadata');
select ok(not ((select metadata->'andy_memory' from atum.messages where id='43000000-0000-4000-8000-000000000022')
  ?| array['selected_entry_ids','grant_versions','authority_grant_versions','content']),
  'projection exposes no content or authority detail');

-- Granted empty: authorization exists but no eligible memory was selected.
insert into auth.users(id,email,created_at,updated_at) values
  ('43000000-0000-4000-8000-000000000002','p4a-render-empty@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('43000000-0000-4000-8000-000000000002');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('43000000-0000-4000-8000-000000000002');
select pg_temp.connect_andy('43000000-0000-4000-8000-000000000002',repeat('B',43));
select set_config('test.p4a43_empty_conversation',atum.ensure_specialist_conversation(
  '43000000-0000-4000-8000-000000000002','andy','Andy')::text,true);
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000002','andy','life_event','normal');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000002','andy','relationship','normal');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000002','andy','concern','sensitive');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000002','andy','health','sensitive');
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '43000000-0000-4000-8000-000000000031',current_setting('test.p4a43_empty_conversation')::uuid,
  'user','43000000-0000-4000-8000-000000000002','No eligible memory yet');
select set_config('test.p4a43_empty_job',(select id::text from atum.claim_specialist_turn_job(
  '43000000-0000-4000-8000-000000000031','andy',300)),true);
select set_config('test.p4a43_empty_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.p4a43_empty_job')::uuid),true);
select is(atum.load_andy_canary_turn_context(
  current_setting('test.p4a43_empty_job')::uuid,current_setting('test.p4a43_empty_lease')::uuid)#>>'{memory,state}',
  'not_supplied','granted-empty fixture sends no memory');
select is((select outcome from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.p4a43_empty_job')::uuid),'granted_empty','host records granted empty');
select is(atum.persist_andy_canary_turn_reply(
  current_setting('test.p4a43_empty_job')::uuid,current_setting('test.p4a43_empty_lease')::uuid,
  '43000000-0000-4000-8000-000000000032','Ordinary response.','[]'::jsonb)->>'state',
  'completed','granted-empty reply completes');
select is((select metadata->'andy_memory' from atum.messages where id='43000000-0000-4000-8000-000000000032'),
  '{"v":1,"used":false,"outcome":"granted_empty"}'::jsonb,'granted-empty projection is exact');

-- Revoked and never-authorized remain byte-identical to the provider but distinct to the host UI.
insert into auth.users(id,email,created_at,updated_at) values
  ('43000000-0000-4000-8000-000000000003','p4a-render-revoked@example.test',now(),now()),
  ('43000000-0000-4000-8000-000000000004','p4a-render-denied@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('43000000-0000-4000-8000-000000000003', '43000000-0000-4000-8000-000000000004');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('43000000-0000-4000-8000-000000000003', '43000000-0000-4000-8000-000000000004');
select pg_temp.connect_andy('43000000-0000-4000-8000-000000000003',repeat('C',43));
select pg_temp.connect_andy('43000000-0000-4000-8000-000000000004',repeat('D',43));
select set_config('test.p4a43_revoked_conversation',atum.ensure_specialist_conversation(
  '43000000-0000-4000-8000-000000000003','andy','Andy')::text,true);
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000003','andy','life_event','normal');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000003','andy','relationship','normal');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000003','andy','concern','sensitive');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000003','andy','health','sensitive');
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000003','andy','relationship',null);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '43000000-0000-4000-8000-000000000041',current_setting('test.p4a43_revoked_conversation')::uuid,
  'user','43000000-0000-4000-8000-000000000003','Revoked authority');
select set_config('test.p4a43_revoked_job',(select id::text from atum.claim_specialist_turn_job(
  '43000000-0000-4000-8000-000000000041','andy',300)),true);
select set_config('test.p4a43_revoked_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.p4a43_revoked_job')::uuid),true);
select atum.load_andy_canary_turn_context(
  current_setting('test.p4a43_revoked_job')::uuid,current_setting('test.p4a43_revoked_lease')::uuid);
select is((select outcome from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.p4a43_revoked_job')::uuid),'revoked','host records revocation');
select is(atum.persist_andy_canary_turn_reply(
  current_setting('test.p4a43_revoked_job')::uuid,current_setting('test.p4a43_revoked_lease')::uuid,
  '43000000-0000-4000-8000-000000000042','No shared context.','[]'::jsonb)->>'state',
  'completed','revoked reply completes');
select is((select metadata->'andy_memory' from atum.messages where id='43000000-0000-4000-8000-000000000042'),
  '{"v":1,"used":false,"outcome":"revoked"}'::jsonb,'revoked projection is exact');

select set_config('test.p4a43_denied_conversation',atum.ensure_specialist_conversation(
  '43000000-0000-4000-8000-000000000004','andy','Andy')::text,true);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '43000000-0000-4000-8000-000000000051',current_setting('test.p4a43_denied_conversation')::uuid,
  'user','43000000-0000-4000-8000-000000000004','No authority');
select set_config('test.p4a43_denied_job',(select id::text from atum.claim_specialist_turn_job(
  '43000000-0000-4000-8000-000000000051','andy',300)),true);
select set_config('test.p4a43_denied_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.p4a43_denied_job')::uuid),true);
select atum.load_andy_canary_turn_context(
  current_setting('test.p4a43_denied_job')::uuid,current_setting('test.p4a43_denied_lease')::uuid);
select is((select outcome from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.p4a43_denied_job')::uuid),'not_authorized','host records no authorization');
select is(atum.persist_andy_canary_turn_reply(
  current_setting('test.p4a43_denied_job')::uuid,current_setting('test.p4a43_denied_lease')::uuid,
  '43000000-0000-4000-8000-000000000052','No shared context.','[]'::jsonb)->>'state',
  'completed','unauthorized reply completes');
select is((select metadata->'andy_memory' from atum.messages where id='43000000-0000-4000-8000-000000000052'),
  '{"v":1,"used":false,"outcome":"not_authorized"}'::jsonb,'unauthorized projection is exact');

-- An idempotency fallback may return a pre-existing canonical reply. A
-- conflicting projection must abort rather than overwrite host truth.
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '43000000-0000-4000-8000-000000000061',current_setting('test.p4a43_empty_conversation')::uuid,
  'user','43000000-0000-4000-8000-000000000002','Conflicting canonical projection');
select set_config('test.p4a43_conflict_job',(select id::text from atum.claim_specialist_turn_job(
  '43000000-0000-4000-8000-000000000061','andy',300)),true);
select set_config('test.p4a43_conflict_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.p4a43_conflict_job')::uuid),true);
select atum.load_andy_canary_turn_context(
  current_setting('test.p4a43_conflict_job')::uuid,current_setting('test.p4a43_conflict_lease')::uuid);
insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata,reply_to_message_id) values(
  '43000000-0000-4000-8000-000000000062',current_setting('test.p4a43_empty_conversation')::uuid,
  'specialist','andy','Existing reply with conflicting truth',jsonb_build_object(
    'turn_id','43000000-0000-4000-8000-000000000061',
    'dispatch_job_id',current_setting('test.p4a43_conflict_job'),
    'andy_memory',jsonb_build_object('v',1,'outcome','revoked','used',false)
  ),'43000000-0000-4000-8000-000000000061');
select throws_ok(format(
  'select atum.persist_andy_canary_turn_reply(%L::uuid,%L::uuid,%L::uuid,%L,%L::jsonb)',
  current_setting('test.p4a43_conflict_job'),current_setting('test.p4a43_conflict_lease'),
  '43000000-0000-4000-8000-000000000063','Must not overwrite.','[]'
),'55000','andy_reply_projection_missing','conflicting canonical projection aborts the finalizer');
select is((select metadata->'andy_memory' from atum.messages where id='43000000-0000-4000-8000-000000000062'),
  '{"v":1,"used":false,"outcome":"revoked"}'::jsonb,'abort preserves the prior projection');

-- A selected grant changing in flight cancels before any reply projection exists.
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '43000000-0000-4000-8000-000000000071',current_setting('test.p4a43_supplied_conversation')::uuid,
  'user','43000000-0000-4000-8000-000000000001','Authority changes during turn');
select set_config('test.p4a43_changed_job',(select id::text from atum.claim_specialist_turn_job(
  '43000000-0000-4000-8000-000000000071','andy',300)),true);
select set_config('test.p4a43_changed_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.p4a43_changed_job')::uuid),true);
select atum.load_andy_canary_turn_context(
  current_setting('test.p4a43_changed_job')::uuid,current_setting('test.p4a43_changed_lease')::uuid);
select atum.set_app_memory_grant('43000000-0000-4000-8000-000000000001','andy','life_event',null);
select is(atum.persist_andy_canary_turn_reply(
  current_setting('test.p4a43_changed_job')::uuid,current_setting('test.p4a43_changed_lease')::uuid,
  '43000000-0000-4000-8000-000000000072','Must be discarded.','[]'::jsonb)->>'state',
  'cancelled','changed authority cancels before projection');
select is((select count(*)::integer from atum.messages where id='43000000-0000-4000-8000-000000000072'),
  0,'cancelled finalizer publishes no reply or projection');

select * from finish();
rollback;
