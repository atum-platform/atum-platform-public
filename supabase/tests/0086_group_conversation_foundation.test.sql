begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create function pg_temp.guser(n integer) returns uuid language sql immutable as $$
  select ('86000000-0000-4000-8000-' || lpad(n::text,12,'0'))::uuid;
$$;
insert into auth.users(id,email,created_at,updated_at)
  select pg_temp.guser(n),'group-' || n || '@example.test',now(),now() from generate_series(1,40) n;
insert into atum.handles(user_id,handle,display_name)
  select pg_temp.guser(n),'group-user-' || n,'Group user ' || n from generate_series(1,40) n;
insert into atum.contacts(owner_user_id,contact_user_id)
  select pg_temp.guser(1),pg_temp.guser(n) from generate_series(2,40) n;
update atum_private.account_membership_runtime_settings set data_access_enforced=false;

select ok(not (select creation_enabled from atum_private.group_runtime_settings),'creation ships disabled');
select throws_ok($$select atum.create_group_conversation(pg_temp.guser(1),'Room',array[pg_temp.guser(2)],pg_temp.guser(100))$$,
  '55000','group_creation_disabled','service creation is disabled too');
update atum_private.group_runtime_settings set creation_enabled=true;
create temp table group_fixture(result jsonb);
insert into group_fixture select atum.create_group_conversation(pg_temp.guser(1),'  Room  ',array[pg_temp.guser(2),pg_temp.guser(3)],pg_temp.guser(100));
grant select on group_fixture to authenticated;
create function pg_temp.room() returns uuid language sql stable as $$select (result->>'conversation_id')::uuid from group_fixture$$;
select is((select kind::text from atum.conversations where id=pg_temp.room()),'group','kind is server-persisted');
select is((select title from atum.conversations where id=pg_temp.room()),'Room','title is trimmed');
select is((select count(*)::integer from atum.conversation_participants where conversation_id=pg_temp.room() and role='owner' and left_at is null),1,'one active owner');
select lives_ok('set constraints all immediate','deferred owner invariant accepts atomic creation');
set constraints all deferred;
select throws_ok($$update atum.conversations set kind='direct',title=null where id=pg_temp.room()$$,
  '42501','conversation_kind_immutable','room identity cannot downgrade');
select throws_ok($$update atum.conversation_participants set user_id=pg_temp.guser(4) where conversation_id=pg_temp.room() and user_id=pg_temp.guser(2)$$,
  '42501','membership_identity_immutable','membership identities cannot move between users');
select is((atum.create_group_conversation(pg_temp.guser(1),'Room',array[pg_temp.guser(3),pg_temp.guser(2)],pg_temp.guser(100))->>'replayed')::boolean,true,'normalized create replay returns same result');
select is((select count(*)::integer from atum.conversation_membership_events where conversation_id=pg_temp.room()),1,'replay does not duplicate events');
select throws_ok($$select atum.create_group_conversation(pg_temp.guser(1),'Changed',array[pg_temp.guser(2),pg_temp.guser(3)],pg_temp.guser(100))$$,
  '23505','idempotency_conflict','changed request cannot reuse an operation');
select throws_ok($$select atum.add_group_participant(pg_temp.guser(2),pg_temp.room(),pg_temp.guser(4),gen_random_uuid())$$,
  '42501','forbidden','only owner admits members');
select throws_ok($$select atum.leave_group_conversation(pg_temp.guser(1),pg_temp.room(),gen_random_uuid())$$,
  '55000','group_owner_transfer_required','owner must transfer before leaving');
select throws_ok($$select atum.add_group_participant(pg_temp.guser(1),pg_temp.room(),gen_random_uuid(),gen_random_uuid())$$,
  '42501','forbidden','unknown users cannot be admitted');

