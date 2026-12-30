begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

select ok(has_function_privilege('service_role',
  'atum.load_app_memory_turn_context(uuid,uuid,text[])','EXECUTE'),
  'only the service boundary can prepare registered-app memory');
select ok(not has_function_privilege('authenticated',
  'atum.load_app_memory_turn_context(uuid,uuid,text[])','EXECUTE'),
  'a browser cannot select provider memory or categories');
select ok(not has_table_privilege('service_role',
  'atum.andy_canary_memory_decisions','INSERT'),
  'the runtime cannot forge the shared decision ledger');
select ok(not has_function_privilege('service_role',
  'atum.load_legacy_andy_canary_turn_context(uuid,uuid)','EXECUTE'),
  'renamed legacy implementation is reachable only through its compatibility adapter');
select throws_ok(
  $$select atum.load_app_memory_turn_context(gen_random_uuid(),gen_random_uuid(),array['not-a-category'])$$,
  '22023','invalid_app_memory_categories','unknown reviewed categories fail closed before any job read'
);
select throws_ok(
  $$select atum.load_app_memory_turn_context(gen_random_uuid(),gen_random_uuid(),array['fact','fact'])$$,
  '22023','invalid_app_memory_categories','duplicate reviewed categories fail closed'
);
select throws_ok(
  $$select atum.load_app_memory_turn_context(gen_random_uuid(),gen_random_uuid(),array['fact',null]::text[])$$,
  '22023','invalid_app_memory_categories','NULL category elements fail closed'
);

insert into atum.apps(id,slug,display_name,verification_tier)
values ('b1160000-0000-4000-8000-000000000010','river','River','verified');
insert into atum.app_versions(
  id,app_id,version,runtime_kind,protocol_version,manifest_digest,config_digest,
  status,conformance_status,conformance_evidence_digest
) values (
  'b1160000-0000-4000-8000-000000000011',
  'b1160000-0000-4000-8000-000000000010','1.0.0','internal',2,repeat('a',64),repeat('b',64),
  'approved','passed',repeat('c',64)
);
update atum.apps
set active_version_id='b1160000-0000-4000-8000-000000000011',status='active',
    launch_policy='linked_only',connection_required=true
where id='b1160000-0000-4000-8000-000000000010';
insert into atum.app_claim_return_uris(app_id,app_version_id,return_uri)
values ('b1160000-0000-4000-8000-000000000010',
  'b1160000-0000-4000-8000-000000000011','https://river.example/linked');
select atum.configure_app_launch_eligibility(
  'b1160000-0000-4000-8000-000000000010',true,'registered memory fixture',true
);

insert into auth.users(id,email,email_confirmed_at,created_at,updated_at) values
  ('b1160000-0000-4000-8000-000000000001','river-owner@example.test',now(),now(),now()),
  ('b1160000-0000-4000-8000-000000000002','river-other@example.test',now(),now(),now());
select atum.ensure_account_membership(id,extensions.digest(id::text,'sha256'),null,1)
from auth.users where id in (
  'b1160000-0000-4000-8000-000000000001',
  'b1160000-0000-4000-8000-000000000002'
);
select atum.set_app_launch_cohort_member(
  'b1160000-0000-4000-8000-000000000010',id,true,'registered memory fixture'
) from auth.users where id in (
  'b1160000-0000-4000-8000-000000000001',
  'b1160000-0000-4000-8000-000000000002'
);

select set_config('test.river_claim_one',(atum.create_app_claim(
  'b1160000-0000-4000-8000-000000000010','b1160000-0000-4000-8000-000000000011',
  repeat('R',43),'river-create-one',600,'https://river.example/linked',repeat('1',64),repeat('2',64)
)->>'claim_id'),true);
select atum.redeem_app_claim(current_setting('test.river_claim_one')::uuid,
  'b1160000-0000-4000-8000-000000000001','river-redeem-one',repeat('3',64));
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
where claim_id=current_setting('test.river_claim_one')::uuid;

