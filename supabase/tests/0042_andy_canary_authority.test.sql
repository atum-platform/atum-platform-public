begin;
create extension if not exists pgtap with schema extensions;
select plan(36);

select has_table('atum','andy_canary_memory_decisions','host memory decision truth exists');
select ok((select relrowsecurity from pg_class where oid='atum.andy_canary_memory_decisions'::regclass),'decision truth has RLS');
select ok(not has_table_privilege('authenticated','atum.andy_canary_memory_decisions','SELECT'),'browser cannot inspect host decisions');
select ok(not has_table_privilege('service_role','atum.andy_canary_memory_decisions','INSERT'),'runtime cannot forge decisions directly');
select ok(has_function_privilege('service_role','atum.load_andy_canary_turn_context(uuid,uuid)','EXECUTE'),'runtime has one preparation authority');
select ok(has_function_privilege('service_role','atum.persist_andy_canary_turn_reply(uuid,uuid,uuid,text,jsonb)','EXECUTE'),'runtime has one fenced finalizer');
select ok(not has_function_privilege('authenticated','atum.load_andy_canary_turn_context(uuid,uuid)','EXECUTE'),'browser cannot prepare provider context');
select is((select count(*)::integer from atum.andy_canary_memory_decisions),0,'migration seeds no decision');

insert into auth.users(id,email,created_at,updated_at) values
  ('42000000-0000-4000-8000-000000000001','p4a-owner@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('42000000-0000-4000-8000-000000000001');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('42000000-0000-4000-8000-000000000001');
insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,config_digest,status,
  conformance_status,conformance_evidence_digest
) values(
  '42000000-0000-4000-8000-000000000010','00000000-0000-4000-8000-000000000003',
  '0.7.6','remote',0,repeat('4',64),'approved','passed',repeat('5',64)
);
update atum.apps set active_version_id='42000000-0000-4000-8000-000000000010',
  launch_policy='linked_only',connection_required=true
where id='00000000-0000-4000-8000-000000000003';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri) values (
  '00000000-0000-4000-8000-000000000003',
  '42000000-0000-4000-8000-000000000010','https://andy.example/linked'
);
select atum.configure_app_launch_eligibility(
  '00000000-0000-4000-8000-000000000003',true,'Andy memory authority fixture',true
);
create function pg_temp.connect_andy(target_user_id uuid, external_ref text)
returns void language plpgsql as $$
declare target_claim_id uuid;
begin
  perform atum.set_app_launch_cohort_member(
    '00000000-0000-4000-8000-000000000003',target_user_id,true,'Andy memory authority fixture'
  );
  select (atum.create_app_claim(
    '00000000-0000-4000-8000-000000000003',
    '42000000-0000-4000-8000-000000000010',external_ref,
    'andy-memory-claim:' || target_user_id::text,600,'https://andy.example/linked',
    encode(extensions.digest('claim:' || target_user_id::text,'sha256'),'hex'),
    encode(extensions.digest('redeem:' || target_user_id::text,'sha256'),'hex')
  )->>'claim_id')::uuid into target_claim_id;
  perform atum.redeem_app_claim(target_claim_id,target_user_id,
    'andy-memory-redeem:' || target_user_id::text,
    encode(extensions.digest('replay:' || target_user_id::text,'sha256'),'hex')
  );
  update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
  where app_claim_lifecycle_outbox.claim_id=target_claim_id;
end;
$$;
select pg_temp.connect_andy('42000000-0000-4000-8000-000000000001',repeat('A',43));

select set_config('test.p4a_conversation',atum.ensure_specialist_conversation(
  '42000000-0000-4000-8000-000000000001','andy','Andy')::text,true);
select atum.set_app_memory_grant('42000000-0000-4000-8000-000000000001','andy','life_event','normal');
select atum.set_app_memory_grant('42000000-0000-4000-8000-000000000001','andy','relationship','normal');
select atum.set_app_memory_grant('42000000-0000-4000-8000-000000000001','andy','concern','sensitive');
select atum.set_app_memory_grant('42000000-0000-4000-8000-000000000001','andy','health','sensitive');

