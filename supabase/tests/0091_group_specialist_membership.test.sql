begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function pg_temp.g3_user(n integer) returns uuid language sql immutable as $$
  select ('91000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;
$$;
insert into auth.users(id,email,created_at,updated_at)
  select pg_temp.g3_user(n), 'g3-' || n || '@example.test', now(), now() from generate_series(1,4) n;
insert into atum.handles(user_id,handle,display_name)
  select pg_temp.g3_user(n), 'g3-' || n, 'G3 Member ' || n from generate_series(1,4) n;
insert into atum.contacts(owner_user_id,contact_user_id)
  select pg_temp.g3_user(1), pg_temp.g3_user(n) from generate_series(2,4) n;
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
update atum_private.group_runtime_settings set creation_enabled=true, addressing_enabled=false;

select ok(not has_function_privilege('authenticated','atum.add_group_specialist(uuid,uuid,text,uuid)','EXECUTE'),
  'specialist admission remains service-only');
select ok(has_function_privilege('service_role','atum.add_group_specialist(uuid,uuid,text,uuid)','EXECUTE'),
  'service role can admit a specialist');
select ok(not has_function_privilege('authenticated','atum.group_specialist_availability(uuid,text)','EXECUTE'),
  'availability resolver does not expose app link authority to clients');
select is((atum.desktop_group_addressing_capabilities()->>'enabled')::boolean, false,
  'addressing defaults disabled');
select is(atum.desktop_group_addressing_capabilities()->>'contract', 'atum.group-addressing/1',
  'addressing capabilities identify the frozen contract');
select is((atum.desktop_group_addressing_capabilities()->>'mention_cardinality')::integer, 8,
  'addressing capabilities freeze the mention cap');
select is((atum.desktop_group_addressing_capabilities()->>'quote_limit')::integer, 4000,
  'addressing capabilities freeze the quote cap');
select is((atum.desktop_group_addressing_capabilities()->>'specialist_member_limit')::integer, 4,
  'addressing capabilities freeze the app-member cap');
select is((atum.desktop_group_addressing_capabilities()->'specialist_catalog'->0->>'specialist'), 'andy',
  'creation catalog is stably ordered by app slug');
select ok((atum.desktop_group_addressing_capabilities()->'specialist_catalog') @> jsonb_build_array(
  jsonb_build_object('specialist','moon','display_name','Moon','avatar','☾','room_supported',true)),
  'creation catalog exposes Moon public room capability');

create temporary table g3_group(result jsonb);
insert into g3_group select atum.create_group_conversation(pg_temp.g3_user(1), ' G3 room ', array[pg_temp.g3_user(2)], gen_random_uuid());
create function pg_temp.g3_room() returns uuid language sql stable as $$
  select (result->>'conversation_id')::uuid from g3_group;
$$;

select throws_ok($$select atum.add_group_specialist(pg_temp.g3_user(2),pg_temp.g3_room(),'moon',gen_random_uuid())$$,
  '42501','forbidden','only a human owner can admit an app');
select throws_ok($$select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'troly',gen_random_uuid())$$,
  'P0001','specialist_not_registered','troly is not a group specialist');
select throws_ok($$select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'missing-app',gen_random_uuid())$$,
  'P0001','specialist_not_registered','unknown app admission is explicit');
create temporary table g3_add(result jsonb);
insert into g3_add select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'Moon',pg_temp.g3_user(100));
select is((select specialist from atum.conversation_participants where conversation_id=pg_temp.g3_room()
  and participant_type='specialist' and specialist='moon'), 'moon', 'specialist uses the existing participant ledger');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.g3_room()
  and specialist='moon'), 1, 'first specialist membership epoch is one');
select is((select kind from atum.conversation_membership_events where id=(select (result->>'event_id')::uuid from g3_add)),
  'member_added', 'specialist admission emits the existing member_added event kind');
