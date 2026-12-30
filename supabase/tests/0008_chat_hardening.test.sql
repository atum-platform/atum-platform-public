begin;

create extension if not exists pgtap with schema extensions;
select plan(25);

select set_config(
  'test.alice_id',
  (select id::text from auth.users where email = 'atum-alice@example.test'),
  true
);
select set_config(
  'test.bob_id',
  (select id::text from auth.users where email = 'atum-bob@example.test'),
  true
);
select set_config(
  'test.conversation_id',
  (
    select alice.conversation_id::text
    from atum.conversation_participants alice
    join atum.conversation_participants bob using (conversation_id)
    where alice.user_id = current_setting('test.alice_id')::uuid
      and bob.user_id = current_setting('test.bob_id')::uuid
    limit 1
  ),
  true
);

select ok(current_setting('test.alice_id', true) <> '', 'Alice was seeded through GoTrue admin');
select ok(current_setting('test.bob_id', true) <> '', 'Bob was seeded through GoTrue admin');
select ok(current_setting('test.conversation_id', true) <> '', 'the deterministic direct conversation exists');

select is(
  (select is_nullable from information_schema.columns where table_schema = 'atum' and table_name = 'conversations' and column_name = 'user_id'),
  'YES',
  'conversation ownership may be cleared without deleting history'
);
select is(
  (select confdeltype::text from pg_constraint where conname = 'conversations_user_id_fkey' and conrelid = 'atum.conversations'::regclass),
  'n',
  'account deletion uses ON DELETE SET NULL'
);
select ok(not has_table_privilege('authenticated', 'atum.conversations', 'UPDATE'), 'authenticated cannot update shared conversations');
select ok(not has_table_privilege('authenticated', 'atum.conversations', 'DELETE'), 'authenticated cannot delete shared conversations');
select ok(not has_table_privilege('authenticated', 'atum.conversation_participants', 'DELETE'), 'authenticated cannot delete participant rows');
select ok(not has_column_privilege('authenticated', 'atum.conversation_participants', 'archived_at', 'UPDATE'), 'browser archive timestamps are server-owned');
select ok(not has_column_privilege('authenticated', 'atum.conversation_participants', 'read_at', 'UPDATE'), 'browser read timestamps are server-owned');
select ok(not has_table_privilege('authenticated', 'atum.rate_limits', 'SELECT'), 'rate-limit counters are not browser-readable');
select ok(not has_function_privilege('authenticated', 'atum.check_rate_limit(text,integer,integer)', 'EXECUTE'), 'rate-limit RPC is service-only');

update atum.conversation_participants
set archived_at = now()
where conversation_id = current_setting('test.conversation_id')::uuid
  and user_id in (current_setting('test.alice_id')::uuid, current_setting('test.bob_id')::uuid);

set local role authenticated;
select set_config('request.jwt.claim.sub', current_setting('test.alice_id'), true);
select set_config('request.jwt.claim.role', 'authenticated', true);

select throws_ok(
  format(
    'update atum.conversation_participants set archived_at = now() where conversation_id = %L::uuid and user_id = %L::uuid',
    current_setting('test.conversation_id'),
    current_setting('test.alice_id')
  ),
  '42501',
  'permission denied for table conversation_participants',
  'browser cannot clock its own archive timestamp'
);
select isnt(
  (select archived_at from atum.conversation_participants where conversation_id = current_setting('test.conversation_id')::uuid and user_id = current_setting('test.alice_id')::uuid),
  null::timestamptz,
  'rejected browser write leaves the server timestamp unchanged'
);
select throws_ok(
  format(
    'update atum.conversation_participants set archived_at = now() where conversation_id = %L::uuid and user_id = %L::uuid',
    current_setting('test.conversation_id'),
    current_setting('test.bob_id')
  ),
  '42501',
  'permission denied for table conversation_participants',
  'browser cannot clock the counterpart archive timestamp'
);

reset role;

select lives_ok(
  format(
    $$insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
      select gen_random_uuid(), %L::uuid, 'user', %L, 'message ' || value
      from generate_series(1, 12) value$$,
    current_setting('test.conversation_id'),
    current_setting('test.alice_id')
  ),
  'the first 12 messages in a minute are accepted'
);
select throws_ok(
  format(
    $$insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
      values (gen_random_uuid(), %L::uuid, 'user', %L, 'message 13')$$,
    current_setting('test.conversation_id'),
    current_setting('test.alice_id')
  ),
  'P0001',
  'rate_limit_exceeded',
  'the 13th message is rejected inside Postgres'
);
select is(
  (select archived_at from atum.conversation_participants where conversation_id = current_setting('test.conversation_id')::uuid and user_id = current_setting('test.bob_id')::uuid),
  null::timestamptz,
  'an incoming message automatically unarchives the recipient'
);
select isnt(
  (select archived_at from atum.conversation_participants where conversation_id = current_setting('test.conversation_id')::uuid and user_id = current_setting('test.alice_id')::uuid),
  null::timestamptz,
  'sending does not unarchive the sender'
);
select cmp_ok(
  (select updated_at from atum.conversations where id = current_setting('test.conversation_id')::uuid),
  '>=',
  (select max(created_at) from atum.messages where conversation_id = current_setting('test.conversation_id')::uuid),
  'message insertion bumps roster ordering with server time'
);

reset role;

select is(
  atum.live_conversation_id('conversation:' || current_setting('test.conversation_id') || ':live'),
  current_setting('test.conversation_id')::uuid,
  'a valid live topic yields its conversation id'
);
select is(atum.live_conversation_id('conversation:not-a-uuid:live'), null::uuid, 'malformed live topics fail closed');
select is(atum.live_conversation_id('conversation:' || current_setting('test.conversation_id')), null::uuid, 'ordinary delivery topics are not live topics');
select ok(
  exists (select 1 from pg_policies where schemaname = 'realtime' and tablename = 'messages' and policyname = 'conversation participants receive live events'),
  'Realtime live receive policy exists'
);
select ok(
  exists (select 1 from pg_policies where schemaname = 'realtime' and tablename = 'messages' and policyname = 'conversation participants send live events'),
  'Realtime live send policy exists'
);

select * from finish();
rollback;