insert into atum.memory_entries(
  id,user_id,content,category,sensitivity,source_app_id,source_specialist,source_kind,source_date
) values
  ('42000000-0000-4000-8000-000000000020','42000000-0000-4000-8000-000000000001',
   'I have a cardiology appointment next Tuesday.','health','sensitive',
   '00000000-0000-4000-8000-000000000002','moon','user_stated','2026-08-09'),
  ('42000000-0000-4000-8000-000000000021','42000000-0000-4000-8000-000000000001',
   'I am worried about the upcoming move.','concern','sensitive',
   '00000000-0000-4000-8000-000000000002','moon','user_stated','2026-08-09');

insert into auth.users(id,email,created_at,updated_at) values
  ('42000000-0000-4000-8000-000000000002','p4a-other@example.test',now(),now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id in ('42000000-0000-4000-8000-000000000002');
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id in ('42000000-0000-4000-8000-000000000002');
select pg_temp.connect_andy('42000000-0000-4000-8000-000000000002',repeat('B',43));
select set_config('test.p4a_other_installation',(select installation_id::text
  from atum.resolve_or_create_app_installation('00000000-0000-4000-8000-000000000003',
    '42000000-0000-4000-8000-000000000002')),true);
update atum.app_memory_grants set
  installation_id=current_setting('test.p4a_other_installation')::uuid,
  subject_id=(select subject_id from atum.app_installations
    where id=current_setting('test.p4a_other_installation')::uuid)
where user_id='42000000-0000-4000-8000-000000000001'
  and app_id='00000000-0000-4000-8000-000000000003' and category='relationship';
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '42000000-0000-4000-8000-000000000025',current_setting('test.p4a_conversation')::uuid,
  'user','42000000-0000-4000-8000-000000000001','Wrong installation grant');
select set_config('test.p4a_wrong_pin_job',(select id::text from atum.claim_specialist_turn_job(
  '42000000-0000-4000-8000-000000000025','andy',300)),true);
select set_config('test.p4a_wrong_pin_context',atum.load_andy_canary_turn_context(
  current_setting('test.p4a_wrong_pin_job')::uuid,(select lease_token from atum.specialist_turn_jobs
    where id=current_setting('test.p4a_wrong_pin_job')::uuid))::text,true);
select is(current_setting('test.p4a_wrong_pin_context')::jsonb#>>'{memory,state}','not_supplied','grant pinned to another active installation discloses nothing');
select is((select outcome from atum.andy_canary_memory_decisions where job_id=current_setting('test.p4a_wrong_pin_job')::uuid),
  'not_authorized','host records a wrong installation pin as unauthorized');
update atum.app_memory_grants set installation_id=null,subject_id=null
where user_id='42000000-0000-4000-8000-000000000001'
  and app_id='00000000-0000-4000-8000-000000000003' and category='relationship';

insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '42000000-0000-4000-8000-000000000030',current_setting('test.p4a_conversation')::uuid,
  'user','42000000-0000-4000-8000-000000000001','Help me prepare');
select set_config('test.p4a_job',(select id::text from atum.claim_specialist_turn_job(
  '42000000-0000-4000-8000-000000000030','andy',300)),true);
select set_config('test.p4a_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.p4a_job')::uuid),true);
select set_config('test.p4a_context',atum.load_andy_canary_turn_context(
  current_setting('test.p4a_job')::uuid,current_setting('test.p4a_lease')::uuid)::text,true);

