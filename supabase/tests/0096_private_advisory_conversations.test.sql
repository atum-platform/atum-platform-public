begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function pg_temp.pa_user(n integer) returns uuid language sql immutable as $$
  select ('94000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
$$;
insert into auth.users(id,email,created_at,updated_at) values
  (pg_temp.pa_user(1),'pa-owner@example.test',now(),now()),(pg_temp.pa_user(2),'pa-other@example.test',now(),now());
insert into atum.handles(user_id,handle,display_name) values
  (pg_temp.pa_user(1),'pa-owner','PA Owner'),(pg_temp.pa_user(2),'pa-other','PA Other');
insert into atum.account_memberships(user_id,status,email_verified) values
  (pg_temp.pa_user(1),'active',true),(pg_temp.pa_user(2),'active',true);
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.private_advisory_runtime_settings set enabled=true;
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision) values
  ('94000000-0000-4000-8000-000000000010',pg_temp.pa_user(1),'Advisor A','A',true,1),
  ('94000000-0000-4000-8000-000000000011',pg_temp.pa_user(1),'Advisor B','B',false,1),
  ('94000000-0000-4000-8000-000000000012',pg_temp.pa_user(2),'Foreign','F',true,1);

create temporary table pa_created(result jsonb);
insert into pa_created select atum.create_private_advisory_conversation(pg_temp.pa_user(1),'Private',jsonb_build_array(
  jsonb_build_object('target',jsonb_build_object('type','assistant','id','94000000-0000-4000-8000-000000000010')),
  jsonb_build_object('target',jsonb_build_object('type','assistant','id','94000000-0000-4000-8000-000000000011'))),gen_random_uuid());
