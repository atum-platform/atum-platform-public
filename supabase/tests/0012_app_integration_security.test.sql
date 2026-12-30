begin;

create extension if not exists pgtap with schema extensions;
select plan(38);

select ok(to_regclass('atum.apps') is not null, 'server-owned app registry exists');
select ok(to_regclass('atum.app_service_credentials') is not null, 'service credential inventory exists');
select is((select count(*)::integer from atum.apps where slug in ('troly', 'moon', 'andy', 'ben', 'taylor', 'legacy')), 6, 'first-party and quarantine app identities are seeded');
select is(
  (select is_nullable from information_schema.columns where table_schema = 'atum' and table_name = 'memory_entries' and column_name = 'source_app_id'),
  'NO',
  'memory source_app_id is required'
);
select ok(
  exists (
    select 1 from pg_constraint
    where conrelid = 'atum.memory_entries'::regclass
      and contype = 'f'
      and pg_get_constraintdef(oid) like 'FOREIGN KEY (source_app_id) REFERENCES atum.apps%'
  ),
  'memory provenance references the app registry'
);
select ok(
  exists (select 1 from pg_trigger where tgrelid = 'atum.memory_entries'::regclass and tgname = 'memory_entries_enforce_provenance' and not tgisinternal),
  'memory provenance immutability trigger exists'
);
select ok(
  exists (select 1 from pg_indexes where schemaname = 'atum' and tablename = 'messages' and indexname = 'messages_client_idempotency_unique'),
  'client message keys have a server-side idempotency index'
);

select ok(not has_table_privilege('authenticated', 'atum.conversations', 'INSERT'), 'browser cannot create conversation ownership');
select ok(not has_table_privilege('authenticated', 'atum.conversations', 'UPDATE'), 'browser cannot update conversations');
select ok(not has_table_privilege('authenticated', 'atum.conversations', 'DELETE'), 'browser cannot delete conversations');
select ok(not has_table_privilege('authenticated', 'atum.conversation_participants', 'INSERT'), 'browser cannot create participant authorship');
select ok(not has_table_privilege('authenticated', 'atum.conversation_participants', 'UPDATE'), 'browser cannot write participant timestamps');
select ok(not has_table_privilege('authenticated', 'atum.messages', 'INSERT'), 'browser cannot write message authorship or status');
select ok(not has_table_privilege('authenticated', 'atum.memory_entries', 'INSERT'), 'browser cannot create provenance');
select ok(not has_table_privilege('authenticated', 'atum.memory_entries', 'UPDATE'), 'browser cannot rewrite provenance');
select ok(has_table_privilege('authenticated', 'atum.memory_entries', 'DELETE'), 'users retain deletion control over their memory');
select ok(not has_table_privilege('authenticated', 'atum.handles', 'INSERT'), 'browser cannot create identity rows');
select ok(not has_table_privilege('authenticated', 'atum.handles', 'UPDATE'), 'browser cannot rewrite identity rows');
select ok(not has_table_privilege('authenticated', 'atum.handles', 'DELETE'), 'browser cannot delete identity rows');
select ok(not has_table_privilege('authenticated', 'atum.contacts', 'INSERT'), 'contact ownership is server-written');
select ok(not has_table_privilege('authenticated', 'atum.contacts', 'UPDATE'), 'contact mutations cross the server API');
select ok(not has_table_privilege('authenticated', 'atum.contacts', 'DELETE'), 'contact deletion is not a raw browser grant');
select ok(not has_table_privilege('authenticated', 'atum.invites', 'INSERT'), 'invite identity and token are server-written');
select ok(not has_table_privilege('authenticated', 'atum.invites', 'UPDATE'), 'invite counters and status are server-written');
select ok(not has_table_privilege('authenticated', 'atum.invites', 'DELETE'), 'invite deletion is not a raw browser grant');
select ok(not has_table_privilege('authenticated', 'atum.message_reactions', 'INSERT'), 'reaction authorship is server-written');
select ok(not has_table_privilege('authenticated', 'atum.message_reactions', 'DELETE'), 'reaction mutation crosses the server API');
select ok(not has_table_privilege('authenticated', 'atum.specialist_interest', 'INSERT'), 'interest authorship is server-written');
select ok(not has_table_privilege('authenticated', 'atum.specialist_interest', 'DELETE'), 'interest deletion is not a raw browser grant');
select ok(not has_function_privilege('anon', 'atum.lookup_handle(text)', 'EXECUTE'), 'anonymous handle lookup is closed');
select ok(not has_function_privilege('authenticated', 'atum.lookup_handle(text)', 'EXECUTE'), 'handle lookup is available only through the authenticated server route');
select ok(not has_table_privilege('authenticated', 'atum.apps', 'SELECT'), 'app trust metadata is not client-readable yet');
select ok(not has_table_privilege('authenticated', 'atum.app_service_credentials', 'SELECT'), 'credential hashes are service-only');
select ok(
  not exists (select 1 from information_schema.columns where table_schema = 'atum' and table_name = 'app_service_credentials' and column_name in ('secret', 'token', 'client_secret')),
  'credential inventory never stores cleartext secrets'
);
select ok(not exists(select 1 from atum.memory_entries where source_app_id is null), 'all existing memory rows have source app provenance');

select set_config('test.security_user_id', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values (
  current_setting('test.security_user_id')::uuid,
  'atum-security-test@example.test',
  now(),
  now()
);
select set_config('test.security_memory_id', gen_random_uuid()::text, true);
insert into atum.memory_entries (
  id, user_id, content, category, sensitivity, source_app_id,
  source_specialist, source_kind, source_date
) values (
  current_setting('test.security_memory_id')::uuid,
  current_setting('test.security_user_id')::uuid,
  'security test memory', 'fact', 'normal',
  '00000000-0000-4000-8000-000000000001',
  'forged-name', 'user_stated', current_date
);

select is(
  (select source_specialist from atum.memory_entries where id = current_setting('test.security_memory_id')::uuid),
  'troly',
  'memory source label is derived from source_app_id'
);
select throws_ok(
  format(
    'update atum.memory_entries set source_app_id = %L::uuid where id = %L::uuid',
    '00000000-0000-4000-8000-000000000002',
    current_setting('test.security_memory_id')
  ),
  '22023',
  'memory provenance is immutable',
  'memory source_app_id cannot be changed after insert'
);
select throws_ok(
  format(
    'insert into atum.memory_entries (user_id, content, category, sensitivity, source_app_id, source_specialist, source_kind, source_date) values (%L::uuid, %L, %L, %L, %L::uuid, %L, %L, current_date)',
    current_setting('test.security_user_id'), 'quarantined source', 'fact', 'normal',
    '00000000-0000-4000-8000-000000000099', 'legacy', 'inferred'
  ),
  '23503',
  'memory source app is not active',
  'disabled apps cannot create new shared memory'
);

select * from finish();
rollback;
