begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

-- Reuse the addressed-room fixture shape from 0092: one shared Moon roster
-- member, with a distinct settled relationship for each human participant.
create function pg_temp.pr_user(n integer) returns uuid language sql immutable as $$
  select ('10100000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;
$$;

insert into auth.users(id,email,created_at,updated_at)
  values (pg_temp.pr_user(1),'participant-alice@example.test',now(),now()),
    (pg_temp.pr_user(2),'participant-bob@example.test',now(),now());
insert into atum.handles(user_id,handle,display_name)
  values (pg_temp.pr_user(1),'participant-alice','Alice'),
    (pg_temp.pr_user(2),'participant-bob','Bob');
insert into atum.contacts(owner_user_id,contact_user_id)
  values (pg_temp.pr_user(1),pg_temp.pr_user(2));
insert into atum.account_memberships(user_id,status,email_verified)
  values (pg_temp.pr_user(1),'active',true),(pg_temp.pr_user(2),'active',true);
insert into atum_private.account_membership_runtime_settings(singleton) values(true) on conflict do nothing;
insert into atum_private.group_runtime_settings(singleton) values(true) on conflict do nothing;
insert into atum_private.private_advisory_runtime_settings(singleton) values(true) on conflict do nothing;
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.group_runtime_settings set creation_enabled=true,addressing_enabled=true;
update atum_private.private_advisory_runtime_settings set enabled=true;

insert into atum.apps(id,slug,display_name,verification_tier)
  values ('00000000-0000-4000-8000-000000000002','moon','Moon','official') on conflict (id) do nothing;
insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
  manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
  values ('10100000-0000-4000-8000-000000000013','00000000-0000-4000-8000-000000000002',
    'participant-test','remote','https://moon.example',0,repeat('a',64),repeat('b',64),'approved','passed',repeat('c',64));
update atum.apps set active_version_id='10100000-0000-4000-8000-000000000013',status='active',
  room_context_profile='atum.turn-room/1',advisory_context_profile='atum.turn-advisory/1' where slug='moon';

insert into atum.app_subjects(id,app_id,user_id,subject_token) values
  ('10100000-0000-4000-8000-000000000031','00000000-0000-4000-8000-000000000002',pg_temp.pr_user(1),'ps_'||repeat('A',43)),
  ('10100000-0000-4000-8000-000000000034','00000000-0000-4000-8000-000000000002',pg_temp.pr_user(2),'ps_'||repeat('B',43));
insert into atum.app_installations(id,app_id,user_id,subject_id,link_epoch) values
  ('10100000-0000-4000-8000-000000000032','00000000-0000-4000-8000-000000000002',pg_temp.pr_user(1),'10100000-0000-4000-8000-000000000031',3),
  ('10100000-0000-4000-8000-000000000035','00000000-0000-4000-8000-000000000002',pg_temp.pr_user(2),'10100000-0000-4000-8000-000000000034',4);
insert into atum.app_account_links(id,app_id,installation_id,subject_id,established_app_version_id,
  external_account_ref,link_origin,authority_state,linked_at) values
  ('10100000-0000-4000-8000-000000000033','00000000-0000-4000-8000-000000000002',
    '10100000-0000-4000-8000-000000000032','10100000-0000-4000-8000-000000000031',
    '10100000-0000-4000-8000-000000000013',repeat('C',43),'explicit','active',now()),
  ('10100000-0000-4000-8000-000000000036','00000000-0000-4000-8000-000000000002',
    '10100000-0000-4000-8000-000000000035','10100000-0000-4000-8000-000000000034',
    '10100000-0000-4000-8000-000000000013',repeat('D',43),'explicit','active',now());

create temporary table pr_group(result jsonb);
insert into pr_group select atum.create_group_conversation(pg_temp.pr_user(1),'Participant room',array[pg_temp.pr_user(2)],gen_random_uuid());
create function pg_temp.pr_room() returns uuid language sql stable as $$
  select (result->>'conversation_id')::uuid from pr_group;
$$;
select lives_ok($$select atum.add_group_specialist(pg_temp.pr_user(1),pg_temp.pr_room(),'moon',gen_random_uuid())$$,
  'one Moon membership is admitted to the shared room');
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision) values
  ('10100000-0000-4000-8000-0000000000a1',pg_temp.pr_user(1),'Alice Helper','A',true,1),
  ('10100000-0000-4000-8000-0000000000a2',pg_temp.pr_user(2),'Bob Helper','B',true,1);

