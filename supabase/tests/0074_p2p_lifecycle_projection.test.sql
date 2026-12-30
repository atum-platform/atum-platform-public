begin;

create extension if not exists pgtap with schema extensions;
select plan(67);

select has_table('atum', 'p2p_history_records', 'current P2P history projection exists');
select has_column('atum', 'messaging_attachments', 'version', 'attachments have a server revision');
select has_table('atum', 'p2p_history_change_ledger', 'body-free cloud change ledger exists');
select has_column('atum', 'p2p_history_change_ledger', 'operation', 'cloud ledger carries operation');
select has_column('atum', 'p2p_history_change_ledger', 'record_kind', 'cloud ledger carries record kind');
select has_column('atum', 'p2p_history_change_ledger', 'generation', 'cloud ledger carries source generation');
select ok((select pg_get_constraintdef(constraint_entry.oid) like '%p2p_history%'
  from pg_catalog.pg_constraint constraint_entry
  where constraint_entry.conrelid = 'atum.desktop_messaging_cursors'::regclass
    and constraint_entry.conname = 'desktop_messaging_cursors_cursor_kind_check'),
  'opaque cursor authority includes a distinct thread-history kind');
select ok((select relation.relrowsecurity
  from pg_catalog.pg_class relation
  where relation.oid = 'atum.p2p_history_records'::regclass),
  'derived projection has RLS enabled');
select ok(not has_table_privilege('authenticated', 'atum.p2p_history_records', 'SELECT'),
  'authenticated clients cannot read the projection table directly');
select ok(not has_table_privilege('authenticated', 'atum.p2p_history_change_ledger', 'INSERT'),
  'authenticated clients cannot author cloud history');
select ok(not has_function_privilege('authenticated',
  'atum.desktop_p2p_history_sync_v1(uuid,uuid,uuid,integer)', 'EXECUTE'),
  'authenticated clients cannot name an actor through history sync');
select ok(has_function_privilege('service_role',
  'atum.desktop_p2p_history_sync_v1(uuid,uuid,uuid,integer)', 'EXECUTE'),
  'verified hosted service may read a bounded thread page');
select ok(not has_function_privilege('service_role',
  'atum.desktop_emit_p2p_history_change(text,uuid,uuid,bigint,text,jsonb,uuid,bigint,timestamptz,boolean)',
  'EXECUTE'), 'the hosted service cannot forge the trigger-only history emitter');
select has_index('atum', 'p2p_history_change_ledger',
  'p2p_history_change_ledger_thread_cursor_idx',
  'thread history has a thread/change cursor index');
select has_index('atum', 'p2p_history_records',
  'p2p_history_records_conversation_idx',
  'scope deletion and activation have a projection scope index');
select has_index('atum', 'messaging_attachments',
  'messaging_attachments_ready_message_idx',
  'ready-artifact activation uses a message-scoped partial index');
select ok((select constraint_entry.convalidated
  from pg_catalog.pg_constraint constraint_entry
  where constraint_entry.conrelid = 'atum.desktop_messaging_cursors'::regclass
    and constraint_entry.conname = 'desktop_messaging_cursors_cursor_kind_check'),
  'the additive cursor constraint is validated after its non-blocking install');
select ok(pg_get_functiondef(
  'atum.desktop_emit_p2p_history_change(text,uuid,uuid,bigint,text,jsonb,uuid,bigint,timestamptz,boolean)'::regprocedure
) like '%pg_advisory_xact_lock%',
  'per-thread source commits serialize before allocating change IDs');

insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at,
  raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