create function pg_temp.pa_room() returns uuid language sql stable as $$ select (result->>'conversation_id')::uuid from pa_created $$;
select is((select count(*)::integer from atum.conversation_participants where conversation_id=pg_temp.pa_room() and participant_type='user'),1,'private room has exactly one human');
select is((select count(*)::integer from atum.private_advisory_advisors where conversation_id=pg_temp.pa_room() and removed_at is null),2,'private room retains both owned advisors');
select throws_ok($$insert into atum.conversation_participants(conversation_id,participant_type,user_id,display_name,role) values(pg_temp.pa_room(),'user',pg_temp.pa_user(2),'PA Other','member')$$,'42501','private_advisory_human_roster_immutable','second human is rejected');
select throws_ok($$select atum.create_private_advisory_conversation(pg_temp.pa_user(1),'Bad',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','assistant','id','94000000-0000-4000-8000-000000000012'))),gen_random_uuid())$$,'55000','advisor_unavailable','foreign assistant is rejected');

create temporary table pa_sent(result jsonb);
insert into pa_sent select atum.desktop_send_private_advisory_message(pg_temp.pa_user(1),pg_temp.pa_room(),
  '94000000-0000-4000-8000-000000000020','Question','en',null,repeat('d',64),null);
select ok((select result->>'round_id' from pa_sent) is not null,'atomic private send creates its durable round');
create function pg_temp.pa_source() returns uuid language sql stable as $$ select (result#>>'{message,id}')::uuid from pa_sent $$;
create temporary table pa_round(result jsonb);
insert into pa_round select atum.private_advisory_enqueue_round(pg_temp.pa_user(1),pg_temp.pa_room(),pg_temp.pa_source(),null,false);
select is((select count(*)::integer from atum.private_advisory_turn_jobs where round_id=(select (result->>'round_id')::uuid from pa_round)),2,'one durable serial job per advisor slot');
create temporary table pa_first as select * from atum.claim_private_advisory_owner_job(pg_temp.pa_user(1),30);
select is((select slot from pa_first),1,'first advisory slot is claimed first');
update atum.private_advisory_turn_jobs set lease_expires_at=clock_timestamp()-interval '1 second' where id=(select id from pa_first);
select lives_ok($$select atum.claim_private_advisory_owner_job(pg_temp.pa_user(1),30)$$,'expired running job is reclaimed');
select is((select attempts from atum.private_advisory_turn_jobs where id=(select id from pa_first)),2,'reclaimed job consumes a bounded retry attempt');

-- Complete the reclaimed first slot. The second slot must receive the prior
-- attributed reply in its preflight projection, never a provider memory blob.
create temporary table pa_completion(result jsonb);
insert into pa_completion select atum.persist_private_advisory_turn_reply(
  (select id from pa_first),(select lease_token from atum.private_advisory_turn_jobs where id=(select id from pa_first)),
  '94000000-0000-4000-8000-000000000021',repeat('A',30000),'[]'::jsonb);
select is((select result->>'state' from pa_completion),'completed','first slot persists canonically');
create function pg_temp.pa_reply() returns uuid language sql stable as $$ select (result->>'reply_id')::uuid from pa_completion $$;
-- These are separate production turns, so give the fixture that same strict
-- chronology after both inserts. Their transaction-stable defaults otherwise
-- tie, and the source has a generated id while the reply id is fixed; the
-- production query's deterministic id tie-break may validly put either last.
update atum.messages set created_at=case id
  when pg_temp.pa_source() then '2026-09-06 00:00:00+00'::timestamptz
  else '2026-09-06 00:00:01+00'::timestamptz end
where id in (pg_temp.pa_source(),pg_temp.pa_reply());
select is((select char_length(content) from atum.messages where id=pg_temp.pa_reply()),30000,
  'canonical provider reply retains its full 30k text');
create temporary table pa_second as select * from atum.claim_private_advisory_owner_job(pg_temp.pa_user(1),30);
select is((select slot from pa_second),2,'second slot does not run before the first is completed');
create function pg_temp.pa_second_context() returns jsonb language sql stable as $$
  select atum.preflight_private_advisory_turn_job((select id from pa_second),(select lease_token from pa_second))->'context'
$$;
select ok((pg_temp.pa_second_context()->'messages') @>
  jsonb_build_array(jsonb_build_object('id',pg_temp.pa_reply())),'second slot preflight includes the prior committed reply');
select is((select char_length(value->>'text') from jsonb_array_elements(pg_temp.pa_second_context()->'messages') value where value->>'id'=pg_temp.pa_reply()::text),20000,
  'next preflight bounds a persisted 30k reply to the advisory message maximum');
select is((select right(value->>'text',12) from jsonb_array_elements(pg_temp.pa_second_context()->'messages') value where value->>'id'=pg_temp.pa_reply()::text),E'\n[truncated]',
  'next preflight marks bounded provider text explicitly');
select is((atum.preflight_private_advisory_turn_job((select id from pa_second),(select lease_token from pa_second))->'context'->'watermark'),
  jsonb_build_object('sequence',2,'message_id',pg_temp.pa_reply()),'preflight watermark is the strict sequence/message_id pair');
select ok((atum.preflight_private_advisory_turn_job((select id from pa_second),(select lease_token from pa_second))->'context') @>
  jsonb_build_object('mode','private_advisory','conversation_id',pg_temp.pa_room(),'audience_revision',1,
    'advisor',jsonb_build_object('kind','assistant','id','94000000-0000-4000-8000-000000000011')),
  'preflight context carries its explicit owner-assistant scope');
select is((atum.desktop_private_advisory_owner_context(pg_temp.pa_user(1),pg_temp.pa_room(),'94000000-0000-4000-8000-000000000011')->'advisor'),
  jsonb_build_object('kind','assistant','id','94000000-0000-4000-8000-000000000011'),'owner context is target-scoped to an active room advisor');
select ok(atum.desktop_private_advisory_owner_context(pg_temp.pa_user(1),pg_temp.pa_room(),'94000000-0000-4000-8000-000000000011') @>
  jsonb_build_object('mode','private_advisory','conversation_id',pg_temp.pa_room(),'audience_revision',1,
    'watermark',jsonb_build_object('sequence',2,'message_id',pg_temp.pa_reply())),
  'owner context carries the strict meeting scope and watermark');
create function pg_temp.pa_owner_context() returns jsonb language sql stable as $$
  select atum.desktop_private_advisory_owner_context(pg_temp.pa_user(1),pg_temp.pa_room(),'94000000-0000-4000-8000-000000000011')
$$;
select is((select char_length(value->>'text') from jsonb_array_elements(pg_temp.pa_owner_context()->'messages') value where value->>'id'=pg_temp.pa_reply()::text),20000,
  'owner refresh bounds a persisted 30k reply to the advisory message maximum');
select is((select right(value->>'text',12) from jsonb_array_elements(pg_temp.pa_owner_context()->'messages') value where value->>'id'=pg_temp.pa_reply()::text),E'\n[truncated]',
  'owner refresh marks bounded provider text explicitly');
select is(atum.desktop_private_advisory_owner_context(pg_temp.pa_user(1),pg_temp.pa_room(),'94000000-0000-4000-8000-000000000012'),null::jsonb,
  'owner context refuses an assistant not retained in the active advisory roster');

-- Stop is fenced to the current round and Continue creates one fresh pass.
select lives_ok($$select atum.private_advisory_control_round(pg_temp.pa_user(1),pg_temp.pa_room(),'stop',
  (select (result->>'round_id')::uuid from pa_round),1,gen_random_uuid())$$,'Stop cancels the expected current round');
create temporary table pa_continue(result jsonb);
insert into pa_continue select atum.private_advisory_control_round(pg_temp.pa_user(1),pg_temp.pa_room(),'continue',
  (select (result->>'round_id')::uuid from pa_round),1,gen_random_uuid());
select is((select status from atum.private_advisory_rounds where id=(select (result->>'round_id')::uuid from pa_continue)),'running','Continue creates a new running pass');
select throws_ok($$select atum.private_advisory_control_round(pg_temp.pa_user(1),pg_temp.pa_room(),'stop',
  (select (result->>'round_id')::uuid from pa_round),1,gen_random_uuid())$$,'40001','round_conflict','a stale Stop cannot cancel the newer Continue pass');

-- Edit invalidates the provider snapshot. Removing an advisor changes the
-- audience and makes a previously claimed slot fail its late preflight.
create temporary table pa_edit_inflight as select * from atum.claim_private_advisory_owner_job(pg_temp.pa_user(1),30);
update atum.messages set content='Question revised',version=2 where id=pg_temp.pa_source();
select is((select status from atum.private_advisory_turn_jobs where id=(select id from pa_edit_inflight)),'cancelled',
  'editing a source fence cancels the in-flight frozen turn');
select is(atum.persist_private_advisory_turn_reply((select id from pa_edit_inflight),(select lease_token from pa_edit_inflight),
  '94000000-0000-4000-8000-000000000022','stale reply','[]'::jsonb),null::jsonb,
  'a source edit denies late publish from the cancelled frozen turn');
create temporary table pa_changed as select * from atum.claim_private_advisory_owner_job(pg_temp.pa_user(1),30);
select ok((atum.preflight_private_advisory_turn_job((select id from pa_changed),(select lease_token from pa_changed))->'context'->'invalidations') @>
  jsonb_build_array(jsonb_build_object('message_id',pg_temp.pa_source(),'version',1,'kind','superseded')),'edit reaches the next provider projection as an invalidation');
select lives_ok($$select atum.private_advisory_mutate_advisor(pg_temp.pa_user(1),pg_temp.pa_room(),'remove',
  jsonb_build_object('type','assistant','id','94000000-0000-4000-8000-000000000011'),1,gen_random_uuid())$$,'owner may remove one advisor while one remains');
select is(atum.preflight_private_advisory_turn_job((select id from pa_changed),(select lease_token from pa_changed)),null,'audience change denies late publication from a claimed slot');
select is((select audience_revision::integer from atum.conversations where id=pg_temp.pa_room()),2,'advisor removal advances audience revision');

-- Recall is a terminal source fence even for a job that was already claimed.
update atum.messages set recalled_at=clock_timestamp(),version=3 where id=pg_temp.pa_source();
select is((select last_error_code from atum.private_advisory_turn_jobs where id=(select id from pa_changed)),'audience_changed','audience fence is retained after a later recall');
create temporary table pa_threaded_send(result jsonb);
insert into pa_threaded_send select atum.desktop_send_private_advisory_message(pg_temp.pa_user(1),pg_temp.pa_room(),
  '94000000-0000-4000-8000-000000000023','Follow-up','en',pg_temp.pa_reply(),repeat('e',64),null);
select is((select (result#>>'{message,reply_to_message_id}')::uuid from pa_threaded_send),pg_temp.pa_reply(),
  'atomic advisory send preserves an ordinary same-room reply target');

-- A settled specialist link is rechecked after claim. A later unlink blocks
-- publication rather than allowing the old provider authority to continue.
insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
  values ('94000000-0000-4000-8000-000000000061','00000000-0000-4000-8000-000000000002','pa-test','remote','https://moon.example',0,repeat('a',64),repeat('b',64),'approved','passed',repeat('c',64));
update atum.apps set active_version_id='94000000-0000-4000-8000-000000000061',status='active',advisory_context_profile='atum.turn-advisory/1' where slug='moon';
insert into atum.app_subjects(id,app_id,user_id,subject_token) values ('94000000-0000-4000-8000-000000000062','00000000-0000-4000-8000-000000000002',pg_temp.pa_user(1),'ps_'||repeat('A',43));
insert into atum.app_installations(id,app_id,user_id,subject_id,link_epoch) values ('94000000-0000-4000-8000-000000000063','00000000-0000-4000-8000-000000000002',pg_temp.pa_user(1),'94000000-0000-4000-8000-000000000062',1);
insert into atum.app_account_links(id,app_id,installation_id,subject_id,established_app_version_id,external_account_ref,link_origin,authority_state,linked_at) values ('94000000-0000-4000-8000-000000000064','00000000-0000-4000-8000-000000000002','94000000-0000-4000-8000-000000000063','94000000-0000-4000-8000-000000000062','94000000-0000-4000-8000-000000000061',repeat('B',43),'explicit','active',now());
create temporary table pa_moon(result jsonb);
insert into pa_moon select atum.create_private_advisory_conversation(pg_temp.pa_user(1),'Moon private',jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','specialist','id','moon'))),gen_random_uuid());
insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata) values ('94000000-0000-4000-8000-000000000065',(select (result->>'conversation_id')::uuid from pa_moon),'user',pg_temp.pa_user(1)::text,'Moon question',jsonb_build_object('locale','en'));
create temporary table pa_moon_round(result jsonb);
insert into pa_moon_round select atum.private_advisory_enqueue_round(pg_temp.pa_user(1),(select (result->>'conversation_id')::uuid from pa_moon),'94000000-0000-4000-8000-000000000065',null,false);
select has_function('atum','claim_private_advisory_specialist_jobs',array['integer','integer','uuid','uuid'],
  'specialist claims expose the optional owner/conversation immediate-drain scope');
create temporary table pa_moon_job as select * from atum.claim_private_advisory_specialist_jobs(1,30,pg_temp.pa_user(1),(select (result->>'conversation_id')::uuid from pa_moon));
select is((select conversation_id from pa_moon_job),(select (result->>'conversation_id')::uuid from pa_moon),
  'scoped specialist claim remains in the requested private conversation');
select is((select invocation_app_version_id from atum.private_advisory_turn_jobs where id=(select id from pa_moon_job)),
  '94000000-0000-4000-8000-000000000061'::uuid,'private app job pins its approved version at admission');
select throws_ok($$update atum.private_advisory_turn_jobs set invocation_app_version_id=null where id=(select id from pa_moon_job)$$,
  '22023','private_advisory_version_is_immutable','an admitted private job cannot be retargeted or unpinned');
create temporary table pa_moon_completion(result jsonb);
insert into pa_moon_completion select atum.persist_private_advisory_turn_reply((select id from pa_moon_job),(select lease_token from pa_moon_job),
  '94000000-0000-4000-8000-000000000067',repeat('B',21000),'[]'::jsonb);
select is((select char_length(content) from atum.messages where id='94000000-0000-4000-8000-000000000067'),21000,
  'canonical specialist reply retains its full 21k text');
create function pg_temp.pa_provider_context() returns jsonb language sql stable as $$
  select atum.read_private_advisory_context('00000000-0000-4000-8000-000000000002',(select (result->>'conversation_id')::uuid from pa_moon),
    'ps_'||repeat('A',43),'94000000-0000-4000-8000-000000000063',1)
$$;
select is((select char_length(value->>'text') from jsonb_array_elements(pg_temp.pa_provider_context()->'messages') value
  where value->>'id'='94000000-0000-4000-8000-000000000067'),20000,'provider refresh bounds the persisted 21k reply');
select is((select right(value->>'text',12) from jsonb_array_elements(pg_temp.pa_provider_context()->'messages') value
  where value->>'id'='94000000-0000-4000-8000-000000000067'),E'\n[truncated]','provider refresh retains the explicit truncation marker');
select is(pg_temp.pa_provider_context()->'watermark',jsonb_build_object('sequence',2,'message_id','94000000-0000-4000-8000-000000000067'),
  'provider refresh watermark strictly identifies the final bounded message');
insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata) values
  ('94000000-0000-4000-8000-000000000066',(select (result->>'conversation_id')::uuid from pa_moon),'user',pg_temp.pa_user(1)::text,'Moon follow-up',jsonb_build_object('locale','en'));
create temporary table pa_moon_late_round(result jsonb);
insert into pa_moon_late_round select atum.private_advisory_enqueue_round(pg_temp.pa_user(1),(select (result->>'conversation_id')::uuid from pa_moon),'94000000-0000-4000-8000-000000000066',null,false);
create temporary table pa_moon_late_job as select * from atum.claim_private_advisory_specialist_jobs(1,30,pg_temp.pa_user(1),(select (result->>'conversation_id')::uuid from pa_moon));
-- Changing an active version while a reply is in flight must roll back the
-- message insert and completion in the same transaction.
insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
  values ('94000000-0000-4000-8000-000000000068','00000000-0000-4000-8000-000000000002','pa-next','remote','https://moon.example',0,repeat('d',64),repeat('e',64),'approved','passed',repeat('f',64));
update atum.apps set active_version_id='94000000-0000-4000-8000-000000000068' where slug='moon';
select throws_ok($$select atum.persist_private_advisory_turn_reply((select id from pa_moon_late_job),(select lease_token from pa_moon_late_job),
  '94000000-0000-4000-8000-000000000069','Stale version reply','[]'::jsonb)$$,
  '55000','private_advisory_version_changed','version withdrawal blocks in-flight private publication');
select is((select count(*)::integer from atum.messages where id='94000000-0000-4000-8000-000000000069'),0,
  'rejected private completion leaves no reply or partial side effect');
select is((select status from atum.private_advisory_turn_jobs where id=(select id from pa_moon_late_job)),'running',
  'rejected completion does not consume the active lease');
update atum.apps set active_version_id='94000000-0000-4000-8000-000000000061' where slug='moon';
update atum.app_account_links set authority_state='unlinked',unlinked_at=clock_timestamp() where id='94000000-0000-4000-8000-000000000064';
select is(atum.preflight_private_advisory_turn_job((select id from pa_moon_late_job),(select lease_token from pa_moon_late_job)),null,'specialist unlink denies late claimed publication');
select * from finish();
rollback;
