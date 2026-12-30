begin;

create extension if not exists pgtap with schema extensions;
select no_plan();

create function pg_temp.group_client_user(n integer) returns uuid language sql immutable as $$
  select ('89000000-0000-4000-8000-' || lpad(n::text, 12, '0'))::uuid;
$$;

insert into auth.users(id,email,created_at,updated_at)
  select pg_temp.group_client_user(n), 'group-client-' || n || '@example.test', now(), now()
  from generate_series(1,4) n;
insert into atum.handles(user_id,handle,display_name)
  select pg_temp.group_client_user(n), 'group-client-' || n, 'Group Client ' || n
  from generate_series(1,4) n;
insert into atum.contacts(owner_user_id,contact_user_id)
  select pg_temp.group_client_user(1), pg_temp.group_client_user(n) from generate_series(2,4) n;
update atum_private.account_membership_runtime_settings set data_access_enforced=false;

select ok(not has_function_privilege('authenticated',
  'atum.desktop_group_capabilities()', 'EXECUTE'), 'group capabilities are service-only');
select ok(has_function_privilege('service_role',
  'atum.desktop_group_capabilities()', 'EXECUTE'), 'hosted service can read group capabilities');
select ok(not has_function_privilege('authenticated',
  'atum.desktop_group_detail(uuid,uuid,timestamp with time zone,uuid,integer)', 'EXECUTE'),
  'group detail cannot be called with a spoofed actor');
select ok(has_function_privilege('service_role',
  'atum.desktop_group_detail(uuid,uuid,timestamp with time zone,uuid,integer)', 'EXECUTE'),
  'hosted service can read bounded group detail');
select ok(not has_function_privilege('authenticated',
  'atum.report_group_conversation(uuid,uuid,uuid,uuid,uuid,atum.report_reason,text)', 'EXECUTE'),
  'group report cannot be called with a spoofed actor');
select ok(has_function_privilege('service_role',
  'atum.report_group_conversation(uuid,uuid,uuid,uuid,uuid,atum.report_reason,text)', 'EXECUTE'),
  'hosted service can submit an evidence-bound group report');
select ok(not has_function_privilege('authenticated',
  'atum.desktop_sync_v2(uuid,uuid,integer,boolean)', 'EXECUTE'), 'group sync cannot be called with a spoofed actor');
select ok(has_function_privilege('service_role',
  'atum.desktop_sync_v2(uuid,uuid,integer,boolean)', 'EXECUTE'), 'hosted service can choose its negotiated sync contract');
select ok((select pg_get_constraintdef(c.oid) like '%group_events%'
  from pg_catalog.pg_constraint c
  where c.conrelid='atum.desktop_messaging_cursors'::regclass
    and c.conname='desktop_messaging_cursors_cursor_kind_check'),
  'opaque cursor authority reserves a group-events kind');

create temporary table group_client_legacy_p2p_sync(result jsonb);
insert into group_client_legacy_p2p_sync
  select atum.desktop_p2p_history_sync_v1(
    pg_temp.group_client_user(1),
    atum.ensure_direct_conversation(pg_temp.group_client_user(1), pg_temp.group_client_user(2)),
    null,
    1
  );
select ok(exists(
  select 1
  from atum.desktop_messaging_cursors cursor
  where cursor.token = (select (result->>'next_cursor_token')::uuid from group_client_legacy_p2p_sync)
    and cursor.user_id = pg_temp.group_client_user(1)
    and cursor.cursor_kind = 'p2p_history'
), 'legacy P2P history sync still persists its cursor after the group migration');

select is(atum.desktop_group_capabilities()->>'contract', 'atum.group-conversations/1',
  'capability response identifies the frozen group contract');
select is((atum.desktop_group_capabilities()->>'creation_enabled')::boolean, false,
  'creation capability defaults disabled');
select is((atum.desktop_group_capabilities()->>'human_member_limit')::integer, 32,
  'capability response freezes the human member limit');
select throws_ok($$select atum.create_group_conversation(pg_temp.group_client_user(1),'Disabled',
  array[pg_temp.group_client_user(2)],gen_random_uuid())$$,
  '55000','group_creation_disabled','creation remains disabled until explicitly enabled in this transaction');

update atum_private.group_runtime_settings set creation_enabled=true;
create temporary table group_client_fixture(result jsonb);
insert into group_client_fixture select atum.create_group_conversation(pg_temp.group_client_user(1),' Client room ',
  array[pg_temp.group_client_user(2),pg_temp.group_client_user(3)],gen_random_uuid());
