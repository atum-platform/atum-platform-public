begin;

create extension if not exists pgtap with schema extensions;
select plan(67);

select has_table('atum', 'desktop_messaging_operations', 'desktop operation ledger exists');
select has_table('atum', 'message_edit_history', 'server-only edit history exists');
select has_table('atum', 'conversation_personal_state', 'per-user conversation state exists');
select has_table('atum', 'messaging_attachments', 'private attachment metadata exists');
select has_table('atum', 'messaging_change_ledger', 'authoritative change ledger exists');
select has_table('atum', 'desktop_messaging_cursors', 'opaque cursor authority exists');
select has_column('atum', 'messages', 'version', 'messages are versioned');
select has_column('atum', 'messages', 'edited_at', 'messages record server edit time');
select has_column('atum', 'messages', 'client_message_id', 'messages retain retry identity');
select has_column('atum', 'conversation_participants', 'last_read_message_id', 'read cursor is message-bound');
select is((select count(*) from pg_catalog.pg_class relation
  join pg_catalog.pg_namespace namespace on namespace.oid = relation.relnamespace
  where namespace.nspname = 'atum' and relation.relname in (
    'desktop_messaging_operations', 'message_edit_history', 'conversation_personal_state',
    'messaging_attachments', 'messaging_change_ledger', 'desktop_messaging_cursors'
  ) and relation.relrowsecurity), 6::bigint, 'every new authority table has RLS enabled');

select is((select public from storage.buckets where id = 'atum-messaging-v1'), false,
  'the messaging bucket is private');
select is((select file_size_limit from storage.buckets where id = 'atum-messaging-v1'), 2147483648::bigint,
  'the storage bucket enforces the frozen two-gigabyte ceiling');

select ok(not has_table_privilege('authenticated', 'atum.desktop_messaging_operations', 'SELECT'),
  'authenticated clients cannot inspect operation fingerprints');
select ok(not has_table_privilege('authenticated', 'atum.message_edit_history', 'SELECT'),
  'authenticated clients cannot inspect server-only edit history');
select ok(not has_table_privilege('authenticated', 'atum.messaging_attachments', 'INSERT'),
  'authenticated clients cannot author storage paths or attachment status');
select ok(not has_table_privilege('authenticated', 'atum.messaging_change_ledger', 'INSERT'),
  'authenticated clients cannot author sync changes');
select ok(not has_table_privilege('authenticated', 'atum.desktop_messaging_cursors', 'INSERT'),
  'authenticated clients cannot mint cursor authority');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'version', 'UPDATE'),
  'authenticated clients cannot author message versions');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'edited_at', 'UPDATE'),
  'authenticated clients cannot author edit timestamps');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'version', 'INSERT'),
  'authenticated clients cannot insert message versions');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'edited_at', 'INSERT'),
  'authenticated clients cannot insert edit timestamps');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'client_message_id', 'INSERT'),
  'authenticated clients cannot insert client retry authority');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'request_fingerprint', 'INSERT'),
  'authenticated clients cannot insert normalized request fingerprints');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'sender_type', 'INSERT'),
  'authenticated clients cannot insert sender type');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'sender_id', 'INSERT'),
  'authenticated clients cannot insert sender identity');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'created_at', 'INSERT'),
  'authenticated clients cannot insert message timestamps');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'recalled_at', 'INSERT'),
  'authenticated clients cannot insert recall status');
select ok(not has_column_privilege('authenticated', 'atum.messages', 'metadata', 'INSERT'),
  'authenticated clients cannot insert message provenance metadata');
select ok(not has_column_privilege('authenticated', 'atum.conversation_participants', 'last_read_message_id', 'UPDATE'),
  'authenticated clients cannot move read authority directly');

select ok(not has_function_privilege('authenticated',
  'atum.desktop_send_message(uuid,uuid,uuid,text,text,uuid,uuid[],text)', 'EXECUTE'),
  'authenticated clients cannot name an actor through the send RPC');
select ok(has_function_privilege('service_role',
  'atum.desktop_send_message(uuid,uuid,uuid,text,text,uuid,uuid[],text)', 'EXECUTE'),
  'the hosted service may invoke the send authority');
select ok(not has_function_privilege('anon',
  'atum.desktop_sync(uuid,uuid,integer)', 'EXECUTE'),
  'anonymous callers cannot read sync state');
select ok(not has_function_privilege('authenticated',
  'atum.desktop_resolve_login_email(text)', 'EXECUTE'),
  'authenticated clients cannot resolve login identifiers');
select ok(has_function_privilege('service_role',
  'atum.desktop_resolve_login_email(text)', 'EXECUTE'),
  'the hosted login route may resolve an identifier to an email');
