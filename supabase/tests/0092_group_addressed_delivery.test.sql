begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

-- The fixture uses the public group and link ledgers rather than constructing
-- addressed rows.  Moon has a settled pairwise link; Andy is intentionally an
-- active registered app without the room protocol profile.
create function pg_temp.g4_user(n integer) returns uuid language sql immutable as $$
  select ('92000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;
$$;
insert into auth.users(id,email,created_at,updated_at)
  select pg_temp.g4_user(n), 'g4-' || n || '@example.test', now(), now() from generate_series(1,4) n;
insert into atum.handles(user_id,handle,display_name)
  select pg_temp.g4_user(n), 'g4-' || n, 'G4 Member ' || n from generate_series(1,4) n;
insert into atum.contacts(owner_user_id,contact_user_id)
  select pg_temp.g4_user(1), pg_temp.g4_user(n) from generate_series(2,4) n;
insert into atum.account_memberships(user_id,status,email_verified)
  values(pg_temp.g4_user(1),'active',true), (pg_temp.g4_user(2),'active',true);
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.group_runtime_settings set creation_enabled=true,addressing_enabled=true;

insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,
  manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
 values('92000000-0000-4000-8000-000000000013','00000000-0000-4000-8000-000000000002',
  'g4-test','remote','https://moon.example',0,repeat('a',64),repeat('b',64),'approved','passed',repeat('c',64));
update atum.apps set active_version_id='92000000-0000-4000-8000-000000000013',status='active' where slug='moon';

insert into atum.app_subjects(id,app_id,user_id,subject_token)
  values ('92000000-0000-4000-8000-000000000031','00000000-0000-4000-8000-000000000002',
    pg_temp.g4_user(1),'ps_' || repeat('A',43));
insert into atum.app_installations(id,app_id,user_id,subject_id,link_epoch)
  values ('92000000-0000-4000-8000-000000000032','00000000-0000-4000-8000-000000000002',
    pg_temp.g4_user(1),'92000000-0000-4000-8000-000000000031',3);
insert into atum.app_account_links(id,app_id,installation_id,subject_id,established_app_version_id,
  external_account_ref,link_origin,authority_state,linked_at)
  values ('92000000-0000-4000-8000-000000000033','00000000-0000-4000-8000-000000000002',
    '92000000-0000-4000-8000-000000000032','92000000-0000-4000-8000-000000000031',
    '92000000-0000-4000-8000-000000000013',repeat('B',43),'explicit','active',now());
insert into atum.app_subjects(id,app_id,user_id,subject_token)
  values ('92000000-0000-4000-8000-000000000034','00000000-0000-4000-8000-000000000002',
    pg_temp.g4_user(2),'ps_' || repeat('C',43));
insert into atum.app_installations(id,app_id,user_id,subject_id,link_epoch)
  values ('92000000-0000-4000-8000-000000000035','00000000-0000-4000-8000-000000000002',
    pg_temp.g4_user(2),'92000000-0000-4000-8000-000000000034',4);
insert into atum.app_account_links(id,app_id,installation_id,subject_id,established_app_version_id,
  external_account_ref,link_origin,authority_state,linked_at)
  values ('92000000-0000-4000-8000-000000000036','00000000-0000-4000-8000-000000000002',
    '92000000-0000-4000-8000-000000000035','92000000-0000-4000-8000-000000000034',
    '92000000-0000-4000-8000-000000000013',repeat('D',43),'explicit','active',now());
select is(atum_private.app_link_state(pg_temp.g4_user(1),'00000000-0000-4000-8000-000000000002')->>'state',
  'linked','Moon fixture has real current app-link authority');

create temporary table g4_group(result jsonb);
insert into g4_group select atum.create_group_conversation(pg_temp.g4_user(1),'G4 room',array[pg_temp.g4_user(2)],gen_random_uuid());
create function pg_temp.g4_room() returns uuid language sql stable as $$
  select (result->>'conversation_id')::uuid from g4_group;
$$;
select lives_ok($$select atum.add_group_specialist(pg_temp.g4_user(1),pg_temp.g4_room(),'moon',gen_random_uuid())$$,
  'owner admits linked Moon through the specialist participant ledger');
select lives_ok($$select atum.add_group_specialist(pg_temp.g4_user(1),pg_temp.g4_room(),'andy',gen_random_uuid())$$,
  'owner may admit an active unsupported app for an explicit target state');
insert into atum.assistants(id,owner_user_id,display_name,avatar,is_default,lifecycle_revision)
  values('92000000-0000-4000-8000-0000000000a1',pg_temp.g4_user(1),'Helper','H',true,1),
    ('92000000-0000-4000-8000-0000000000a3',pg_temp.g4_user(2),'PeerHelp','P',true,1),
    ('92000000-0000-4000-8000-0000000000a2',pg_temp.g4_user(3),'Other','O',true,1);

select ok(has_function_privilege('service_role',
  'atum.desktop_enqueue_room_addressed_message(uuid,uuid,uuid,text,text,jsonb,uuid,jsonb)','EXECUTE'),
  'the room enqueue route is service-only');
select ok(not has_function_privilege('authenticated',
  'atum.desktop_enqueue_room_addressed_message(uuid,uuid,uuid,text,text,jsonb,uuid,jsonb)','EXECUTE'),
  'browser callers cannot enqueue a room turn as another member');
select is(atum.group_specialist_availability(pg_temp.g4_user(1),'moon'),'available',
  'linked Moon is available to the invoking member');
select is(atum.group_specialist_availability(pg_temp.g4_user(1),'andy'),'specialist_room_unsupported',
  'unsupported current member is represented rather than silently omitted');
select is(jsonb_array_length((atum.desktop_room_mention_targets(pg_temp.g4_user(1),pg_temp.g4_room())->'targets')),3,
  'room target list includes the owned assistant and both current specialist members');

-- A supported specialist and own assistant proceed independently; an admitted
-- but unsupported app gets a visible terminal job without model work.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000101','@Moon @Andy @Helper','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5},{"target":{"type":"specialist","id":"andy"},"revision":1,"start_offset":6,"end_offset":11},{"target":{"type":"assistant","id":"92000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":12,"end_offset":19}]}'::jsonb,
  null,null)->>'replayed')::boolean,false,'mixed room targets enqueue atomically');