select ok((select identity_snapshot ?& array['display_name','avatar'] from atum.conversation_membership_events
  where id=(select (result->>'event_id')::uuid from g3_add)), 'specialist event preserves public identity bytes');
select is((atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'moon',pg_temp.g3_user(100))->>'replayed')::boolean,
  true, 'specialist admission replays the outer operation');
select throws_ok($$select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'andy',pg_temp.g3_user(100))$$,
  '23505','idempotency_conflict','reusing specialist operation bytes differently is rejected');

select is(atum.group_specialist_availability(pg_temp.g3_user(1),'moon'), 'specialist_not_linked',
  'profiled but unlinked Moon is explicit rather than absent');
select is(atum.group_specialist_availability(pg_temp.g3_user(1),'andy'), 'specialist_room_unsupported',
  'active app without room profile is explicitly unsupported');
select throws_ok($$select atum.group_specialist_availability(pg_temp.g3_user(1),'troly')$$,
  'P0001','specialist_not_registered','invalid specialist lookup is not silently empty');
select throws_ok($$select atum.group_specialist_availability(null,'moon')$$,
  'P0001','specialist_link_state_invalid','invalid link resolver state is reported distinctly');
select is((atum.desktop_group_detail_v2(pg_temp.g3_user(1),pg_temp.g3_room())->'group'->>'title'), 'G3 room',
  'v2 wrapper preserves the G2 group detail bytes');
select is((atum.desktop_group_detail_v2(pg_temp.g3_user(1),pg_temp.g3_room()) #- array['group','specialists']) - 'specialist_catalog',
  atum.desktop_group_detail(pg_temp.g3_user(1),pg_temp.g3_room()), 'v2 adds specialist fields without changing legacy detail bytes');
select is((atum.desktop_group_detail_v2(pg_temp.g3_user(1),pg_temp.g3_room())->'group'->'specialists'->0->>'availability'),
  'specialist_not_linked', 'v2 detail reports member availability for the requesting human');
select ok((atum.desktop_group_detail_v2(pg_temp.g3_user(1),pg_temp.g3_room())->'specialist_catalog') @> jsonb_build_array(
  jsonb_build_object('specialist','moon','display_name','Moon','avatar','☾','room_supported',true)),
  'v2 detail includes the public specialist catalog');

select lives_ok($$select atum.remove_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'moon',gen_random_uuid())$$,
  'removal remains available while addressing is disabled');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.g3_room()
  and specialist='moon'), 2, 'specialist removal advances membership epoch');
select lives_ok($$select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'moon',gen_random_uuid())$$,
  'departed specialist can rejoin');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.g3_room()
  and specialist='moon'), 3, 'specialist rejoin advances membership epoch again');

insert into atum.apps(id,slug,display_name,verification_tier,status)
  values('91000000-0000-4000-8000-000000000999','g3-five','G3 Five','official','disabled');
insert into atum.app_versions(id,app_id,version,runtime_kind,runtime_base_url,protocol_version,manifest_digest,config_digest,status,conformance_status,conformance_evidence_digest)
 values('91000000-0000-4000-8000-000000000998','91000000-0000-4000-8000-000000000999','g3-test','remote','https://test.example',0,repeat('a',64),repeat('b',64),'approved','passed',repeat('c',64));
update atum.apps set active_version_id='91000000-0000-4000-8000-000000000998',status='active' where slug='g3-five';
select lives_ok($$select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'andy',gen_random_uuid())$$,
  'second external app can join');
select lives_ok($$select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'ben',gen_random_uuid())$$,
  'third external app can join');
select lives_ok($$select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'taylor',gen_random_uuid())$$,
  'fourth external app can join');
select throws_ok($$select atum.add_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'g3-five',gen_random_uuid())$$,
  '22023','specialist_member_limit','fifth active specialist is rejected');