-- Account access restrictions remain independent of room membership.
update atum_private.account_membership_runtime_settings set data_access_enforced=true;
select ok(not atum.desktop_is_conversation_member(pg_temp.guser(2),pg_temp.room()),'active room membership does not bypass disabled account access');
select throws_ok($$select atum.rename_group_conversation(pg_temp.guser(1),pg_temp.room(),'Not permitted',gen_random_uuid())$$,
  '42501','forbidden','owner role does not bypass the account data gate');
update atum_private.account_membership_runtime_settings set data_access_enforced=false;
-- S2 landed independently after 0085: its new queue must not classify a
-- deliberately two-human group as a direct conversation.
create temporary table two_human_group as select (atum.create_group_conversation(
  pg_temp.guser(1),'Two humans',array[pg_temp.guser(2)],gen_random_uuid())->>'conversation_id')::uuid as id;
select ok(not atum_private.addressed_conversation_allowed(pg_temp.guser(1),(select id from two_human_group)),
  'S2 eligibility excludes two-human groups by immutable kind');
select throws_ok($$select atum.desktop_mention_targets(pg_temp.guser(1),(select id from two_human_group))$$,
  '42501','forbidden','S2 target roster stays unavailable in human groups');
select throws_ok($$select atum.desktop_enqueue_addressed_message(pg_temp.guser(1),(select id from two_human_group),
  gen_random_uuid(),'@Test','en','{"contract":"atum.addressed-mentions/1","targets":[{}]}'::jsonb,null)$$,
  '42501','forbidden','new S2 enqueue cannot dispatch in a two-human group');
select is((select count(*)::int from atum.addressed_turn_jobs where conversation_id=(select id from two_human_group)),0,
  'rejected group S2 invocation creates no job');

-- Legacy creator-only rows retain their original access without a participant.
insert into atum.conversations(id,user_id) values(pg_temp.guser(120),pg_temp.guser(2));
select set_config('request.jwt.claim.sub',pg_temp.guser(2)::text,true);
set local role authenticated;
select is((select count(*)::integer from atum.conversations where id=pg_temp.guser(120)),1,'legacy creator-only conversation remains readable');
reset role;
-- Blocks gate admission against every active member, including non-owner pairs.
insert into atum.blocks(blocker_user_id,blocked_user_id) values(pg_temp.guser(3),pg_temp.guser(4));
select throws_ok($$select atum.add_group_participant(pg_temp.guser(1),pg_temp.room(),pg_temp.guser(4),gen_random_uuid())$$,
  '42501','group_admission_blocked','a peer block prevents admission');