values
  ('74000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'p2p-a@example.test', '', now(), '{}', '{}', now(), now()),
  ('74000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'p2p-b@example.test', '', now(), '{}', '{}', now(), now()),
  ('74000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'p2p-outsider@example.test', '', now(), '{}', '{}', now(), now());
-- Enroll these synthetic Atum users before specialist admission (no app link is created).
update auth.users set email_confirmed_at = now() where id = '74000000-0000-4000-8000-000000000001';
select atum.ensure_account_membership(id, extensions.digest(id::text, 'sha256'), null, 1)
from auth.users where id = '74000000-0000-4000-8000-000000000001';

insert into atum.conversations (id, user_id)
values
  ('74000000-0000-4000-8000-000000000010', '74000000-0000-4000-8000-000000000001'),
  ('74000000-0000-4000-8000-000000000011', '74000000-0000-4000-8000-000000000001');
insert into atum.conversation_participants (
  conversation_id, participant_type, user_id, display_name
) values
  ('74000000-0000-4000-8000-000000000010', 'user',
   '74000000-0000-4000-8000-000000000001', 'A'),
  ('74000000-0000-4000-8000-000000000010', 'user',
   '74000000-0000-4000-8000-000000000002', 'B'),
  ('74000000-0000-4000-8000-000000000011', 'user',
   '74000000-0000-4000-8000-000000000001', 'A'),
  ('74000000-0000-4000-8000-000000000011', 'user',
   '74000000-0000-4000-8000-000000000002', 'B');

insert into atum.messages (
  id, conversation_id, sender_type, sender_id, content, kind,
  client_message_id, request_fingerprint
) values (
  '74000000-0000-4000-8000-000000000020',
  '74000000-0000-4000-8000-000000000010',
  'user', '74000000-0000-4000-8000-000000000001',
  'Initial text', 'text', '74000000-0000-4000-8000-000000000021', repeat('a', 64)
);

select is((select count(*) from atum.p2p_history_change_ledger
  where record_kind = 'message'
    and record_id = '74000000-0000-4000-8000-000000000020'), 1::bigint,
  'one source change is stored once for the thread');
select is((select lifecycle from atum.p2p_history_records
  where record_kind = 'message' and record_id = '74000000-0000-4000-8000-000000000020'),
  'active', 'new message projection is active');
select is((select generation from atum.p2p_history_records
  where record_kind = 'message' and record_id = '74000000-0000-4000-8000-000000000020'),
  1::bigint, 'first source projection starts at generation one');
select hasnt_column('atum', 'p2p_history_change_ledger', 'payload',
  'cloud change ledger cannot retain message plaintext');

create temporary table first_page as
select atum.desktop_p2p_history_sync_v1(
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000010', null, 50
) as result;

select is((select result ->> 'contract' from first_page), 'atum.cloud-data/1',
  'thread route returns the frozen cloud-data contract identifier');
select is(jsonb_array_length((select result -> 'changes' from first_page)), 1,
  'initial thread page contains only its cloud-history change');
select is(jsonb_typeof((select result #> '{changes,0,change_id}' from first_page)), 'number',
  'change IDs stay JSON integers for the strict S5 parser');
select is((select result #>> '{changes,0,operation}' from first_page), 'upsert',
  'new text is an upsert');
select is((select result #>> '{changes,0,record,payload,content}' from first_page),
  'Initial text', 'canonical text is labelled untrusted payload data');
select ok(uuid((select result ->> 'next_cursor_token' from first_page)) is not null,
  'thread sync returns an opaque server cursor token');
select is(jsonb_array_length(atum.desktop_p2p_history_sync_v1(
  '74000000-0000-4000-8000-000000000002',
  '74000000-0000-4000-8000-000000000010', null, 50
) -> 'changes'), 1, 'the sibling member receives the same durable source projection');

select throws_ok(
  $$select atum.desktop_p2p_history_sync_v1(
    '74000000-0000-4000-8000-000000000003',
    '74000000-0000-4000-8000-000000000010', null, 50)$$,
  '42501', 'forbidden', 'a non-member cannot read thread history');
select throws_ok(
  format($query$select atum.desktop_p2p_history_sync_v1(
    '74000000-0000-4000-8000-000000000002',
    '74000000-0000-4000-8000-000000000010', %L::uuid, 50)$query$,
    (select result ->> 'next_cursor_token' from first_page)),
  'P0001', 'sync_cursor_expired', 'a cursor cannot cross accounts');
select throws_ok(
  format($query$select atum.desktop_p2p_history_sync_v1(
    '74000000-0000-4000-8000-000000000001',
    '74000000-0000-4000-8000-000000000011', %L::uuid, 50)$query$,
    (select result ->> 'next_cursor_token' from first_page)),
  'P0001', 'sync_cursor_expired', 'a cursor cannot cross thread scope');

select is(atum.desktop_edit_message(
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000020',
  'Corrected text', 1,
  '74000000-0000-4000-8000-000000000022', repeat('b', 64)
) #>> '{message,version}', '2', 'canonical edit advances the raw message revision');
select is((select generation from atum.p2p_history_records
  where record_kind = 'message' and record_id = '74000000-0000-4000-8000-000000000020'),
  2::bigint, 'edit advances the derived source generation');

create temporary table edit_page as
select atum.desktop_p2p_history_sync_v1(
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000010',
  (select (result ->> 'next_cursor_token')::uuid from first_page), 50
) as result;
select is(jsonb_array_length((select result -> 'changes' from edit_page)), 1,
  'cursor resume returns only the edit delta without realtime dependency');
select is((select result #>> '{changes,0,record,provenance,source_revision}' from edit_page),
  '2', 'edit provenance names the exact canonical source revision');

insert into atum.messaging_attachments (
  id, uploader_user_id, client_attachment_id, message_id, filename,
  content_type, byte_size, sha256, storage_path, status, verified_at
) values (
  '74000000-0000-4000-8000-000000000030',
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000031',
  '74000000-0000-4000-8000-000000000020',
  'photo.png', 'image/png', 42, repeat('c', 64),
  'private/internal/path', 'ready', now()
);
select is((select version from atum.messaging_attachments
  where id = '74000000-0000-4000-8000-000000000030'), 1,
  'first visible artifact starts at revision one');
select is((select payload ->> 'copy_mode' from atum.p2p_history_records
  where record_kind = 'artifact' and record_id = '74000000-0000-4000-8000-000000000030'),
  'atum_copy', 'ready private bytes project as an Atum-controlled copy');
select ok((select not (payload ?| array[
  'storage_bucket', 'storage_path', 'download_url', 'upload_url'
]) from atum.p2p_history_records
  where record_kind = 'artifact'
    and record_id = '74000000-0000-4000-8000-000000000030'),
  'artifact history never persists storage authority or signed URLs');

update atum.messaging_attachments
set status = 'failed', verified_at = null
where id = '74000000-0000-4000-8000-000000000030';
select is((select version from atum.messaging_attachments
  where id = '74000000-0000-4000-8000-000000000030'), 2,
  'artifact lifecycle mutation advances its server revision');
select is((select lifecycle from atum.p2p_history_records
  where record_kind = 'artifact' and record_id = '74000000-0000-4000-8000-000000000030'),
  'deleted', 'failed artifact becomes an explicit tombstone');

insert into atum.messaging_attachments (
  id, uploader_user_id, client_attachment_id, message_id, filename,
  content_type, byte_size, sha256, storage_path, status, verified_at
) values (
  '74000000-0000-4000-8000-000000000032',
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000033',
  '74000000-0000-4000-8000-000000000020',
  'keep.txt', 'text/plain', 4, repeat('d', 64),
  'private/second/path', 'ready', now()
);

select is(atum.desktop_recall_message(
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000020', 2,
  '74000000-0000-4000-8000-000000000023', repeat('e', 64)
) #>> '{message,version}', '3', 'recall advances canonical message revision');
select is((select lifecycle from atum.p2p_history_records
  where record_kind = 'message' and record_id = '74000000-0000-4000-8000-000000000020'),
  'deleted', 'recall makes the message projection a tombstone');
select is((select lifecycle from atum.p2p_history_records
  where record_kind = 'artifact' and record_id = '74000000-0000-4000-8000-000000000032'),
  'deleted', 'recall tombstones visible attachments in the same transaction');
select ok((select lifecycle = 'deleted' and payload is null
  from atum.p2p_history_records
  where record_kind = 'message'
    and record_id = '74000000-0000-4000-8000-000000000020'),
  'message tombstone carries no content payload');
select ok(not ((atum.desktop_sync(
  '74000000-0000-4000-8000-000000000001', null, 500
) #> '{changes,0}') ? 'history_operation'),
  'legacy desktop sync response remains byte-shape compatible');

update atum.desktop_messaging_cursors set expires_at = now() - interval '1 second'
where token = (select (result ->> 'next_cursor_token')::uuid from edit_page);
select throws_ok(
  format($query$select atum.desktop_p2p_history_sync_v1(
    '74000000-0000-4000-8000-000000000001',
    '74000000-0000-4000-8000-000000000010', %L::uuid, 50)$query$,
    (select result ->> 'next_cursor_token' from edit_page)),
  'P0001', 'sync_cursor_expired', 'expired history cursor requires explicit reset');

create temporary table legacy_attachment_ledger_before_delete as
select count(*) as row_count
from atum.messaging_change_ledger
where entity = 'attachment'
  and conversation_id = '74000000-0000-4000-8000-000000000010';

delete from atum.messages where id = '74000000-0000-4000-8000-000000000020';
select is((select generation from atum.p2p_history_records
  where record_kind = 'message' and record_id = '74000000-0000-4000-8000-000000000020'),
  4::bigint, 'hard deletion advances rather than erases the source generation');
select is((select lifecycle from atum.p2p_history_records
  where record_kind = 'message' and record_id = '74000000-0000-4000-8000-000000000020'),
  'deleted', 'hard deletion retains the current tombstone projection');
select is((select count(*) from atum.messaging_change_ledger
  where entity = 'attachment'
    and conversation_id = '74000000-0000-4000-8000-000000000010'),
  (select row_count from legacy_attachment_ledger_before_delete),
  'hard deletion adds no attachment traffic to the frozen desktop-v1 ledger');

alter table atum.messages disable trigger messages_desktop_change;
insert into atum.messages (
  id, conversation_id, sender_type, sender_id, content, kind
) values (
  '74000000-0000-4000-8000-000000000040',
  '74000000-0000-4000-8000-000000000011',
  'user', '74000000-0000-4000-8000-000000000001', 'Legacy text', 'text'
);
alter table atum.messages enable trigger messages_desktop_change;
select is(atum.desktop_backfill_p2p_history(10), 1,
  'bounded backfill claims one pre-existing raw message');
select is((select payload ->> 'content' from atum.p2p_history_records
  where record_kind = 'message' and record_id = '74000000-0000-4000-8000-000000000040'),
  'Legacy text', 'backfill emits the current canonical source projection');

alter table atum.messaging_attachments disable trigger messaging_attachments_desktop_change;
insert into atum.messaging_attachments (
  id, uploader_user_id, client_attachment_id, message_id, filename,
  content_type, byte_size, sha256, storage_path, status, verified_at
) values (
  '74000000-0000-4000-8000-000000000041',
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000042',
  '74000000-0000-4000-8000-000000000040',
  'legacy.txt', 'text/plain', 6, repeat('f', 64),
  'private/legacy/path', 'ready', now()
);
alter table atum.messaging_attachments enable trigger messaging_attachments_desktop_change;
select throws_ok(
  $$select atum.desktop_p2p_history_sync_v1(
    '74000000-0000-4000-8000-000000000001',
    '74000000-0000-4000-8000-000000000011', null, 50)$$,
  'P0001', 'sync_backfill_required',
  'sync cannot activate while a ready legacy artifact is unprojected');
select is(atum.desktop_backfill_p2p_history(1), 1,
  'artifact backfill is an independently bounded work item');
select is((select payload ->> 'title' from atum.p2p_history_records
  where record_kind = 'artifact' and record_id = '74000000-0000-4000-8000-000000000041'),
  'legacy.txt', 'backfill converges a ready artifact after its message is already projected');
select lives_ok(
  $$select atum.desktop_p2p_history_sync_v1(
    '74000000-0000-4000-8000-000000000001',
    '74000000-0000-4000-8000-000000000011', null, 50)$$,
  'sync activates only after message and ready-artifact projections converge');
select is(atum.desktop_backfill_p2p_history(10), 0,
  'bounded backfill is idempotent after convergence');

delete from atum.conversations
where id = '74000000-0000-4000-8000-000000000011';
select is((select count(*) from atum.p2p_history_records
  where record_kind = 'message'
    and record_id = '74000000-0000-4000-8000-000000000040'), 0::bigint,
  'scope deletion removes the current plaintext projection');
select is((select count(*) from atum.p2p_history_change_ledger
  where record_kind = 'message'
    and record_id = '74000000-0000-4000-8000-000000000040'), 0::bigint,
  'scope deletion removes body-free offline change metadata');

insert into atum.conversations (id, user_id, specialist, mode, policy_id) values
  ('74000000-0000-4000-8000-000000000050',
   '74000000-0000-4000-8000-000000000001', 'moon', 'normal', null),
  ('74000000-0000-4000-8000-000000000051',
   '74000000-0000-4000-8000-000000000001', null, 'normal', null),
  ('74000000-0000-4000-8000-000000000052',
   null, null, 'anonymous', 'nhan-duyen.v1');
insert into atum.conversation_participants (
  conversation_id, participant_type, user_id, specialist, display_name
) values
  ('74000000-0000-4000-8000-000000000050', 'user',
   '74000000-0000-4000-8000-000000000001', null, 'A'),
  ('74000000-0000-4000-8000-000000000050', 'specialist', null, 'moon', 'Moon'),
  ('74000000-0000-4000-8000-000000000051', 'user',
   '74000000-0000-4000-8000-000000000001', null, 'A'),
  ('74000000-0000-4000-8000-000000000051', 'user',
   '74000000-0000-4000-8000-000000000002', null, 'B'),
  ('74000000-0000-4000-8000-000000000051', 'user',
   '74000000-0000-4000-8000-000000000003', null, 'C'),
  ('74000000-0000-4000-8000-000000000052', 'user',
   '74000000-0000-4000-8000-000000000001', null, null),
  ('74000000-0000-4000-8000-000000000052', 'user',
   '74000000-0000-4000-8000-000000000002', null, null);
insert into atum.conversation_participant_settings (
  conversation_id, user_id, anon_key
) values
  ('74000000-0000-4000-8000-000000000052',
   '74000000-0000-4000-8000-000000000001', 'p1'),
  ('74000000-0000-4000-8000-000000000052',
   '74000000-0000-4000-8000-000000000002', 'p2');
insert into atum.messages (id, conversation_id, sender_type, sender_id, content, kind) values
  ('74000000-0000-4000-8000-000000000060',
   '74000000-0000-4000-8000-000000000050', 'user',
   '74000000-0000-4000-8000-000000000001', 'Specialist scope', 'text'),
  ('74000000-0000-4000-8000-000000000061',
   '74000000-0000-4000-8000-000000000051', 'user',
   '74000000-0000-4000-8000-000000000001', 'Group scope', 'text'),
  ('74000000-0000-4000-8000-000000000062',
   '74000000-0000-4000-8000-000000000052', 'user',
   '74000000-0000-4000-8000-000000000001', 'Anonymous scope', 'text');

select is((select count(*) from atum.p2p_history_records
  where record_id in (
    '74000000-0000-4000-8000-000000000060',
    '74000000-0000-4000-8000-000000000061',
    '74000000-0000-4000-8000-000000000062'
  )), 0::bigint,
  'specialist, group, and anonymous scopes never enter P2P projection');
select throws_ok($$select atum.desktop_p2p_history_sync_v1(
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000050', null, 50)$$,
  '42501', 'forbidden', 'specialist scope cannot use the P2P route');
select throws_ok($$select atum.desktop_p2p_history_sync_v1(
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000051', null, 50)$$,
  '42501', 'forbidden', 'group scope cannot use the P2P route');
select throws_ok($$select atum.desktop_p2p_history_sync_v1(
  '74000000-0000-4000-8000-000000000001',
  '74000000-0000-4000-8000-000000000052', null, 50)$$,
  '42501', 'forbidden', 'anonymous scope cannot use the P2P route');

create temporary table cloud_record_count_before_account_deletion as
select count(*) as row_count from atum.p2p_history_records;

select lives_ok($$delete from auth.users
  where id = '74000000-0000-4000-8000-000000000002'$$,
  'peer account deletion cannot recreate FK-owned cloud rows');
select ok((select count(*) from atum.p2p_history_records
  where conversation_id = '74000000-0000-4000-8000-000000000010') > 0,
  'peer departure does not erase the surviving owner scope');
select atum.retire_account_membership(
  '74000000-0000-4000-8000-000000000001', 'fixture account deletion', 'p2p-owner-retirement'
);
select lives_ok($$delete from auth.users
  where id = '74000000-0000-4000-8000-000000000001'$$,
  'second account deletion preserves shared history without trigger-order failure');
select is((select count(*) from atum.p2p_history_records),
  (select row_count from cloud_record_count_before_account_deletion),
  'account deletion preserves shared scope records for retention policy');

select * from finish();
rollback;