select ok(current_setting('test.p4a_context')::jsonb->>'subject_id' ~ '^ps_[A-Za-z0-9_-]{43}$','provider subject is opaque pairwise');
select isnt(current_setting('test.p4a_context')::jsonb->>'subject_id','42000000-0000-4000-8000-000000000001','raw owner UUID is absent');
select ok((current_setting('test.p4a_context')::jsonb->>'installation_id')::uuid is not null,'provider installation is pinned');
select is(current_setting('test.p4a_context')::jsonb#>>'{memory,state}','supplied','all-category consent supplies memory');
select is(jsonb_array_length(current_setting('test.p4a_context')::jsonb#>'{memory,entries}'),2,'only eligible entries are selected');
select is((select count(*)::integer from jsonb_array_elements(current_setting('test.p4a_context')::jsonb#>'{memory,entries}') item
  where item->>'category' in ('health','concern') and item->>'sensitivity'='sensitive'),2,'health and concern stay server-sensitive');
select ok(not (current_setting('test.p4a_context')::jsonb ? 'user_id'),'provider context has no platform identity key');
select ok((select identity_installation_id is not null and identity_subject_id is not null
  from atum.specialist_turn_jobs where id=current_setting('test.p4a_job')::uuid),'job pins the exact pair once');
select is((select outcome from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.p4a_job')::uuid and attempt=1),'supplied','host records supplied outcome');
select is((select cardinality(selected_entry_ids) from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.p4a_job')::uuid and attempt=1),2,'decision aligns selected ids');
select ok(not exists(select 1 from information_schema.columns where table_schema='atum'
  and table_name='andy_canary_memory_decisions' and column_name in ('content','memory')),'decision truth stores no content column');
select is((select count(*)::integer from atum.memory_accesses where job_id=current_setting('test.p4a_job')::uuid),2,'disclosure evidence is identity-pinned');
insert into atum.memory_entries(
  id,user_id,content,category,sensitivity,source_app_id,source_specialist,source_kind,source_date,created_at
) values('42000000-0000-4000-8000-000000000022','42000000-0000-4000-8000-000000000001',
  'This newer row must not change a duplicate preparation.','life_event','normal',
  '00000000-0000-4000-8000-000000000002','moon','user_stated','2026-08-09',now()+interval '1 day');
select is(atum.load_andy_canary_turn_context(
  current_setting('test.p4a_job')::uuid,current_setting('test.p4a_lease')::uuid),
  current_setting('test.p4a_context')::jsonb,'duplicate preparation returns the exact frozen context');

select atum.set_app_memory_grant('42000000-0000-4000-8000-000000000001','andy','relationship',null);
select set_config('test.p4a_cancel',atum.persist_andy_canary_turn_reply(
  current_setting('test.p4a_job')::uuid,current_setting('test.p4a_lease')::uuid,
  '42000000-0000-4000-8000-000000000031','This reply must be discarded.','[]'::jsonb)::text,true);
select is(current_setting('test.p4a_cancel')::jsonb->>'reason','changed_during_turn','grant change trips the named finalizer fence');
select is((select status from atum.specialist_turn_jobs where id=current_setting('test.p4a_job')::uuid),'failed','fenced job fails closed');
select is((select count(*)::integer from atum.messages where id='42000000-0000-4000-8000-000000000031'),0,'no canonical reply survives the fence');
select is((select outcome from atum.andy_canary_memory_decisions where job_id=current_setting('test.p4a_job')::uuid),'changed_during_turn','host decision records the concurrent change');

insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '42000000-0000-4000-8000-000000000035',current_setting('test.p4a_conversation')::uuid,
  'user','42000000-0000-4000-8000-000000000001','Revoked memory shape');
select set_config('test.p4a_revoked_job',(select id::text from atum.claim_specialist_turn_job(
  '42000000-0000-4000-8000-000000000035','andy',300)),true);
select set_config('test.p4a_revoked_context',atum.load_andy_canary_turn_context(
  current_setting('test.p4a_revoked_job')::uuid,(select lease_token from atum.specialist_turn_jobs
    where id=current_setting('test.p4a_revoked_job')::uuid))::text,true);
delete from atum.app_memory_grants where user_id='42000000-0000-4000-8000-000000000001'
  and app_id='00000000-0000-4000-8000-000000000003' and category='relationship';
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '42000000-0000-4000-8000-000000000036',current_setting('test.p4a_conversation')::uuid,
  'user','42000000-0000-4000-8000-000000000001','Unauthorized memory shape');
select set_config('test.p4a_denied_job',(select id::text from atum.claim_specialist_turn_job(
  '42000000-0000-4000-8000-000000000036','andy',300)),true);
select set_config('test.p4a_denied_context',atum.load_andy_canary_turn_context(
  current_setting('test.p4a_denied_job')::uuid,(select lease_token from atum.specialist_turn_jobs
    where id=current_setting('test.p4a_denied_job')::uuid))::text,true);
select is((current_setting('test.p4a_revoked_context')::jsonb->'memory')-'context_id',
  (current_setting('test.p4a_denied_context')::jsonb->'memory')-'context_id',
  'revoked and unauthorized provider memory bytes are identical after turn correlation');
select is((select outcome from atum.andy_canary_memory_decisions where job_id=current_setting('test.p4a_revoked_job')::uuid),
  'revoked','host alone retains the revoked reason');
select is((select outcome from atum.andy_canary_memory_decisions where job_id=current_setting('test.p4a_denied_job')::uuid),
  'not_authorized','host alone retains the unauthorized reason');

select atum.set_app_memory_grant('42000000-0000-4000-8000-000000000001','andy','relationship','normal');
insert into atum.memory_entries(
  id,user_id,content,category,sensitivity,source_app_id,source_specialist,source_kind,source_date,created_at
)
select gen_random_uuid(),'42000000-0000-4000-8000-000000000001',
  'Bounded life event ' || sequence_number,'life_event','normal',
  '00000000-0000-4000-8000-000000000002','moon','user_stated','2026-08-09',
  now()+make_interval(secs=>sequence_number)
from generate_series(1,10) sequence_number;
insert into atum.memory_entries(
  id,user_id,content,category,sensitivity,source_app_id,source_specialist,source_kind,source_date,created_at
) values(gen_random_uuid(),'42000000-0000-4000-8000-000000000001',repeat('x',17000),
  'life_event','normal','00000000-0000-4000-8000-000000000002','moon','user_stated',
  '2026-08-09',now()+interval '20 seconds');
insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '42000000-0000-4000-8000-000000000040',current_setting('test.p4a_conversation')::uuid,
  'user','42000000-0000-4000-8000-000000000001','Second turn');
select set_config('test.p4a_job2',(select id::text from atum.claim_specialist_turn_job(
  '42000000-0000-4000-8000-000000000040','andy',300)),true);
select set_config('test.p4a_lease2',(select lease_token::text from atum.specialist_turn_jobs where id=current_setting('test.p4a_job2')::uuid),true);
select set_config('test.p4a_bounded_context',atum.load_andy_canary_turn_context(
  current_setting('test.p4a_job2')::uuid,current_setting('test.p4a_lease2')::uuid)::text,true);
select is(jsonb_array_length(current_setting('test.p4a_bounded_context')::jsonb#>'{memory,entries}'),8,'provider selection is capped at eight entries');
select ok(octet_length(convert_to((current_setting('test.p4a_bounded_context')::jsonb#>'{memory,entries}')::text,'UTF8'))<=16384,'provider selection is capped at 16 KiB');
select set_config('test.p4a_installation',(select identity_installation_id::text from atum.specialist_turn_jobs where id=current_setting('test.p4a_job2')::uuid),true);
update atum.app_installations set status='revoked',revoked_at=now() where id=current_setting('test.p4a_installation')::uuid;
select is(atum.persist_andy_canary_turn_reply(
  current_setting('test.p4a_job2')::uuid,current_setting('test.p4a_lease2')::uuid,
  '42000000-0000-4000-8000-000000000041','Also discarded.','[]'::jsonb)->>'reason',
  'changed_during_turn','installation removal in flight rejects the reply');
select is((select status from atum.app_installations where id=current_setting('test.p4a_installation')::uuid),'revoked','finalizer never revives a revoked installation');

select throws_ok(format($sql$insert into atum.messages(id,conversation_id,sender_type,sender_id,content) values(
  '42000000-0000-4000-8000-000000000050',%L::uuid,
  'user','42000000-0000-4000-8000-000000000001','Third turn')$sql$,
  current_setting('test.p4a_conversation')),
  '40001','app_connection_unavailable','revoked installation blocks new private-turn admission');
select is((select status from atum.app_installations where id=current_setting('test.p4a_installation')::uuid),
  'revoked','admission refusal does not reactivate a revoked installation');

select * from finish();
rollback;