-- Alice addresses the only Moon member.  The job pins Alice's relationship;
-- the reply snapshot must use the app ID and Alice, never the roster slug.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.pr_user(1),pg_temp.pr_room(),
  '10100000-0000-4000-8000-000000000101','@Moon','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,
  null,null)->>'replayed')::boolean,false,'Alice may address her linked Moon');
create temporary table pr_alice_moon as select * from atum.claim_addressed_room_jobs(1,30);
select is((select user_id from pr_alice_moon),pg_temp.pr_user(1),'Alice job retains Alice as relationship owner');
select is((select app_id from pr_alice_moon),'00000000-0000-4000-8000-000000000002'::uuid,'Alice job retains the one Moon app ID');
select is((select invocation_installation_id from pr_alice_moon),'10100000-0000-4000-8000-000000000032'::uuid,'Alice job pins Alice relationship');
select is(atum.persist_addressed_turn_reply((select id from pr_alice_moon),(select lease_token from pr_alice_moon),
  '10100000-0000-4000-8000-000000000102','Alice Moon reply')->>'state','completed','Alice Moon reply persists');

-- Bob replies to Alice's Moon reply. Existing room semantics resolve this as
-- Bob's Moon invocation; it must never inherit Alice's provider relationship.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.pr_user(2),pg_temp.pr_room(),
  '10100000-0000-4000-8000-000000000103','For my Moon','en',null,
  '10100000-0000-4000-8000-000000000102',null)->>'replayed')::boolean,false,
  'Bob may reply to a shared Moon message');
create temporary table pr_bob_moon as select * from atum.claim_addressed_room_jobs(1,30);
select is((select user_id from pr_bob_moon),pg_temp.pr_user(2),'Bob reply resolves to Bob as relationship owner');
select is((select app_id from pr_bob_moon),'00000000-0000-4000-8000-000000000002'::uuid,'Bob job uses the same Moon app ID');
select is((select invocation_installation_id from pr_bob_moon),'10100000-0000-4000-8000-000000000035'::uuid,'Bob job pins Bob relationship rather than Alice relationship');
select is(atum.persist_addressed_turn_reply((select id from pr_bob_moon),(select lease_token from pr_bob_moon),
  '10100000-0000-4000-8000-000000000104','Bob Moon reply')->>'state','completed','Bob Moon reply persists');

select is((select metadata->'participant' from atum.messages where id='10100000-0000-4000-8000-000000000102'),
  jsonb_build_object('kind','app','id','00000000-0000-4000-8000-000000000002','owner_user_id',pg_temp.pr_user(1),
    'display_name','Moon','owner_display_name','Alice'),'Alice reply contains a flat app snapshot with Alice attribution');
select is((select metadata->'participant' from atum.messages where id='10100000-0000-4000-8000-000000000104'),
  jsonb_build_object('kind','app','id','00000000-0000-4000-8000-000000000002','owner_user_id',pg_temp.pr_user(2),
    'display_name','Moon','owner_display_name','Bob'),'Bob reply contains the same app ID with Bob attribution');
select is(atum.desktop_message_json('10100000-0000-4000-8000-000000000104')->'metadata'->'participant',
  (select metadata->'participant' from atum.messages where id='10100000-0000-4000-8000-000000000104'),
  'the flat Bob snapshot survives the desktop message projection');