select is((select count(*)::integer from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000101'),3,
  'mixed source owns one terminal state per distinct target');
select is((select status from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000101' and specialist_id='moon'),'pending',
  'linked Moon target is runnable');
select is((select status from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000101' and specialist_id='andy'),'dead_lettered',
  'unsupported target is terminal without blocking its siblings');
select is((select last_error_code from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000101' and specialist_id='andy'),
  'specialist_room_unsupported','unsupported target exposes its independent state');
select ok((select metadata ? 'target_dispatches' and not(metadata ? 'mention_dispatch')
  from atum.messages where id='92000000-0000-4000-8000-000000000101'),
  'group projection never publishes the legacy aggregate assistant identity');

-- 0134 regression: a Matrix subject has no legacy user_id. Its retirement
-- must not hit the old trigger's null-actor wildcard and cancel this real job.
select set_config('test.g4_matrix_owner',
  atum.matrix_resolve_principal('https://mas.g4.example','principal-probe')->>'principal',true);
select set_config('test.g4_matrix_installation',(select row_to_json(r)::text
  from atum.matrix_app_installation(current_setting('test.g4_matrix_owner')::uuid,
    '00000000-0000-4000-8000-000000000002') r),true);
update atum.app_installations set status='deleted',principal=null,deleted_at=now()
  where id=(current_setting('test.g4_matrix_installation')::jsonb->>'installation_id')::uuid;
update atum.app_subjects set status='deleted',principal=null,is_primary=false,deleted_at=now()
  where id=(current_setting('test.g4_matrix_installation')::jsonb->>'app_subject_id')::uuid;
select is((select status from atum.addressed_turn_jobs
  where source_message_id='92000000-0000-4000-8000-000000000101' and specialist_id='moon'),'pending',
  'retiring a Matrix subject does not cancel another domain owner on the same app');
select ok((select status='deleted' and principal is null and user_id is null from atum.app_subjects
  where id=(current_setting('test.g4_matrix_installation')::jsonb->>'app_subject_id')::uuid),
  'explicit subject tombstone can release its principal');
select ok((select status='deleted' and principal is null and user_id is null from atum.app_installations
  where id=(current_setting('test.g4_matrix_installation')::jsonb->>'installation_id')::uuid),
  'explicit installation tombstone can release its principal');
select throws_ok($$update atum.app_subjects set status='active',is_primary=true,deleted_at=null,
  principal=current_setting('test.g4_matrix_owner')::uuid
  where id=(current_setting('test.g4_matrix_installation')::jsonb->>'app_subject_id')::uuid$$,
  '22023','deleted_app_subject_is_immutable','retired Matrix subject cannot reactivate');

select throws_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  gen_random_uuid(),'@Missing','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"missing"},"revision":1,"start_offset":0,"end_offset":8}]}'::jsonb,null,null)$$,
  '42501','specialist_not_addressable','unknown specialist targets are rejected before a source is created');
select throws_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  gen_random_uuid(),'@Moon','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":99,"start_offset":0,"end_offset":5}]}'::jsonb,null,null)$$,
  '22023','stale_specialist','old specialist membership epochs are rejected');