select lives_ok($$select atum.report_group_specialist(pg_temp.g3_user(2),pg_temp.g3_room(),pg_temp.g3_user(101),'moon','spam','app evidence')$$,
  'current member can report a current specialist without blocking');
select is((select reported_specialist from atum.reports where reporter_user_id=pg_temp.g3_user(2)
  and client_report_id=pg_temp.g3_user(101)), 'moon', 'specialist report stores durable public app identity');
select is((select auto_blocked from atum.reports where reporter_user_id=pg_temp.g3_user(2)
  and client_report_id=pg_temp.g3_user(101)), false, 'specialist report never implicitly blocks a member or app');
select is((atum.report_group_specialist(pg_temp.g3_user(2),pg_temp.g3_room(),pg_temp.g3_user(101),'moon','spam','app evidence')->>'replayed')::boolean,
  true, 'specialist report replay remains safe');
select throws_ok($$select atum.report_group_specialist(pg_temp.g3_user(3),pg_temp.g3_room(),gen_random_uuid(),'moon','spam',null)$$,
  '42501','forbidden','outsider is denied before specialist evidence lookup');
select lives_ok($$select atum.remove_group_specialist(pg_temp.g3_user(1),pg_temp.g3_room(),'moon',gen_random_uuid())$$,
  'specialist can leave after a committed report');
select is((select reported_specialist from atum.reports where reporter_user_id=pg_temp.g3_user(2)
  and client_report_id=pg_temp.g3_user(101)), 'moon', 'specialist report survives app departure');

create temporary table g3_atomic(result jsonb);
insert into g3_atomic select atum.create_group_with_specialists(pg_temp.g3_user(1), 'Atomic room', array[pg_temp.g3_user(3)],
  array['moon','andy'], pg_temp.g3_user(102));
select is((select count(*)::integer from atum.conversation_participants where conversation_id=(select (result->>'conversation_id')::uuid from g3_atomic)
  and participant_type='specialist' and left_at is null), 2, 'atomic creation admits all requested apps');
select is((atum.create_group_with_specialists(pg_temp.g3_user(1), 'Atomic room', array[pg_temp.g3_user(3)],
  array['andy','moon'], pg_temp.g3_user(102))->>'replayed')::boolean, true, 'atomic creation canonicalizes app ordering for replay');
select throws_ok($$select atum.create_group_with_specialists(pg_temp.g3_user(1), 'Invalid apps', array[pg_temp.g3_user(3)],
  array['missing-app'], gen_random_uuid())$$, 'P0001','specialist_not_registered','atomic creation rejects unregistered apps before creating a room');
select is((select count(*)::integer from atum.conversations where title='Invalid apps'), 0, 'failed app admission leaves no partial room');

create temporary table g3_human_only(result jsonb);
insert into g3_human_only select atum.create_group_with_specialists(pg_temp.g3_user(1), 'Human-only negotiated room',
  array[pg_temp.g3_user(2)], '{}'::text[], pg_temp.g3_user(103));
select is((select count(*)::integer from atum.conversation_participants where conversation_id=
  (select (result->>'conversation_id')::uuid from g3_human_only) and participant_type='user'), 2,
  'negotiated creation with zero apps preserves the human-only room flow');
select is((select result->'specialists' from g3_human_only), '[]'::jsonb,
  'optional app creation preserves a canonical empty specialist set');
select is((atum.create_group_with_specialists(pg_temp.g3_user(1), 'Human-only negotiated room',
  array[pg_temp.g3_user(2)], '{}'::text[], pg_temp.g3_user(103))->>'replayed')::boolean, true,
  'human-only negotiated creation replays the same outer operation');
select throws_ok($$select atum.create_group_with_specialists(pg_temp.g3_user(1), 'Human-only negotiated room',
  array[pg_temp.g3_user(2)], array['moon'], pg_temp.g3_user(103))$$,
  '23505','idempotency_conflict','adding apps to a replayed human-only create cannot change its original intent');

select * from finish();
rollback;