create function pg_temp.group_client_room() returns uuid language sql stable as $$
  select (result->>'conversation_id')::uuid from group_client_fixture;
$$;

select is((select kind::text from atum.conversations where id=pg_temp.group_client_room()), 'group',
  'fixture is an immutable human group');
select is((atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room())->'group'->>'title'),
  'Client room', 'detail projects the normalized immutable title');
select is(jsonb_array_length(atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room())->'group'->'members'), 3,
  'detail projects all three current human members');
select is((atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room())->'group'->>'membership_epoch')::integer, 1,
  'detail projects the caller membership epoch');
select ok((atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room())->'group'->>'revision')::bigint > 0,
  'detail projects a positive room revision');
select is(jsonb_array_length(atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room())->'events'), 1,
  'detail includes the creation event by default');
select throws_ok($$select atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room(),now(),null,100)$$,
  '22023','invalid_request','partial event cursor is rejected explicitly');
select throws_ok($$select atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room(),null,null,null)$$,
  '22023','invalid_request','null event limit is rejected explicitly');
select throws_ok($$select atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room(),null,null,102)$$,
  '22023','invalid_request','event limit is bounded');

create temporary table group_client_before_rename(revision bigint);
insert into group_client_before_rename select group_revision from atum.conversations where id=pg_temp.group_client_room();
select lives_ok($$select atum.rename_group_conversation(pg_temp.group_client_user(1),pg_temp.group_client_room(),
  'Renamed room',gen_random_uuid())$$, 'rename records an event for the detail timeline');
create temporary table group_client_newest_event(created_at timestamptz,event_id uuid);
insert into group_client_newest_event
  select (event->>'created_at')::timestamptz,(event->>'id')::uuid
  from jsonb_array_elements(atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room(),null,null,1)->'events') event;
select ok((atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room(),null,null,1)->'events'->0->>'kind')
  in ('created','renamed'), 'newest event page contains a room membership event');
select is(jsonb_array_length(atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room(),
  (select created_at from group_client_newest_event),(select event_id from group_client_newest_event),100)->'events'),1,
  'event cursor is scoped to the same room and returns the remaining history');
select isnt((atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room(),
  (select created_at from group_client_newest_event),(select event_id from group_client_newest_event),100)->'events'->0->>'id'),
  (select event_id::text from group_client_newest_event), 'event cursor never repeats its boundary event');
select ok((select group_revision from atum.conversations where id=pg_temp.group_client_room()) >
  (select revision from group_client_before_rename), 'membership-event trigger advances the room revision');

create temporary table group_client_message(result jsonb);
insert into group_client_message select atum.desktop_send_message(pg_temp.group_client_user(3),pg_temp.group_client_room(),
  gen_random_uuid(),'needle in the human room','en',null,'{}',repeat('a',64));
create function pg_temp.group_client_message() returns uuid language sql stable as $$
  select (result#>>'{message,id}')::uuid from group_client_message;
$$;
select is(jsonb_array_length(atum.desktop_search_messages_v2(pg_temp.group_client_user(2),'needle',
  pg_temp.group_client_room(),null,null,null,100,true)),1,
  'negotiated search includes authorized group content');
select is(atum.desktop_search_messages_v2(pg_temp.group_client_user(2),'needle',pg_temp.group_client_room(),null,null,null,100,false),
  '[]'::jsonb, 'legacy search excludes group content even with a group target');

create temporary table group_client_legacy_sync(result jsonb);
insert into group_client_legacy_sync select atum.desktop_sync_v2(pg_temp.group_client_user(2),null,500,false);
select ok(not exists(select 1 from jsonb_array_elements((select result from group_client_legacy_sync)->'changes') change
  where change->>'conversation_id'=pg_temp.group_client_room()::text),
  'legacy sync advances past and omits every group change');
select lives_ok($$select atum.desktop_sync_v2(pg_temp.group_client_user(2),
  (select (result->>'next_cursor_token')::uuid from group_client_legacy_sync),500,false)$$,
  'legacy sync cursor remains usable with its original contract');
select throws_ok($$select atum.desktop_sync_v2(pg_temp.group_client_user(2),
  (select (result->>'next_cursor_token')::uuid from group_client_legacy_sync),500,true)$$,
  'P0001','sync_cursor_expired','changing the negotiated group contract resets sync cursor scope');
select ok(exists(select 1 from jsonb_array_elements(atum.desktop_sync_v2(pg_temp.group_client_user(2),null,500,true)->'changes') change
  where change->>'conversation_id'=pg_temp.group_client_room()::text),
  'negotiated sync exposes group changes to a current member');

create temporary table group_client_report(result jsonb);
insert into group_client_report select atum.report_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),
  pg_temp.group_client_user(1001),pg_temp.group_client_user(3),null,'harassment','evidence only');