select ok(not ((atum.desktop_message_json('10100000-0000-4000-8000-000000000104')->'metadata'->'participant') ?| array[
  'app_installation_id','installation_id','subject_id','link_epoch','epoch','external_account_ref']),
  'desktop projection excludes installation, subject, epoch, and provider-account fields');

-- Assistant provenance uses its hosted assistant identity and the actual owner.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.pr_user(1),pg_temp.pr_room(),
  '10100000-0000-4000-8000-000000000105','@Alice Helper','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"10100000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":13}]}'::jsonb,
  null,null)->>'replayed')::boolean,false,'Alice may address her own assistant');
create temporary table pr_assistant as select * from atum.claim_addressed_turn_jobs(pg_temp.pr_user(1),1,30);
select is(atum.persist_addressed_turn_reply((select id from pr_assistant),(select lease_token from pr_assistant),
  '10100000-0000-4000-8000-000000000106','Assistant reply')->>'state','completed','owned assistant reply persists');
select is((select metadata->'participant' from atum.messages where id='10100000-0000-4000-8000-000000000106'),
  jsonb_build_object('kind','assistant','id','10100000-0000-4000-8000-0000000000a1','owner_user_id',pg_temp.pr_user(1),
    'display_name','Alice Helper','owner_display_name','Alice'),'assistant snapshot carries the hosted assistant ID and owner');

-- The client address payload is closed: it has nowhere to submit server-owned
-- snapshot fields, and the malformed request creates no source message.
select throws_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.pr_user(1),pg_temp.pr_room(),
  '10100000-0000-4000-8000-000000000107','@Moon','en',
  '{"contract":"atum.addressed-mentions/1","participant":{"kind":"app","id":"10100000-0000-4000-8000-0000000000a2","owner_user_id":"10100000-0000-4000-8000-000000000002","display_name":"Forged"},"targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,
  null,null)$$,'22023','invalid_mention','client-supplied participant metadata is refused before source persistence');
select is((select count(*)::integer from atum.messages where id='10100000-0000-4000-8000-000000000107'),0,
  'refused participant spoof leaves no source message');
select throws_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.pr_user(2),pg_temp.pr_room(),
  '10100000-0000-4000-8000-000000000108','@Alice Helper','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"10100000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":13}]}'::jsonb,
  null,null)$$,'42501','assistant_not_addressable','Bob cannot use Alice assistant ownership as an addressed target');
select is((select count(*)::integer from atum.messages where id='10100000-0000-4000-8000-000000000108'),0,
  'foreign assistant ownership is refused before source persistence');

-- Completion is idempotent. A later mutable-label change cannot rewrite the
-- acceptance-time historical attribution.
update atum.handles set display_name='Alice renamed' where user_id=pg_temp.pr_user(1);
update atum.apps set display_name='Moon renamed' where slug='moon';
select is(atum.persist_addressed_turn_reply((select id from pr_alice_moon),(select lease_token from pr_alice_moon),
  '10100000-0000-4000-8000-000000000113','retry')->>'reply_id','10100000-0000-4000-8000-000000000102',
  'completion retry returns the original reply after mutable labels change');
select is((select metadata->'participant' from atum.messages where id='10100000-0000-4000-8000-000000000102'),
  jsonb_build_object('kind','app','id','00000000-0000-4000-8000-000000000002','owner_user_id',pg_temp.pr_user(1),
    'display_name','Moon','owner_display_name','Alice'),'retry does not rewrite historical app attribution after rename');

-- A claimed job loses authority before persistence when its pinned account link
-- becomes stale; no reply is inserted for the stale relationship.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.pr_user(2),pg_temp.pr_room(),
  '10100000-0000-4000-8000-000000000109','@Moon renamed','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":13}]}'::jsonb,
  null,null)->>'replayed')::boolean,false,'Bob can enqueue a second linked Moon turn');
create temporary table pr_stale_link as select * from atum.claim_addressed_room_jobs(1,30);
update atum.app_account_links set authority_state='unlinked',unlinked_at=clock_timestamp()
  where id='10100000-0000-4000-8000-000000000036';