delete from atum.blocks where blocker_user_id=pg_temp.guser(3) and blocked_user_id=pg_temp.guser(4);
select lives_ok($$select atum.add_group_participant(pg_temp.guser(1),pg_temp.room(),pg_temp.guser(4),gen_random_uuid())$$,'unblocked contact joins');
insert into atum.blocks(blocker_user_id,blocked_user_id) values(pg_temp.guser(2),pg_temp.guser(3));
create temp table group_message(result jsonb);
insert into group_message select atum.desktop_send_message(pg_temp.guser(2),pg_temp.room(),pg_temp.guser(101),'history before departure','en',null,'{}',repeat('a',64));
create function pg_temp.message() returns uuid language sql stable as $$select (result#>>'{message,id}')::uuid from group_message$$;
select ok(pg_temp.message() is not null,'block after joining does not prevent sending');
select is((select count(*)::integer from atum.specialist_turn_jobs where conversation_id=pg_temp.room()),0,'human room message enqueues zero automatic jobs');
select throws_ok($$select atum.desktop_enqueue_mention_message(pg_temp.guser(2),gen_random_uuid(),pg_temp.room(),'@Atum help','en','binh-minh',pg_temp.guser(2),0,0,5,null)$$,
  '55000','group_target_delivery_unavailable','legacy mention enqueue never accepts a room');
select throws_ok($$select atum.desktop_send_message(pg_temp.guser(2),pg_temp.room(),gen_random_uuid(),'attachment','en',null,array[gen_random_uuid()],repeat('b',64))$$,
  '55000','group_media_unavailable','room attachments require a revocable future path');
select throws_ok($$select atum.desktop_forward_message(pg_temp.guser(2),pg_temp.message(),pg_temp.room(),gen_random_uuid(),repeat('c',64))$$,
  '55000','group_forward_unavailable','room messages cannot enter the forwarding path');
select is(jsonb_array_length(atum.desktop_message_page(pg_temp.guser(2),pg_temp.room(),null,null,100)),1,'active member reads server page');
select throws_ok($$select atum.desktop_message_page(pg_temp.guser(2),pg_temp.room(),now(),null,100)$$,
  '22023','invalid_request','partial history cursor is rejected explicitly');
select set_config('request.jwt.claim.sub',pg_temp.guser(2)::text,true);
set local role authenticated;
select ok(atum.is_conversation_participant(pg_temp.room()),'current user wrapper admits active member');
select ok(atum.can_read_raw_conversation(pg_temp.room()),'raw room reader admits active member');
select ok(atum.can_read_raw_message(pg_temp.room(),now()),'raw message reader admits active member');
select ok(not atum.can_use_conversation_live(pg_temp.room()),'cached live channel is denied for groups');
select ok(not atum.desktop_can_use_typing(pg_temp.room()),'cached typing channel is denied for groups');
select ok(not atum.can_receive_conversation_safety(pg_temp.room()),'cached safety channel is denied for groups');
select is((select count(*)::integer from atum.conversation_membership_events where conversation_id=pg_temp.room()),2,'active member can read membership events');
select ok(not has_function_privilege('authenticated','atum.remove_group_participant(uuid,uuid,uuid,uuid)','EXECUTE'),'client cannot spoof mutation actor');
reset role;
create temp table group_cursor(result jsonb);
insert into group_cursor select atum.desktop_sync(pg_temp.guser(2),null,1);
-- Model an already-claimed legacy job independently of the disabled enqueue.
-- This is persisted failure evidence, never a temporary room delivery path.
update auth.users set email_confirmed_at=now() where id=pg_temp.guser(2);
select atum.ensure_account_membership(
  pg_temp.guser(2),extensions.digest(pg_temp.guser(2)::text,'sha256'),null,1
);
insert into atum.specialist_turn_jobs(id,source_message_id,conversation_id,user_id,app_id,specialist,
  mention_agent,mention_owner_user_id,mention_revision,status,attempts,lease_token,lease_expires_at)
  values(pg_temp.guser(110),pg_temp.message(),pg_temp.room(),pg_temp.guser(2),
    '00000000-0000-4000-8000-000000000001','troly','binh-minh',pg_temp.guser(2),0,
    'processing',1,pg_temp.guser(111),now()+interval '5 minutes');
select is(atum.persist_mention_turn_reply(pg_temp.guser(110),pg_temp.guser(111),pg_temp.guser(112),'unsafe'),null::jsonb,'legacy publication rejects groups even before removal');
select lives_ok($$select atum.remove_group_participant(pg_temp.guser(1),pg_temp.room(),pg_temp.guser(2),pg_temp.guser(102))$$,'owner removes member');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.room() and user_id=pg_temp.guser(2)),2,'departure advances epoch');
select ok(not atum.desktop_is_conversation_member(pg_temp.guser(2),pg_temp.room()),'service member predicate denies departed user');
select throws_ok($$select atum.desktop_message_page(pg_temp.guser(2),pg_temp.room(),null,null,100)$$,'42501','forbidden','server history denies departed user');
select throws_ok($$select atum.desktop_send_message(pg_temp.guser(2),pg_temp.room(),gen_random_uuid(),'late','en',null,'{}',repeat('a',64))$$,'42501','forbidden','departed user cannot send');
select throws_ok($$select atum.desktop_edit_message(pg_temp.guser(2),pg_temp.message(),'late',1,gen_random_uuid(),repeat('a',64))$$,'42501','forbidden','departed user cannot edit');
select throws_ok($$select atum.desktop_recall_message(pg_temp.guser(2),pg_temp.message(),1,gen_random_uuid(),repeat('a',64))$$,'42501','forbidden','departed user cannot recall');
select throws_ok($$select atum.desktop_put_reaction(pg_temp.guser(2),pg_temp.message(),'x',true,gen_random_uuid(),repeat('a',64))$$,'42501','forbidden','departed user cannot react');
select throws_ok($$select atum.desktop_mark_read(pg_temp.guser(2),pg_temp.room(),pg_temp.message(),gen_random_uuid(),repeat('a',64))$$,'42501','forbidden','departed user cannot mark read');
select throws_ok($$select atum.desktop_set_conversation_state(pg_temp.guser(2),pg_temp.room(),true,false,false,gen_random_uuid(),repeat('a',64))$$,'42501','forbidden','departed user cannot change personal state');
select is(atum.desktop_search_messages(pg_temp.guser(2),'history',pg_temp.room(),null,null,null,100),'[]'::jsonb,'search cannot return departed room content');
select ok(not exists(select 1 from jsonb_array_elements(atum.desktop_sync(pg_temp.guser(2),(select (result->>'next_cursor_token')::uuid from group_cursor),100)->'changes') c
  where c->>'conversation_id'=pg_temp.room()::text and (c->>'operation'<>'delete' or c->'value'<>'null'::jsonb)), 'old sync cursor yields only content-free removal records');