select throws_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  gen_random_uuid(),'@Other','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"92000000-0000-4000-8000-0000000000a2"},"revision":1,"start_offset":0,"end_offset":6}]}'::jsonb,null,null)$$,
  '42501','assistant_not_addressable','another member''s assistant is never room-addressable');
select throws_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  gen_random_uuid(),'🙂 @Moon','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":3,"end_offset":8}]}'::jsonb,null,null)$$,
  '22023','invalid_mention','UTF-16-style offsets are rejected instead of reinterpreted');
select throws_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(4),pg_temp.g4_room(),
  gen_random_uuid(),'@Moon','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,null,null)$$,
  '42501','forbidden','a non-member cannot use a real room or its specialist roster as an oracle');

-- Specialist reply is implicit authority only.  It has a job and canonical
-- reply pointer, but no synthetic span and no automatic quote disclosure.
select set_config('test.g4_moon_job',(select id::text from atum.addressed_turn_jobs
  where source_message_id='92000000-0000-4000-8000-000000000101' and specialist_id='moon'),true);
select is((select count(*)::integer from atum.claim_addressed_room_jobs(3,30)),1,
  'specialist cron drains the supported group specialist lane only');
select is((select count(*)::integer from atum.claim_addressed_turn_jobs(pg_temp.g4_user(1),2,30)),1,
  'invoking actor drain claims only the owned assistant lane');
select set_config('test.g4_moon_lease',(select lease_token::text from atum.addressed_turn_jobs where id=current_setting('test.g4_moon_job')::uuid),true);
select is(atum.persist_addressed_turn_reply(current_setting('test.g4_moon_job')::uuid,current_setting('test.g4_moon_lease')::uuid,
  '92000000-0000-4000-8000-000000000102','Moon answer')->>'state','completed',
  'a valid specialist lease can publish one inert canonical reply');
select is((select sender_type::text from atum.messages where id='92000000-0000-4000-8000-000000000102'),'specialist',
  'published room reply carries specialist provenance');
select set_config('test.g4_assistant_job',(select id::text from atum.addressed_turn_jobs
  where source_message_id='92000000-0000-4000-8000-000000000101' and target_type='assistant'),true);
select set_config('test.g4_assistant_lease',(select lease_token::text from atum.addressed_turn_jobs
  where id=current_setting('test.g4_assistant_job')::uuid),true);
select is(atum.persist_addressed_turn_reply(current_setting('test.g4_assistant_job')::uuid,
  current_setting('test.g4_assistant_lease')::uuid,'92000000-0000-4000-8000-000000000127','Helper answer')->>'state',
  'completed','the assistant sibling can publish independently of the specialist reply');
select ok((select sender_type='assistant' and sender_id='92000000-0000-4000-8000-0000000000a1'
  and metadata->>'assistant_of'=pg_temp.g4_user(1)::text from atum.messages
  where id='92000000-0000-4000-8000-000000000127'),
  'the room assistant reply preserves its own identity and invoking owner');