select is(atum.persist_addressed_turn_reply((select id from pr_stale_link),(select lease_token from pr_stale_link),
  '10100000-0000-4000-8000-000000000110','stale reply'),null::jsonb,
  'a stale account link is refused before addressed reply persistence');
select is((select count(*)::integer from atum.messages where id='10100000-0000-4000-8000-000000000110'),0,
  'stale account-link refusal creates no reply');

-- Advisory uses the same flat snapshot path for a separately scoped owner.
create temporary table pr_advisory(result jsonb);
insert into pr_advisory select atum.create_private_advisory_conversation(pg_temp.pr_user(1),'Alice advisory',
  jsonb_build_array(jsonb_build_object('target',jsonb_build_object('type','specialist','id','moon'))),gen_random_uuid());
create function pg_temp.pr_advisory_room() returns uuid language sql stable as $$
  select (result->>'conversation_id')::uuid from pr_advisory;
$$;
insert into atum.messages(id,conversation_id,sender_type,sender_id,content,metadata)
  values ('10100000-0000-4000-8000-000000000111',pg_temp.pr_advisory_room(),'user',pg_temp.pr_user(1)::text,'Advisory question',jsonb_build_object('locale','en'));
create temporary table pr_advisory_round(result jsonb);
insert into pr_advisory_round select atum.private_advisory_enqueue_round(pg_temp.pr_user(1),pg_temp.pr_advisory_room(),
  '10100000-0000-4000-8000-000000000111',null,false);
create temporary table pr_advisory_job as select * from atum.claim_private_advisory_specialist_jobs(1,30,pg_temp.pr_user(1),pg_temp.pr_advisory_room());
select is(atum.persist_private_advisory_turn_reply((select id from pr_advisory_job),(select lease_token from pr_advisory_job),
  '10100000-0000-4000-8000-000000000112','Advisory Moon reply','[]'::jsonb)->>'state','completed',
  'advisory Moon reply persists through its owner-scoped writer');
select is((select metadata->'participant' from atum.messages where id='10100000-0000-4000-8000-000000000112'),
  jsonb_build_object('kind','app','id','00000000-0000-4000-8000-000000000002','owner_user_id',pg_temp.pr_user(1),
    'display_name','Moon renamed','owner_display_name','Alice renamed'),
  'advisory reply carries the same flat app snapshot contract');
select ok(not ((atum.desktop_message_json('10100000-0000-4000-8000-000000000112')->'metadata'->'participant') ?| array[
  'app_installation_id','installation_id','subject_id','link_epoch','epoch','external_account_ref']),
  'advisory desktop projection also excludes relationship internals');

select ok(not has_function_privilege('anon','atum.desktop_message_metadata_json(jsonb)','execute'),
  'anonymous users cannot call the authoritative metadata projection');
select ok(not has_function_privilege('authenticated','atum.persist_addressed_turn_reply(uuid,uuid,uuid,text)','execute'),
  'authenticated clients cannot author addressed snapshots');
select ok(not has_function_privilege('authenticated','atum.persist_private_advisory_turn_reply(uuid,uuid,uuid,text,jsonb)','execute'),
  'authenticated clients cannot author advisory snapshots');
select ok(not has_function_privilege('service_role','atum.desktop_message_metadata_0100_json(jsonb)','execute'),
  'the superseded metadata wrapper is not an independent service API');
select is(atum.desktop_message_metadata_json('{"participant":{"kind":"app","id":"00000000-0000-4000-8000-000000000002","display_name":"Moon"}}'),null::jsonb,
  'ownerless app snapshot is rejected as a unit');
select is(atum.desktop_message_metadata_json('{"participant":{"kind":"app","id":"00000000-0000-4000-8000-000000000002","display_name":"Moon","owner_user_id":"not-an-id"}}'),null::jsonb,
  'malformed ownership is not displayed as attribution');
select * from finish();
rollback;