select is((select result->>'blocked' from group_client_report)::boolean,false,
  'member report records evidence without implicitly blocking a peer');
select is((select count(*)::integer from atum.blocks where blocker_user_id=pg_temp.group_client_user(2)
  and blocked_user_id=pg_temp.group_client_user(3)),0, 'group report creates no hidden block');
select is((atum.report_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),pg_temp.group_client_user(1001),
  pg_temp.group_client_user(3),null,'harassment','evidence only')->>'replayed')::boolean,true,
  'same report operation replays without duplicating evidence');
select is((select count(*)::integer from atum.reports where reporter_user_id=pg_temp.group_client_user(2)
  and client_report_id=pg_temp.group_client_user(1001)),1, 'report replay leaves one durable evidence row');
select throws_ok($$select atum.report_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),
  pg_temp.group_client_user(1001),pg_temp.group_client_user(3),null,'spam','changed bytes')$$,
  '23505','idempotency_conflict','changed report bytes cannot reuse an operation id');
select throws_ok($$select atum.report_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),
  gen_random_uuid(),pg_temp.group_client_user(3),pg_temp.group_client_message(),'spam',null)$$,
  '22023','invalid_request','report request requires exactly one member or canonical message target');
select throws_ok($$select atum.report_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),
  gen_random_uuid(),null,null,'spam',null)$$,
  '22023','invalid_request','report request rejects an absent target');
select is((atum.report_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),pg_temp.group_client_user(1002),
  null,pg_temp.group_client_message(),'unsafe','canonical message')->>'blocked')::boolean,false,
  'canonical message target resolves its author without implicit blocking');
select throws_ok($$select atum.report_group_conversation(pg_temp.group_client_user(4),pg_temp.group_client_room(),
  gen_random_uuid(),pg_temp.group_client_user(3),null,'spam',null)$$,
  '42501','forbidden','outsider cannot submit group evidence');
select throws_ok($$select atum.report_group_conversation(pg_temp.group_client_user(4),pg_temp.group_client_room(),
  gen_random_uuid(),null,pg_temp.group_client_message(),'spam',null)$$,
  '42501','forbidden','outsider cannot distinguish a real message report target');
select throws_ok($$select atum.report_group_conversation(pg_temp.group_client_user(4),pg_temp.group_client_room(),
  gen_random_uuid(),null,gen_random_uuid(),'spam',null)$$,
  '42501','forbidden','outsider gets the same denial for a nonexistent message target');
select throws_ok($$select atum.report_group_conversation(pg_temp.group_client_user(4),gen_random_uuid(),
  gen_random_uuid(),null,pg_temp.group_client_message(),'spam',null)$$,
  '42501','forbidden','outsider gets the same denial for a message paired with a nonexistent room');
delete from atum.messages where id=pg_temp.group_client_message();
select is((atum.report_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),pg_temp.group_client_user(1002),
  null,pg_temp.group_client_message(),'unsafe','canonical message')->>'replayed')::boolean,true,
  'a committed message report replays after its source is deleted');

select lives_ok($$select atum.retire_group_conversation(pg_temp.group_client_user(1),pg_temp.group_client_room(),gen_random_uuid())$$,
  'owner can retire the room');
select is((atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room())->'group'->>'retired_at') is not null,true,
  'retired room stays readable by an active member');
select is((atum.report_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),gen_random_uuid(),
  pg_temp.group_client_user(3),null,'other','retired evidence')->>'blocked')::boolean,false,
  'retired room still accepts evidence reports from active members');
select lives_ok($$select atum.leave_group_conversation(pg_temp.group_client_user(2),pg_temp.group_client_room(),gen_random_uuid())$$,
  'retired room still lets a current member leave');
select throws_ok($$select atum.desktop_group_detail(pg_temp.group_client_user(2),pg_temp.group_client_room())$$,
  '42501','forbidden','departed member loses group detail access');

select * from finish();
rollback;