select is((select count(distinct terminal_reply_id)::integer from atum.addressed_turn_jobs
  where source_message_id='92000000-0000-4000-8000-000000000101' and status='completed'),2,
  'one mixed source produces two distinct successful replies despite its failed third target');
select is(atum.persist_addressed_turn_reply(current_setting('test.g4_assistant_job')::uuid,
  current_setting('test.g4_assistant_lease')::uuid,gen_random_uuid(),'duplicate')->>'reply_id',
  '92000000-0000-4000-8000-000000000127','assistant completion retry returns its original reply');
select is((select count(*)::integer from atum.addressed_turn_jobs where source_message_id in
  ('92000000-0000-4000-8000-000000000102','92000000-0000-4000-8000-000000000127')),0,
  'neither non-human reply can trigger a new room turn');
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000103','Follow up','en',null,
  '92000000-0000-4000-8000-000000000102',null)->>'replayed')::boolean,false,
  'replying to a specialist creates an implicit room invocation');
select is((select invocation_kind from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000103'),'reply',
  'implicit specialist target is marked as a reply invocation');
select is((select count(*)::integer from atum.message_mentions where message_id='92000000-0000-4000-8000-000000000103'),0,
  'implicit specialist reply never fabricates a mention span');
select is((select quoted_message_id from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000103'),null::uuid,
  'replying to a specialist never automatically quotes prior content');

-- Explicit mention plus an implicit reply to the same app is one target with
-- explicit span consent retained.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000104','@Moon again','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,
  '92000000-0000-4000-8000-000000000102',null)->>'replayed')::boolean,false,
  'explicit plus implicit addressing accepts the same specialist once');
select is((select count(*)::integer from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000104'),1,
  'reply and mention deduplicate a specialist target');
select is((select invocation_kind from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000104'),'mention',
  'explicit mention remains the canonical consent kind after deduplication');

-- Quote state is explicit, versioned and revocable.  Each source below uses a
-- separate quote target so update, recall and delete retain terminal work.
insert into atum.messages(id,conversation_id,sender_type,sender_id,content)
  values ('92000000-0000-4000-8000-000000000110',pg_temp.g4_room(),'user',pg_temp.g4_user(1)::text,'quote one'),
    ('92000000-0000-4000-8000-000000000111',pg_temp.g4_room(),'user',pg_temp.g4_user(1)::text,'quote two'),
    ('92000000-0000-4000-8000-000000000112',pg_temp.g4_room(),'user',pg_temp.g4_user(1)::text,'quote three');
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000113','@Moon quote','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,null,
  '{"message_id":"92000000-0000-4000-8000-000000000110","source_version":1}'::jsonb)->>'replayed')::boolean,false,
  'explicit quote is captured by canonical message id and version');
update atum.messages set content='quote one edited',version=2 where id='92000000-0000-4000-8000-000000000110';
select is((select last_error_code from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000113'),'quote_revoked',
  'editing an explicit quote terminally revokes dependent work');
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000114','@Moon quote','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,null,
  '{"message_id":"92000000-0000-4000-8000-000000000111","source_version":1}'::jsonb)->>'replayed')::boolean,false,
  'a second explicit quote can be addressed');
update atum.messages set recalled_at=now() where id='92000000-0000-4000-8000-000000000111';
select is((select last_error_code from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000114'),'quote_revoked',
  'recalling an explicit quote terminally revokes dependent work');
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000115','@Moon quote','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,null,
  '{"message_id":"92000000-0000-4000-8000-000000000112","source_version":1}'::jsonb)->>'replayed')::boolean,false,
  'a third quote leaves a visible dependent job before deletion');
delete from atum.messages where id='92000000-0000-4000-8000-000000000112';
select is((select last_error_code from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000115'),'quote_revoked',
  'deleting a quote cancels the job without deleting its terminal ledger row');
select throws_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  gen_random_uuid(),'@Moon','en','{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":1,"start_offset":0,"end_offset":5}]}'::jsonb,null,
  '{"message_id":"92000000-0000-4000-8000-000000000111","source_version":1}'::jsonb)$$,
  '22023','invalid_quote','a recalled quote cannot be reused');