set local role authenticated;
select ok(not atum.is_conversation_participant(pg_temp.room()),'auth wrapper denies departed user');
select ok(not atum.can_read_raw_conversation(pg_temp.room()),'raw conversation predicate denies departed user');
select ok(not atum.can_read_raw_message(pg_temp.room(),now()),'raw message predicate denies departed user');
select is((select count(*)::integer from atum.conversations where id=pg_temp.room()),0,'departed user cannot select conversation');
select is((select count(*)::integer from atum.conversation_participants where conversation_id=pg_temp.room()),0,'departed user cannot select roster');
select is((select count(*)::integer from atum.messages where conversation_id=pg_temp.room()),0,'departed user cannot select history');
select is((select count(*)::integer from atum.conversation_membership_events where conversation_id=pg_temp.room()),0,'departed user cannot select events');
reset role;
select is((select status from atum.specialist_turn_jobs where id=pg_temp.guser(110)),'failed','departure terminally cancels already-claimed work');
select is((select lease_token from atum.specialist_turn_jobs where id=pg_temp.guser(110)),null::uuid,'departure invalidates the lease');
select is(atum.persist_mention_turn_reply(pg_temp.guser(110),pg_temp.guser(111),pg_temp.guser(112),'unsafe'),null::jsonb,'stale provider completion cannot publish after removal');
-- Full history returns on rejoin; the old membership period remains distinct.
delete from atum.blocks where blocker_user_id=pg_temp.guser(2) and blocked_user_id=pg_temp.guser(3);
select lives_ok($$select atum.add_group_participant(pg_temp.guser(1),pg_temp.room(),pg_temp.guser(2),gen_random_uuid())$$,'departed member can rejoin');
select is((select membership_epoch::integer from atum.conversation_participants where conversation_id=pg_temp.room() and user_id=pg_temp.guser(2)),3,'rejoin advances epoch again');
select is(jsonb_array_length(atum.desktop_message_page(pg_temp.guser(2),pg_temp.room(),null,null,100)),1,'rejoined member receives full earlier history');
select is(atum.replay_dead_lettered_mention_job(pg_temp.guser(110)),false,'rejoin cannot replay a legacy room job');
select is(atum.persist_mention_turn_reply(pg_temp.guser(110),pg_temp.guser(111),pg_temp.guser(112),'unsafe'),null::jsonb,'rejoin cannot revive a stale completion');
select is((select count(*)::integer from atum.messages where id=pg_temp.guser(112)),0,'stale work produced no reply');
create temp table capped_room as select atum.create_group_conversation(pg_temp.guser(1),'Full room',
  array(select pg_temp.guser(n) from generate_series(2,32) n),gen_random_uuid()) result;