select set_config('test.river_claim_two',(atum.create_app_claim(
  'b1160000-0000-4000-8000-000000000010','b1160000-0000-4000-8000-000000000011',
  repeat('S',43),'river-create-two',600,'https://river.example/linked',repeat('4',64),repeat('5',64)
)->>'claim_id'),true);
select atum.redeem_app_claim(current_setting('test.river_claim_two')::uuid,
  'b1160000-0000-4000-8000-000000000002','river-redeem-two',repeat('6',64));
update atum.app_claim_lifecycle_outbox set delivered_at=clock_timestamp()
where claim_id=current_setting('test.river_claim_two')::uuid;

select is((select atum.app_connection_state(
  'b1160000-0000-4000-8000-000000000001','b1160000-0000-4000-8000-000000000010'
) ->> 'readiness'),'ready','owner uses a ready existing linked installation');
select isnt((select atum.app_connection_state(
  'b1160000-0000-4000-8000-000000000001','b1160000-0000-4000-8000-000000000010'
) ->> 'installation_id'),(
  select atum.app_connection_state(
    'b1160000-0000-4000-8000-000000000002','b1160000-0000-4000-8000-000000000010'
  ) ->> 'installation_id'),'two owners retain distinct linked installations');

select atum.set_app_memory_grant(
  'b1160000-0000-4000-8000-000000000001','river','fact','normal'
);
select atum.set_app_memory_grant(
  'b1160000-0000-4000-8000-000000000001','river','health','sensitive'
);
insert into atum.memory_entries(
  id,user_id,content,category,sensitivity,source_app_id,source_specialist,source_kind,source_date
) values
  ('b1160000-0000-4000-8000-000000000020','b1160000-0000-4000-8000-000000000001',
   'Owner fact','fact','normal','00000000-0000-4000-8000-000000000001','troly','user_stated','2026-09-09'),
  ('b1160000-0000-4000-8000-000000000021','b1160000-0000-4000-8000-000000000001',
   'Owner health','health','sensitive','00000000-0000-4000-8000-000000000001','troly','user_stated','2026-09-09');

insert into atum.conversations(id,user_id,specialist,kind)
values ('b1160000-0000-4000-8000-000000000030',
  'b1160000-0000-4000-8000-000000000001','river','specialist');
insert into atum.conversation_participants(conversation_id,participant_type,user_id,specialist,display_name)
values
  ('b1160000-0000-4000-8000-000000000030','user','b1160000-0000-4000-8000-000000000001',null,'Owner'),
  ('b1160000-0000-4000-8000-000000000030','specialist',null,'river','River');
insert into atum.messages(id,conversation_id,sender_type,sender_id,content)
values ('b1160000-0000-4000-8000-000000000031',
  'b1160000-0000-4000-8000-000000000030','user',
  'b1160000-0000-4000-8000-000000000001','Show approved memory only');
select set_config('test.river_job',(select id::text from atum.claim_specialist_turn_job(
  'b1160000-0000-4000-8000-000000000031','river',300)),true);
select set_config('test.river_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.river_job')::uuid),true);
select set_config('test.river_context',atum.load_app_memory_turn_context(
  current_setting('test.river_job')::uuid,current_setting('test.river_lease')::uuid,array['fact']
)::text,true);
select is(current_setting('test.river_context')::jsonb#>>'{memory,state}','supplied',
  'all declared categories are granted and bounded memory is supplied');