-- Removing one specialist is selective and its next admission advances the
-- immutable epoch.  The old target remains terminal after a rejoin.
select lives_ok($$select atum.remove_group_specialist(pg_temp.g4_user(1),pg_temp.g4_room(),'moon',gen_random_uuid())$$,
  'owner can remove a specialist while addressing is live');
select is((select status from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000103'),'dead_lettered',
  'specialist departure cancels its reply job');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.g4_room() and specialist='moon'),2,
  'specialist departure advances its membership epoch');
select lives_ok($$select atum.add_group_specialist(pg_temp.g4_user(1),pg_temp.g4_room(),'moon',gen_random_uuid())$$,
  'removed specialist may later rejoin');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.g4_room() and specialist='moon'),3,
  'specialist rejoin creates a new immutable epoch');
select is((select status from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000103'),'dead_lettered',
  'rejoining never resurrects a departed specialist invocation');

-- A human departure is scoped to the departed actor's jobs.  The participant
-- row is retained and rejoining advances its epoch, while old work stays dead.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(2),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000118','@PeerHelp','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"92000000-0000-4000-8000-0000000000a3"},"revision":1,"start_offset":0,"end_offset":9}]}'::jsonb,null,null)->>'replayed')::boolean,false,
  'a second member can queue only their owned assistant');
select lives_ok($$select atum.remove_group_participant(pg_temp.g4_user(1),pg_temp.g4_room(),pg_temp.g4_user(2),gen_random_uuid())$$,
  'owner can remove the second human member');
select is((select last_error_code from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000118'),
  'membership_revoked','human departure selectively terminalizes that actor''s invocation');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.g4_room()
  and user_id=pg_temp.g4_user(2)),2,'human departure advances the immutable membership epoch');
select lives_ok($$select atum.add_group_participant(pg_temp.g4_user(1),pg_temp.g4_room(),pg_temp.g4_user(2),gen_random_uuid())$$,
  'a departed human can rejoin through the existing group mutation');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.g4_room()
  and user_id=pg_temp.g4_user(2)),3,'human rejoin advances its epoch again');
select is((select status from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000118'),'dead_lettered',
  'human rejoin never revives the prior actor invocation');

select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000119','@Helper edit','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"92000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":7}]}'::jsonb,null,null)->>'replayed')::boolean,false,
  'a source edit fixture starts with an owned assistant job');
update atum.messages set content='edited source',version=2 where id='92000000-0000-4000-8000-000000000119';
select is((select last_error_code from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000119'),
  'mention_revoked','editing a source terminally withdraws its original consent');

-- Link lifecycle changes cannot move a captured invocation to another
-- authority.  The old invocation is terminal before a future relink can exist.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000120','@Moon link','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":3,"start_offset":0,"end_offset":5}]}'::jsonb,null,null)->>'replayed')::boolean,false,
  'a current linked specialist invocation captures its link epoch');
update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,last_error_code='test_cleanup'
  where source_message_id<>'92000000-0000-4000-8000-000000000120' and status in ('pending','processing');
select is((select count(*)::integer from atum.claim_addressed_room_jobs(1,30)),1,
  'specialist claim leases the selected room job exactly once');
select set_config('test.g4_preflight_job',(select id::text from atum.addressed_turn_jobs
  where source_message_id='92000000-0000-4000-8000-000000000120'),true);
select set_config('test.g4_preflight_lease',(select lease_token::text from atum.addressed_turn_jobs
  where id=current_setting('test.g4_preflight_job')::uuid),true);
select ok((atum.preflight_addressed_turn_job(current_setting('test.g4_preflight_job')::uuid,
  current_setting('test.g4_preflight_lease')::uuid) ?& array['content','quoted_content','invocation_kind','target_type','specialist_id','app_id','context_policy','subject'])
  and (select count(*) from jsonb_object_keys(atum.preflight_addressed_turn_job(current_setting('test.g4_preflight_job')::uuid,
    current_setting('test.g4_preflight_lease')::uuid)))=8,
  'room preflight exposes exactly the narrow delivery fields');