select throws_ok(format('select atum.add_group_participant(%L,%L,%L,gen_random_uuid())',pg_temp.guser(1),
  (select result->>'conversation_id' from capped_room),pg_temp.guser(33)),'22023','group_member_limit','33rd human is rejected');
select atum.retire_group_conversation(pg_temp.guser(1),(select (result->>'conversation_id')::uuid from capped_room),gen_random_uuid());
select throws_ok(format('select atum.desktop_send_message(%L,%L,gen_random_uuid(),%L,%L,null,%L,repeat(%L,64))',
  pg_temp.guser(1),(select result->>'conversation_id' from capped_room),'retired','en','{}','a'),
  '55000','group_retired','retired room is read-only');
select throws_ok(format('select atum.rename_group_conversation(%L,%L,%L,gen_random_uuid())',pg_temp.guser(1),
  (select result->>'conversation_id' from capped_room),'changed'),'55000','group_retired','retired room cannot be renamed');
select is(jsonb_array_length(atum.desktop_message_page(pg_temp.guser(1),(select (result->>'conversation_id')::uuid from capped_room),null,null,10)),0,'active members retain retired-room history access');
-- Creator fallback must not survive the creator transferring and leaving.
select atum.transfer_group_owner(pg_temp.guser(1),pg_temp.room(),pg_temp.guser(3),gen_random_uuid());
select atum.leave_group_conversation(pg_temp.guser(1),pg_temp.room(),gen_random_uuid());
select set_config('request.jwt.claim.sub',pg_temp.guser(1)::text,true);
set local role authenticated;
select is((select count(*)::integer from atum.conversations where id=pg_temp.room()),0,'former creator has no group ownership bypass');
reset role;
select is((select kind::text from atum.conversations where id=pg_temp.room()),'group','departures retain group kind');
select lives_ok($$delete from auth.users where id=pg_temp.guser(3)$$,'deleting owner transfers in the same transaction');
select is((select count(*)::integer from atum.conversation_participants where conversation_id=pg_temp.room() and role='owner' and left_at is null),1,'owner deletion retains one current owner');
select lives_ok('set constraints all immediate','owner deletion satisfies deferred invariant');
set constraints all deferred;
-- A group with two humans must never be reused as their DM.
create temp table pair_room as select atum.create_group_conversation(pg_temp.guser(1),'Pair room',array[pg_temp.guser(5)],gen_random_uuid()) result;
select isnt(atum.ensure_direct_conversation(pg_temp.guser(1),pg_temp.guser(5)),(select (result->>'conversation_id')::uuid from pair_room),'direct resolver excludes two-person group');
select isnt(atum.social_direct_thread_id(pg_temp.guser(1),pg_temp.guser(5)),(select (result->>'conversation_id')::uuid from pair_room),'social direct resolver excludes group');
select throws_ok(format('select atum.desktop_p2p_history_sync_v1(%L,%L,null,10)',pg_temp.guser(1),(select result->>'conversation_id' from pair_room)),'42501','forbidden','P2P history excludes group');
select atum.remove_group_participant(pg_temp.guser(1),(select (result->>'conversation_id')::uuid from pair_room),pg_temp.guser(5),gen_random_uuid());
select lives_ok($$delete from auth.users where id=pg_temp.guser(1)$$,'last owner deletion retires rooms without successors');
select ok((select retired_at is not null from atum.conversations where id=(select (result->>'conversation_id')::uuid from pair_room)),'room with no successor is retired');
select lives_ok('set constraints all immediate','last owner retirement satisfies invariant');
select * from finish();
rollback;
