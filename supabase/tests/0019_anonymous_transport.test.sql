begin;

create extension if not exists pgtap with schema extensions;
select plan(25);

select ok(
  not has_function_privilege('authenticated', 'atum.list_anonymous_conversations(uuid)', 'EXECUTE'),
  'anonymous roster projection is service-only'
);
select ok(
  not has_function_privilege('authenticated', 'atum.get_anonymous_conversation_history(uuid,uuid,timestamptz,uuid,integer)', 'EXECUTE'),
  'anonymous history projection is service-only'
);
select ok(
  not has_function_privilege('authenticated', 'atum.send_anonymous_message(uuid,uuid,uuid,text,uuid)', 'EXECUTE'),
  'anonymous send primitive is service-only'
);

select set_config('test.transport_alice', gen_random_uuid()::text, true);
select set_config('test.transport_bob', gen_random_uuid()::text, true);
select set_config('test.transport_conversation', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values
  (current_setting('test.transport_alice')::uuid, 'transport-alice@example.test', now(), now()),
  (current_setting('test.transport_bob')::uuid, 'transport-bob@example.test', now(), now());
insert into atum.conversations (id, user_id, specialist, mode, policy_id)
values (
  current_setting('test.transport_conversation')::uuid,
  null,
  null,
  'anonymous',
  'anonymous.transport.v1'
);
insert into atum.conversation_participants (conversation_id, participant_type, user_id) values
  (current_setting('test.transport_conversation')::uuid, 'user', current_setting('test.transport_alice')::uuid),
  (current_setting('test.transport_conversation')::uuid, 'user', current_setting('test.transport_bob')::uuid);
insert into atum.conversation_participant_settings (conversation_id, user_id, anon_key) values
  (current_setting('test.transport_conversation')::uuid, current_setting('test.transport_alice')::uuid, 'p1'),
  (current_setting('test.transport_conversation')::uuid, current_setting('test.transport_bob')::uuid, 'p2');

select is(
  (select count(*)::integer from atum.list_anonymous_conversations(current_setting('test.transport_alice')::uuid)),
  1,
  'service roster returns the participant anonymous room'
);
select is(
  (select own_sender_key from atum.list_anonymous_conversations(current_setting('test.transport_alice')::uuid)),
  'p1',
  'roster returns only the viewer room-local sender key'
);
select is(
  (select can_send from atum.list_anonymous_conversations(current_setting('test.transport_alice')::uuid)),
  true,
  'an unblocked anonymous room is sendable'
);

select set_config('test.transport_message', gen_random_uuid()::text, true);
select set_config(
  'test.transport_result',
  atum.send_anonymous_message(
    current_setting('test.transport_alice')::uuid,
    current_setting('test.transport_message')::uuid,
    current_setting('test.transport_conversation')::uuid,
    'identity-free hello',
    null
  )::text,
  true
);
select is(current_setting('test.transport_result')::jsonb ->> 'sender_key', 'p1', 'send returns the room-local key');
select is(current_setting('test.transport_result')::jsonb ->> 'is_self', 'true', 'send marks the caller message as self');
select ok(
  not (current_setting('test.transport_result')::jsonb ?| array['sender_id', 'user_id', 'metadata', 'payload']),
  'send projection contains no identity or opaque database fields'
);
select is(
  (select sender_key from atum.get_anonymous_conversation_history(
    current_setting('test.transport_bob')::uuid,
    current_setting('test.transport_conversation')::uuid,
    null, null, 50
  )),
  'p1',
  'the peer sees the same stable room-local sender key'
);
select is(
  (select is_self from atum.get_anonymous_conversation_history(
    current_setting('test.transport_bob')::uuid,
    current_setting('test.transport_conversation')::uuid,
    null, null, 50
  )),
  false,
  'the peer projection computes self without exposing a UUID'
);

select set_config('test.transport_reply', gen_random_uuid()::text, true);
select atum.send_anonymous_message(
  current_setting('test.transport_bob')::uuid,
  current_setting('test.transport_reply')::uuid,
  current_setting('test.transport_conversation')::uuid,
  'safe reply',
  current_setting('test.transport_message')::uuid
);
select is(
  (select reply_sender_key from atum.get_anonymous_conversation_history(
    current_setting('test.transport_alice')::uuid,
    current_setting('test.transport_conversation')::uuid,
    null, null, 50
  ) where id = current_setting('test.transport_reply')::uuid),
  'p1',
  'reply context exposes only the original room-local sender key'
);
select is(
  (select reply_content from atum.get_anonymous_conversation_history(
    current_setting('test.transport_alice')::uuid,
    current_setting('test.transport_conversation')::uuid,
    null, null, 50
  ) where id = current_setting('test.transport_reply')::uuid),
  'identity-free hello',
  'reply context preserves the projected original content'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', current_setting('test.transport_alice'), true);
select set_config('request.jwt.claim.role', 'authenticated', true);
select is(
  (select count(*)::integer from atum.messages where conversation_id = current_setting('test.transport_conversation')::uuid),
  0,
  'raw anonymous message rows remain invisible'
);
select is(
  atum.can_receive_anonymous_live(current_setting('test.transport_conversation')::uuid),
  true,
  'an unblocked participant can subscribe to sanitized anonymous broadcasts'
);
select is(
  atum.can_use_conversation_live(current_setting('test.transport_conversation')::uuid),
  false,
  'the raw normal live channel stays closed for anonymous rooms'
);
select is(
  atum.anonymous_live_conversation_id(
    'conversation:' || current_setting('test.transport_conversation') || ':anonymous'
  ),
  current_setting('test.transport_conversation')::uuid,
  'the anonymous topic parser accepts only the canonical topic shape'
);
select is(
  atum.anonymous_live_conversation_id('conversation:not-a-uuid:anonymous'),
  null::uuid,
  'the anonymous topic parser rejects malformed identifiers without casting'
);
select is(
  atum.conversation_safety_topic_id(
    'conversation:' || current_setting('test.transport_conversation') || ':safety'
  ),
  current_setting('test.transport_conversation')::uuid,
  'the neutral safety topic has a strict conversation identifier'
);
select is(
  atum.can_receive_conversation_safety(current_setting('test.transport_conversation')::uuid),
  true,
  'a participant can receive neutral safety invalidations'
);
reset role;

select is(
  atum.set_conversation_block(
    current_setting('test.transport_alice')::uuid,
    current_setting('test.transport_conversation')::uuid,
    true
  ) ->> 'blocked',
  'true',
  'anonymous safety state blocks the peer relationship'
);
select throws_ok(
  format(
    $$select atum.send_anonymous_message(%L::uuid, %L::uuid, %L::uuid, 'blocked', null)$$,
    current_setting('test.transport_alice'), gen_random_uuid(), current_setting('test.transport_conversation')
  ),
  'P0001',
  'conversation_blocked',
  'blocked anonymous sends fail closed'
);
set local role authenticated;
select set_config('request.jwt.claim.sub', current_setting('test.transport_alice'), true);
select set_config('request.jwt.claim.role', 'authenticated', true);
select is(
  atum.can_receive_anonymous_live(current_setting('test.transport_conversation')::uuid),
  false,
  'blocking immediately closes the anonymous broadcast channel'
);
select is(
  atum.can_receive_conversation_safety(current_setting('test.transport_conversation')::uuid),
  true,
  'the neutral safety channel remains available after blocking'
);
reset role;

update atum.conversation_participant_settings
set cleared_at = now()
where conversation_id = current_setting('test.transport_conversation')::uuid
  and user_id = current_setting('test.transport_bob')::uuid;
select is(
  (select count(*)::integer from atum.get_anonymous_conversation_history(
    current_setting('test.transport_bob')::uuid,
    current_setting('test.transport_conversation')::uuid,
    null, null, 50
  )),
  0,
  'clear history is enforced inside the server projection'
);

select * from finish();
rollback;