select is((atum.preflight_addressed_turn_job(current_setting('test.g4_preflight_job')::uuid,
  current_setting('test.g4_preflight_lease')::uuid)->'subject'->>'subject_id'), 'ps_' || repeat('A',43),
  'preflight carries the invoking member''s pairwise subject only');
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(2),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000122','@Moon second','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"specialist","id":"moon"},"revision":3,"start_offset":0,"end_offset":5}]}'::jsonb,null,null)->>'replayed')::boolean,false,
  'a second linked member receives their own specialist invocation');
update atum.addressed_turn_jobs set status='dead_lettered',lease_token=null,lease_expires_at=null,last_error_code='test_cleanup'
  where source_message_id not in ('92000000-0000-4000-8000-000000000122','92000000-0000-4000-8000-000000000120') and status in ('pending','processing');
select is((select count(*)::integer from atum.claim_addressed_room_jobs(1,30)),1,
  'second actor room job receives an independent lease');
select is((atum.preflight_addressed_turn_job((select id from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000122'),
  (select lease_token from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000122'))->'subject'->>'subject_id'),
  'ps_' || repeat('C',43),'different actors never share a pairwise preflight subject');
update atum.app_account_links set authority_state='unlinked',unlinked_at=clock_timestamp()
  where id='92000000-0000-4000-8000-000000000033';
select is((select last_error_code from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000120'),'specialist_not_linked',
  'unlink revokes the captured app invocation');
select is((select status from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000120'),'dead_lettered',
  'old captured work is terminal before any later relink can publish it');

-- These independent lifecycle cases reuse the fixture actor, so start a new
-- message-rate window without relaxing the production trigger or its limit.
delete from atum.rate_limits
  where bucket = 'message:' || pg_temp.g4_room()::text || ':' || pg_temp.g4_user(1)::text;
select lives_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000123','@Helper delete','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"92000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":7}]}'::jsonb,null,null)$$,
  'hard-delete fixture creates a real pending source job');
delete from atum.messages where id='92000000-0000-4000-8000-000000000123';
select is((select count(*)::integer from atum.addressed_turn_jobs
  where source_message_id='92000000-0000-4000-8000-000000000123'),0,
  'hard deleting a source cascades its own jobs instead of leaving pending work');
select is((select count(*)::integer from atum.message_mentions
  where message_id='92000000-0000-4000-8000-000000000123'),0,
  'hard deleting a source removes its own mention consent rows');

select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(2),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000125','Human text','en',null,null,null);
update atum.messages set recalled_at=now(),version=version+1
  where id='92000000-0000-4000-8000-000000000125';
select lives_ok($$select atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000126','Human reply','en',null,
  '92000000-0000-4000-8000-000000000125',null)$$,
  'negotiated ordinary replies preserve G2 recalled-human reply behavior');
select is((select count(*)::integer from atum.addressed_turn_jobs
  where source_message_id='92000000-0000-4000-8000-000000000126'),0,
  'a recalled human reply target confers no non-human invocation');

-- Rollback cancels current room work but retains normal group reads and member
-- removal. It is intentionally the last state transition in this fixture.
select is((atum.desktop_enqueue_room_addressed_message(pg_temp.g4_user(1),pg_temp.g4_room(),
  '92000000-0000-4000-8000-000000000121','@Helper rollback','en',
  '{"contract":"atum.addressed-mentions/1","targets":[{"target":{"type":"assistant","id":"92000000-0000-4000-8000-0000000000a1"},"revision":1,"start_offset":0,"end_offset":7}]}'::jsonb,null,null)->>'replayed')::boolean,false,
  'a final live invocation exists before rollback');
update atum_private.group_runtime_settings set addressing_enabled=false;
select is((select last_error_code from atum.addressed_turn_jobs where source_message_id='92000000-0000-4000-8000-000000000121'),'group_addressing_unavailable',
  'rollback terminally cancels outstanding room work');
select lives_ok($$select atum.desktop_group_detail(pg_temp.g4_user(2),pg_temp.g4_room())$$,
  'rollback preserves group history reads for active members');
select lives_ok($$select atum.remove_group_specialist(pg_temp.g4_user(1),pg_temp.g4_room(),'moon',gen_random_uuid())$$,
  'rollback preserves specialist removal operations');

select * from finish();
rollback;