select ok((select bool_and(not has_function_privilege('authenticated', procedure.oid, 'EXECUTE'))
  from pg_catalog.pg_proc procedure
  join pg_catalog.pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname in (
    'desktop_send_message', 'desktop_edit_message', 'desktop_forward_message',
    'desktop_recall_message', 'desktop_put_reaction', 'desktop_mark_read',
    'desktop_set_conversation_state', 'desktop_create_attachment',
    'desktop_complete_attachment', 'desktop_cancel_attachment', 'desktop_sync'
  )), 'authenticated clients cannot invoke any actor-bearing messaging authority');
select ok(not exists (
  select 1 from pg_catalog.pg_policies policy
  where policy.schemaname = 'storage' and policy.tablename = 'objects'
    and coalesce(policy.qual, '') like '%atum-messaging-v1%'
), 'no direct client storage policy exposes the private messaging bucket');

insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values
  ('44444444-4444-4444-8444-444444444444', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'ws9-owner@example.test', '', now(), '{}', '{}', now(), now()),
  ('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'ws9-peer@example.test', '', now(), '{}', '{}', now(), now());

update auth.users set phone = '+84912345678'
where id = '44444444-4444-4444-8444-444444444444';
insert into atum.handles (user_id, handle, display_name, phone_discoverable)
values ('44444444-4444-4444-8444-444444444444', 'minh-owner', 'Owner', false);

select is(atum.desktop_resolve_login_email('WS9-OWNER@EXAMPLE.TEST'), 'ws9-owner@example.test',
  'desktop login resolves email case-insensitively');
select is(atum.desktop_resolve_login_email('minh-owner'), 'ws9-owner@example.test',
  'desktop login resolves an exact Atum handle');
select is(atum.desktop_resolve_login_email('@minh-owner'), 'ws9-owner@example.test',
  'desktop login accepts an @-prefixed Atum handle');
select is(atum.desktop_resolve_login_email('0912 345 678'), 'ws9-owner@example.test',
  'desktop login normalizes a Vietnamese national phone');
select is(atum.desktop_resolve_login_email('84912345678'), 'ws9-owner@example.test',
  'desktop login normalizes a Vietnamese country-code phone');
select is(atum.desktop_resolve_login_email('+84912345678'), 'ws9-owner@example.test',
  'desktop login resolves a canonical Vietnamese phone without discovery consent');
select is(atum.desktop_resolve_login_email('not-an-account'), null,
  'desktop login does not reveal a missing identifier');

-- Auth enforces exact phone uniqueness, but legacy formatting variants can be
-- distinct stored bytes that normalize to the same Vietnamese number.
insert into auth.users (id, instance_id, aud, role, email, phone, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values ('bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb', '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'duplicate-phone@example.test', '+84 912 345 678', '', now(), '{}', '{}', now(), now());
select is(atum.desktop_resolve_login_email('+84912345678'), null,
  'ambiguous phone resolution fails closed without selecting either account');
delete from auth.users where id = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

insert into atum.conversations (id, user_id)
values ('33333333-3333-4333-8333-333333333333', '44444444-4444-4444-8444-444444444444');
insert into atum.conversation_participants (conversation_id, participant_type, user_id, display_name)
values
  ('33333333-3333-4333-8333-333333333333', 'user', '44444444-4444-4444-8444-444444444444', 'Owner'),
  ('33333333-3333-4333-8333-333333333333', 'user', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'Peer');

create temporary table first_send as
select atum.desktop_send_message(
  '44444444-4444-4444-8444-444444444444',
  '33333333-3333-4333-8333-333333333333',
  '11111111-1111-4111-8111-111111111111',
  'Chào bạn — Atum đang hoạt động trên máy Mac.', 'vi', null, '{}'::uuid[], repeat('a', 64)
) as result;

select is((select result ->> 'replayed' from first_send), 'false', 'first send is created');
select is((select result #>> '{message,sender,id}' from first_send),
  '44444444-4444-4444-8444-444444444444', 'sender comes from the verified actor argument');
select is((select result #>> '{message,version}' from first_send), '1', 'server authors initial version');
select is((select result #>> '{message,delivery}' from first_send), 'sent', 'server projects delivery state');

select is(
  atum.desktop_send_message(
    '44444444-4444-4444-8444-444444444444',
    '33333333-3333-4333-8333-333333333333',
    '11111111-1111-4111-8111-111111111111',
    'Chào bạn — Atum đang hoạt động trên máy Mac.', 'vi', null, '{}'::uuid[], repeat('a', 64)
  ) ->> 'replayed',
  'true', 'same normalized bytes replay safely'
);

select throws_ok(
  $$select atum.desktop_send_message(
    '44444444-4444-4444-8444-444444444444',
    '33333333-3333-4333-8333-333333333333',
    '11111111-1111-4111-8111-111111111111',
    'different', 'vi', null, '{}'::uuid[], repeat('b', 64)
  )$$,
  '23505', 'idempotency_conflict', 'same client message id with different bytes conflicts'
);

select throws_ok(
  $$select atum.desktop_send_message(
    'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
    '33333333-3333-4333-8333-333333333333',
    'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
    'forbidden', 'vi', null, '{}'::uuid[], repeat('c', 64)
  )$$,
  '42501', 'forbidden', 'an unknown actor cannot be accepted as authorship'
);

select is(
  atum.desktop_edit_message(
    '44444444-4444-4444-8444-444444444444',
    (select (result #>> '{message,id}')::uuid from first_send),
    'Bản sửa', 1, '77777777-7777-4777-8777-777777777777', repeat('d', 64)
  ) #>> '{message,version}',
  '2', 'compare-and-swap edit advances the server version'
);
select is((select count(*) from atum.message_edit_history), 1::bigint,
  'the replaced bytes are retained in server-only history');
select throws_ok(
  format($query$select atum.desktop_edit_message(
    '44444444-4444-4444-8444-444444444444', %L::uuid,
    'stale', 1, '88888888-8888-4888-8888-888888888888', repeat('e', 64))$query$,
    (select result #>> '{message,id}' from first_send)),
  '40001', 'version_conflict', 'a stale edit fails instead of overwriting newer bytes'
);

insert into atum.messages (id, conversation_id, sender_type, sender_id, content)
values ('99999999-9999-4999-8999-999999999999', '33333333-3333-4333-8333-333333333333',
  'user', 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', 'second');
update atum.messages set created_at = now() - interval '1 minute'
where id = (select (result #>> '{message,id}')::uuid from first_send);

select is(
  atum.desktop_mark_read(
    '44444444-4444-4444-8444-444444444444', '33333333-3333-4333-8333-333333333333',
    '99999999-9999-4999-8999-999999999999', '12121212-1212-4212-8212-121212121212', repeat('f', 64)
  ) #>> '{read_state,last_read_message_id}',
  '99999999-9999-4999-8999-999999999999', 'read cursor advances to a server-observed message'
);
select is(
  atum.desktop_mark_read(
    '44444444-4444-4444-8444-444444444444', '33333333-3333-4333-8333-333333333333',
    (select (result #>> '{message,id}')::uuid from first_send),
    '13131313-1313-4313-8313-131313131313', repeat('1', 64)
  ) #>> '{read_state,last_read_message_id}',
  '99999999-9999-4999-8999-999999999999', 'read cursor cannot move backward'
);

create temporary table attachment as
select atum.desktop_create_attachment(
  '44444444-4444-4444-8444-444444444444', '66666666-6666-4666-8666-666666666666',
  'ảnh.jpg', 'image/jpeg', 42, repeat('2', 64)
) as result;
select ok((select result ->> 'storage_path' from attachment) like
  '44444444-4444-4444-8444-444444444444/%', 'storage path is minted by the server under the actor namespace');
select is((select status::text from atum.messaging_attachments), 'authorizing',
  'attachment lifecycle status is server-owned');
update atum.messaging_attachments set
  message_id = (select (result #>> '{message,id}')::uuid from first_send),
  status = 'ready', verified_at = now()
where id = (select (result ->> 'attachment_id')::uuid from attachment);
select is(jsonb_array_length(atum.desktop_search_messages(
  '44444444-4444-4444-8444-444444444444', 'Bản', null, null, null, null, 10
)), 1, 'Vietnamese-safe simple FTS finds the edited message');
select is(atum.desktop_search_messages(
  '44444444-4444-4444-8444-444444444444', 'ảnh', null, null, null, null, 10
) #>> '{0,match,field}', 'filename', 'attachment filenames are searched through the membership boundary');
update atum.messages set recalled_at = now(), content = ''
where id = (select (result #>> '{message,id}')::uuid from first_send);
select is(jsonb_array_length(atum.desktop_search_messages(
  '44444444-4444-4444-8444-444444444444', 'ảnh', null, null, null, null, 10
)), 0, 'recalled message content and filenames are excluded from search');

create temporary table initial_sync as
select atum.desktop_sync('44444444-4444-4444-8444-444444444444', null, 500) as result;
select ok(jsonb_array_length((select result -> 'changes' from initial_sync)) > 0,
  'durable sync contains the server-authored message changes');
select ok(uuid((select result ->> 'next_cursor_token' from initial_sync)) is not null,
  'sync returns an opaque server cursor token');
select throws_ok(
  format($query$select atum.desktop_sync(
    'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa', %L::uuid, 500)$query$,
    (select result ->> 'next_cursor_token' from initial_sync)),
  'P0001', 'sync_cursor_expired', 'a sync cursor is bound to its authenticated user'
);

select ok((select count(*) from atum.messaging_change_ledger
  where user_id = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa') > 0,
  'the peer receives a durable watermark without client publication');
select ok((select bool_and(value is null or not (value ? 'content')) from atum.messaging_change_ledger),
  'realtime watermark ledger does not carry message bodies');

select * from finish();
rollback;
