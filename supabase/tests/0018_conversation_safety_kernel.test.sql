begin;

create extension if not exists pgtap with schema extensions;
select plan(55);

select ok(to_regclass('atum.blocks') is not null, 'global block table exists');
select ok(to_regclass('atum.reports') is not null, 'durable moderation report table exists');
select ok(
  exists (
    select 1
    from information_schema.columns
    where table_schema = 'atum'
      and table_name = 'conversations'
      and column_name = 'mode'
  ),
  'conversations have a mode seam'
);
select is(
  (select column_default from information_schema.columns where table_schema = 'atum' and table_name = 'conversations' and column_name = 'mode'),
  '''normal''::atum.conversation_mode',
  'conversation mode defaults to normal'
);
select ok(not has_table_privilege('authenticated', 'atum.blocks', 'SELECT'), 'raw block identities are not browser-readable');
select ok(not has_table_privilege('authenticated', 'atum.blocks', 'INSERT'), 'browser cannot forge a block row');
select ok(not has_table_privilege('authenticated', 'atum.reports', 'SELECT'), 'moderation evidence is not browser-readable');
select ok(not has_table_privilege('authenticated', 'atum.reports', 'INSERT'), 'browser cannot forge moderation evidence');
select ok(to_regclass('atum.conversation_participant_settings') is not null, 'private participant settings table exists');
select ok(not has_table_privilege('authenticated', 'atum.conversation_participant_settings', 'SELECT'), 'peer mute, clear, and pseudonym state is private');
select ok(not has_table_privilege('authenticated', 'atum.conversation_participant_settings', 'INSERT'), 'browser cannot forge participant settings');
select ok(not has_table_privilege('authenticated', 'atum.conversation_participant_settings', 'UPDATE'), 'browser cannot clock participant settings');
select ok(not has_function_privilege('authenticated', 'atum.set_conversation_block(uuid,uuid,boolean)', 'EXECUTE'), 'block mutation RPC is service-only');
select ok(not has_function_privilege('authenticated', 'atum.report_conversation(uuid,uuid,uuid,atum.report_reason,text,uuid,boolean)', 'EXECUTE'), 'report RPC is service-only');
select ok(not has_table_privilege('service_role', 'atum.reports', 'DELETE'), 'even the service role cannot hard-delete report evidence');

select set_config('test.safety_alice', (select id::text from auth.users where email = 'atum-alice@example.test'), true);
select set_config('test.safety_bob', (select id::text from auth.users where email = 'atum-bob@example.test'), true);
with inserted as (
  insert into atum.conversations (user_id)
  values (current_setting('test.safety_alice')::uuid)
  returning id
)
select set_config('test.safety_owner_only', id::text, true) from inserted;

set local role authenticated;
select set_config('request.jwt.claim.sub', current_setting('test.safety_alice'), true);
select set_config('request.jwt.claim.role', 'authenticated', true);
select is(
  (select count(*)::integer from atum.conversations where id = current_setting('test.safety_owner_only')::uuid),
  1,
  'legacy normal owners retain conversation visibility without a participant row'
);
reset role;

select set_config(
  'test.safety_direct',
  (
    select alice.conversation_id::text
    from atum.conversation_participants alice
    join atum.conversation_participants bob using (conversation_id)
    where alice.user_id = current_setting('test.safety_alice')::uuid
      and bob.user_id = current_setting('test.safety_bob')::uuid
    limit 1
  ),
  true
);
select is(
  (select mode::text from atum.conversations where id = current_setting('test.safety_direct')::uuid),
  'normal',
  'existing direct conversations remain normal'
);

select is(
  atum.set_conversation_block(
    current_setting('test.safety_alice')::uuid,
    current_setting('test.safety_direct')::uuid,
    true
  ) ->> 'blocked',
  'true',
  'a participant can block the one peer through the server RPC'
);
select is(
  (select count(*)::integer from atum.blocks
    where blocker_user_id = current_setting('test.safety_alice')::uuid
      and blocked_user_id = current_setting('test.safety_bob')::uuid),
  1,
  'the directional block is durable'
);
select throws_ok(
  format(
    $$insert into atum.messages (conversation_id, sender_type, sender_id, content)
      values (%L::uuid, 'user', %L, 'blocked Alice send')$$,
    current_setting('test.safety_direct'), current_setting('test.safety_alice')
  ),
  'P0001',
  'interaction_blocked',
  'the blocker cannot send across the block'
);
select throws_ok(
  format(
    $$insert into atum.messages (conversation_id, sender_type, sender_id, content)
      values (%L::uuid, 'user', %L, 'blocked Bob send')$$,
    current_setting('test.safety_direct'), current_setting('test.safety_bob')
  ),
  'P0001',
  'interaction_blocked',
  'the blocked peer cannot send across the block'
);
select throws_ok(
  format(
    'select atum.ensure_direct_conversation(%L::uuid, %L::uuid)',
    current_setting('test.safety_alice'), current_setting('test.safety_bob')
  ),
  'P0001',
  'interaction_blocked',
  'blocked peers cannot open or recreate a direct conversation'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', current_setting('test.safety_alice'), true);
select set_config('request.jwt.claim.role', 'authenticated', true);
select is(
  atum.can_use_conversation_live(current_setting('test.safety_direct')::uuid),
  false,
  'blocking closes the private typing/presence channel'
);
reset role;

select is(
  atum.set_conversation_block(
    current_setting('test.safety_alice')::uuid,
    current_setting('test.safety_direct')::uuid,
    false
  ) ->> 'blocked',
  'false',
  'the blocker can explicitly unblock'
);
select lives_ok(
  format(
    $$insert into atum.messages (conversation_id, sender_type, sender_id, content)
      values (%L::uuid, 'user', %L, 'unblocked send')$$,
    current_setting('test.safety_direct'), current_setting('test.safety_alice')
  ),
  'message delivery resumes after unblock'
);

select set_config('test.clear_before', gen_random_uuid()::text, true);
select set_config('test.clear_after', gen_random_uuid()::text, true);
insert into atum.conversation_participant_settings (conversation_id, user_id, cleared_at)
values (
  current_setting('test.safety_direct')::uuid,
  current_setting('test.safety_alice')::uuid,
  now()
);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content, created_at) values
  (current_setting('test.clear_before')::uuid, current_setting('test.safety_direct')::uuid, 'user', current_setting('test.safety_bob'), 'before clear', now() - interval '1 minute'),
  (current_setting('test.clear_after')::uuid, current_setting('test.safety_direct')::uuid, 'user', current_setting('test.safety_bob'), 'after clear', now() + interval '1 second');

set local role authenticated;
select set_config('request.jwt.claim.sub', current_setting('test.safety_alice'), true);
select set_config('request.jwt.claim.role', 'authenticated', true);
select is(
  (select count(*)::integer from atum.messages where id in (
    current_setting('test.clear_before')::uuid, current_setting('test.clear_after')::uuid
  )),
  1,
  'clear hides only messages at or before the viewer watermark'
);
select set_config('request.jwt.claim.sub', current_setting('test.safety_bob'), true);
select is(
  (select count(*)::integer from atum.messages where id in (
    current_setting('test.clear_before')::uuid, current_setting('test.clear_after')::uuid
  )),
  2,
  'one participant clearing history does not erase the peer copy'
);
reset role;

select set_config('test.safety_report', gen_random_uuid()::text, true);
select set_config(
  'test.safety_report_result',
  atum.report_conversation(
    current_setting('test.safety_alice')::uuid,
    current_setting('test.safety_direct')::uuid,
    current_setting('test.safety_report')::uuid,
    'harassment',
    'Repeated unwanted messages',
    current_setting('test.clear_after')::uuid,
    true
  )::text,
  true
);
select is(current_setting('test.safety_report_result')::jsonb ->> 'blocked', 'true', 'reporting can atomically auto-block');
select is(
  (select count(*)::integer from atum.reports where client_report_id = current_setting('test.safety_report')::uuid),
  1,
  'one immutable report row is created'
);
select is(
  atum.report_conversation(
    current_setting('test.safety_alice')::uuid,
    current_setting('test.safety_direct')::uuid,
    current_setting('test.safety_report')::uuid,
    'harassment',
    'Repeated unwanted messages',
    current_setting('test.clear_after')::uuid,
    true
  ) ->> 'report_id',
  current_setting('test.safety_report_result')::jsonb ->> 'report_id',
  'an exact report replay returns the canonical report'
);
select throws_ok(
  format(
    $$select atum.report_conversation(%L::uuid, %L::uuid, %L::uuid, 'spam', null, null, true)$$,
    current_setting('test.safety_alice'), current_setting('test.safety_direct'), current_setting('test.safety_report')
  ),
  '23505',
  'report_idempotency_conflict',
  'a report key cannot be replayed with different evidence'
);
select is(
  (select count(*)::integer from atum.blocks
    where blocker_user_id = current_setting('test.safety_alice')::uuid
      and blocked_user_id = current_setting('test.safety_bob')::uuid),
  1,
  'auto-block and report commit together'
);
select throws_ok(
  format(
    $$update atum.reports set reason = 'spam' where client_report_id = %L::uuid$$,
    current_setting('test.safety_report')
  ),
  '22023',
  'report evidence is immutable',
  'moderation evidence cannot be rewritten'
);
select lives_ok(
  format(
    $$update atum.reports set status = 'reviewed', reviewed_at = now() where client_report_id = %L::uuid$$,
    current_setting('test.safety_report')
  ),
  'review status remains an explicit server-owned mutation'
);
delete from auth.users where id = current_setting('test.safety_bob')::uuid;
select is(
  (select count(*)::integer from atum.reports where client_report_id = current_setting('test.safety_report')::uuid),
  1,
  'account deletion preserves the moderation report'
);
select is(
  (select reported_user_id from atum.reports where client_report_id = current_setting('test.safety_report')::uuid),
  null::uuid,
  'account deletion may null only its FK-owned report identity reference'
);

select set_config('test.anon_alice', gen_random_uuid()::text, true);
select set_config('test.anon_bob', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values
  (current_setting('test.anon_alice')::uuid, 'atum-anon-alice@example.test', now(), now()),
  (current_setting('test.anon_bob')::uuid, 'atum-anon-bob@example.test', now(), now());

select throws_ok(
  $$insert into atum.conversations (user_id, mode, policy_id)
    values (null, 'anonymous', 'anonymous.match')$$,
  '23514',
  'new row for relation "conversations" violates check constraint "conversations_mode_policy_check"',
  'anonymous policy IDs must be explicitly versioned'
);

select set_config('test.anon_conversation', gen_random_uuid()::text, true);
insert into atum.conversations (id, user_id, specialist, mode, policy_id)
values (
  current_setting('test.anon_conversation')::uuid,
  null,
  null,
  'anonymous',
  'anonymous.match.v1'
);
select is(
  (select mode::text from atum.conversations where id = current_setting('test.anon_conversation')::uuid),
  'anonymous',
  'the dormant anonymous mode has a valid database shape'
);
select throws_ok(
  format(
    $$insert into atum.conversation_participants
      (conversation_id, participant_type, user_id, display_name)
      values (%L::uuid, 'user', %L::uuid, 'Real identity')$$,
    current_setting('test.anon_conversation'), current_setting('test.anon_alice')
  ),
  '22023',
  'invalid anonymous participant',
  'identity display names cannot enter anonymous participant rows'
);
insert into atum.conversation_participants
  (conversation_id, participant_type, user_id)
values
  (current_setting('test.anon_conversation')::uuid, 'user', current_setting('test.anon_alice')::uuid),
  (current_setting('test.anon_conversation')::uuid, 'user', current_setting('test.anon_bob')::uuid);
insert into atum.conversation_participant_settings (conversation_id, user_id, anon_key)
values
  (current_setting('test.anon_conversation')::uuid, current_setting('test.anon_alice')::uuid, 'p1'),
  (current_setting('test.anon_conversation')::uuid, current_setting('test.anon_bob')::uuid, 'p2');
select is(
  (select count(*)::integer from atum.conversation_participants where conversation_id = current_setting('test.anon_conversation')::uuid),
  2,
  'an anonymous room has exactly two pseudonymous user participants'
);
select is(
  (select count(*)::integer from atum.conversation_participant_settings
    where conversation_id = current_setting('test.anon_conversation')::uuid and anon_key is not null),
  2,
  'both anonymous participants have a private room-local pseudonym'
);
select throws_ok(
  format(
    $$update atum.conversations set mode = 'normal', policy_id = null where id = %L::uuid$$,
    current_setting('test.anon_conversation')
  ),
  '22023',
  'conversation mode and policy are immutable',
  'anonymous identity semantics cannot be changed in place'
);
select throws_ok(
  format(
    $$insert into atum.messages (conversation_id, sender_type, sender_id, content)
      values (%L::uuid, 'assistant', 'troly', 'identity-bearing AI output')$$,
    current_setting('test.anon_conversation')
  ),
  '22023',
  'anonymous conversations do not allow AI or specialist messages',
  'AI output is impossible in anonymous rooms'
);
select throws_ok(
  format(
    $$insert into atum.messages (conversation_id, sender_type, sender_id, content, metadata)
      values (%L::uuid, 'user', %L, 'forged metadata', jsonb_build_object('assistant_of', %L))$$,
    current_setting('test.anon_conversation'), current_setting('test.anon_alice'), current_setting('test.anon_alice')
  ),
  '22023',
  'invalid anonymous message',
  'identity-bearing message metadata is rejected before persistence'
);
select lives_ok(
  format(
    $$insert into atum.messages (conversation_id, sender_type, sender_id, content)
      select %L::uuid, 'user', %L, 'anonymous message ' || value
      from generate_series(1, 6) value$$,
    current_setting('test.anon_conversation'), current_setting('test.anon_alice')
  ),
  'the conservative first six anonymous messages per minute are accepted'
);
select throws_ok(
  format(
    $$insert into atum.messages (conversation_id, sender_type, sender_id, content)
      values (%L::uuid, 'user', %L, 'anonymous message 7')$$,
    current_setting('test.anon_conversation'), current_setting('test.anon_alice')
  ),
  'P0001',
  'rate_limit_exceeded',
  'anonymous mode uses a tighter six-message limit'
);
select set_config(
  'test.anon_message',
  (select id::text from atum.messages
    where conversation_id = current_setting('test.anon_conversation')::uuid
    order by created_at, id limit 1),
  true
);
select throws_ok(
  format(
    $$update atum.messages set metadata = jsonb_build_object('assistant_of', %L)
      where id = %L::uuid$$,
    current_setting('test.anon_alice'), current_setting('test.anon_message')
  ),
  '22023',
  'invalid anonymous message',
  'identity metadata cannot be added to an anonymous message later'
);
select throws_ok(
  format(
    $$insert into atum.message_reactions (message_id, user_id, emoji)
      values (%L::uuid, %L::uuid, '👍')$$,
    current_setting('test.anon_message'), current_setting('test.anon_alice')
  ),
  '22023',
  'anonymous conversations do not allow reactions',
  'identity-bearing reaction rows cannot enter anonymous conversations'
);
select throws_ok(
  format(
    $$insert into atum.messages
      (conversation_id, sender_type, sender_id, content, forwarded_from_message_id)
      values (%L::uuid, 'user', %L, 'forwarded anonymous content', %L::uuid)$$,
    current_setting('test.safety_direct'), current_setting('test.safety_alice'), current_setting('test.anon_message')
  ),
  '22023',
  'anonymous messages cannot leave their conversation',
  'an anonymous message cannot be forwarded into a normal room'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', current_setting('test.anon_alice'), true);
select set_config('request.jwt.claim.role', 'authenticated', true);
select throws_ok(
  $$insert into atum.conversations (user_id, mode, policy_id)
    values (null, 'anonymous', 'anonymous.match.v1')$$,
  '42501',
  'permission denied for table conversations',
  'an authenticated browser cannot create an anonymous room'
);
select is(
  (select count(*)::integer from atum.conversations where id = current_setting('test.anon_conversation')::uuid),
  0,
  'raw anonymous conversation rows are hidden from PostgREST clients'
);
select is(
  (select count(*)::integer from atum.conversation_participants where conversation_id = current_setting('test.anon_conversation')::uuid),
  0,
  'raw anonymous participant rows are hidden from PostgREST clients'
);
select is(
  (select count(*)::integer from atum.messages where conversation_id = current_setting('test.anon_conversation')::uuid),
  0,
  'raw anonymous message rows cannot leak sender UUIDs through PostgREST or postgres_changes'
);
select is(
  atum.can_use_conversation_live(current_setting('test.anon_conversation')::uuid),
  false,
  'anonymous live transport remains closed until sanitized broadcast ships'
);
reset role;

select is(
  (select count(*)::integer from atum.specialist_turn_jobs where conversation_id = current_setting('test.anon_conversation')::uuid),
  0,
  'anonymous user messages never enqueue an AI specialist Turn'
);

select * from finish();
rollback;