select is(jsonb_array_length(current_setting('test.river_context')::jsonb#>'{memory,entries}'),1,
  'reviewed category restriction excludes other consented categories');
select is(current_setting('test.river_context')::jsonb#>>'{memory,entries,0,entry_id}',
  'b1160000-0000-4000-8000-000000000020','only the declared fact is disclosed');
select is((select context_policy from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.river_job')::uuid),'owner_only',
  'private memory decision records owner_only context policy');
select is((select allowed_categories from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.river_job')::uuid),array['fact']::atum.memory_category[],
  'decision freezes the reviewed category restriction');
select is(atum.load_app_memory_turn_context(
  current_setting('test.river_job')::uuid,current_setting('test.river_lease')::uuid,array['fact']
),current_setting('test.river_context')::jsonb,'duplicate preparation replays exact frozen bytes');
select throws_ok(format('select atum.load_app_memory_turn_context(%L::uuid,%L::uuid,array[''health''])',
  current_setting('test.river_job'),current_setting('test.river_lease')),
  '55000','app_memory_categories_changed','duplicate preparation cannot change the reviewed category restriction');
select is(atum.persist_app_memory_turn_reply(
  current_setting('test.river_job')::uuid,current_setting('test.river_lease')::uuid,
  'b1160000-0000-4000-8000-000000000032','River reply','[]'::jsonb)->>'state','completed',
  'fenced generic finalizer completes the direct owner turn');
select is((select metadata#>>'{provider_memory,outcome}' from atum.messages
  where id='b1160000-0000-4000-8000-000000000032'),'supplied',
  'generic reply receives only the content-free provider_memory projection');

insert into atum.messages(id,conversation_id,sender_type,sender_id,content)
values ('b1160000-0000-4000-8000-000000000040',
  'b1160000-0000-4000-8000-000000000030','user',
  'b1160000-0000-4000-8000-000000000001','Fence a revocation');
select set_config('test.river_revoked_job',(select id::text from atum.claim_specialist_turn_job(
  'b1160000-0000-4000-8000-000000000040','river',300)),true);
select set_config('test.river_revoked_lease',(select lease_token::text from atum.specialist_turn_jobs
  where id=current_setting('test.river_revoked_job')::uuid),true);
select atum.load_app_memory_turn_context(
  current_setting('test.river_revoked_job')::uuid,current_setting('test.river_revoked_lease')::uuid,array['fact']
);
select atum.set_app_memory_grant(
  'b1160000-0000-4000-8000-000000000001','river','fact',null
);
select is(atum.persist_app_memory_turn_reply(
  current_setting('test.river_revoked_job')::uuid,current_setting('test.river_revoked_lease')::uuid,
  'b1160000-0000-4000-8000-000000000041','Must not persist','[]'::jsonb)->>'reason',
  'changed_during_turn','consent revocation fences the reply');
select is((select count(*)::integer from atum.messages
  where id='b1160000-0000-4000-8000-000000000041'),0,
  'revoked in-flight memory leaves no provider reply');

insert into atum.messages(id,conversation_id,sender_type,sender_id,content)
values ('b1160000-0000-4000-8000-000000000050',
  'b1160000-0000-4000-8000-000000000030','user',
  'b1160000-0000-4000-8000-000000000001','Do not partially disclose');
select set_config('test.river_partial_job',(select id::text from atum.claim_specialist_turn_job(
  'b1160000-0000-4000-8000-000000000050','river',300)),true);
select is(atum.load_app_memory_turn_context(
  current_setting('test.river_partial_job')::uuid,
  (select lease_token from atum.specialist_turn_jobs
    where id=current_setting('test.river_partial_job')::uuid),array['fact','health']
)#>>'{memory,state}','not_supplied',
  'a missing declared category never partially discloses the still-granted category');
select is((select cardinality(selected_entry_ids) from atum.andy_canary_memory_decisions
  where job_id=current_setting('test.river_partial_job')::uuid),0,
  'all-category denial records no disclosed entry ids');

select is(atum.desktop_message_metadata_json('{"provider_memory":{"v":1,"outcome":"supplied","used":true,"entries":["private text"],"subject_id":"private-id"},"hidden":"secret"}'::jsonb),
  '{"provider_memory":{"v":1,"outcome":"supplied","used":true}}'::jsonb,
  'desktop projection exposes the generic receipt without memory content or identity');
select * from finish();
rollback;
