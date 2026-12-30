begin;

create extension if not exists pgtap with schema extensions;
select plan(68);

select has_function('atum', 'has_active_account_membership', array[]::text[],
  'authenticated membership check has no caller-selected account argument');
select has_function('atum_private', 'operator_retire_and_delete_account_membership',
  array['uuid', 'uuid', 'text', 'text'],
  'operator lifecycle path requires both Auth user and membership confirmations');
select ok((
  select procedure.prosecdef
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname = 'has_active_account_membership'
), 'self-membership check reads private lifecycle state with definer rights');
select ok((
  select procedure.proconfig @> array['search_path=""']
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum' and procedure.proname = 'has_active_account_membership'
), 'self-membership check pins an empty search path');
select ok((
  select procedure.prosecdef
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum_private'
    and procedure.proname = 'operator_retire_and_delete_account_membership'
), 'operator lifecycle path owns the complete transaction');
select ok((
  select procedure.proconfig @> array['search_path=""']
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum_private'
    and procedure.proname = 'operator_retire_and_delete_account_membership'
), 'operator lifecycle path pins an empty search path');
select ok(has_function_privilege('authenticated', 'atum.has_active_account_membership()', 'EXECUTE'),
  'authenticated callers can ask only for their own active state');
select ok(not has_function_privilege('anon', 'atum.has_active_account_membership()', 'EXECUTE'),
  'anonymous callers cannot query membership state');
select ok(not has_function_privilege('service_role', 'atum.has_active_account_membership()', 'EXECUTE'),
  'service runtime cannot turn the self-check into an account oracle');
select ok(not has_function_privilege('authenticated',
  'atum_private.operator_retire_and_delete_account_membership(uuid,uuid,text,text)', 'EXECUTE'),
  'authenticated callers cannot invoke irreversible retirement');
select ok(not has_function_privilege('service_role',
  'atum_private.operator_retire_and_delete_account_membership(uuid,uuid,text,text)', 'EXECUTE'),
  'service runtime cannot invoke irreversible retirement');
select has_table('atum_private', 'account_membership_runtime_settings',
  'database data-access activation state is private operator truth');
select ok((select relrowsecurity from pg_class
  where oid = 'atum_private.account_membership_runtime_settings'::regclass),
  'runtime activation state has RLS enabled');
select ok(not has_table_privilege('authenticated',
  'atum_private.account_membership_runtime_settings', 'SELECT'),
  'authenticated callers cannot inspect runtime activation state directly');
select ok(not has_table_privilege('service_role',
  'atum_private.account_membership_runtime_settings', 'UPDATE'),
  'service runtime cannot enable the database fence');
select ok(not (select data_access_enforced
  from atum_private.account_membership_runtime_settings where singleton),
  'database data-access fence ships disabled');
select has_table('atum_private', 'account_membership_delete_receipts',
  'exact deletion retries use private non-PII receipts');
select ok((select relrowsecurity from pg_class
  where oid = 'atum_private.account_membership_delete_receipts'::regclass),
  'deletion retry receipts have RLS enabled');
select ok(not has_table_privilege('authenticated',
  'atum_private.account_membership_delete_receipts', 'SELECT'),
  'authenticated callers cannot inspect deletion retry receipts');
select ok(not has_table_privilege('service_role',
  'atum_private.account_membership_delete_receipts', 'SELECT'),
  'service runtime cannot inspect deletion retry receipts');
select ok(not exists (
  select 1
  from pg_attribute attribute
  where attribute.attrelid = 'atum_private.account_membership_delete_receipts'::regclass
    and attribute.attnum > 0 and not attribute.attisdropped
    and attribute.attname in ('user_id', 'target_user_id', 'stable_idempotency_key')
), 'deletion receipts retain no raw Auth user or operation key');
select has_function('atum', 'account_membership_data_access_allowed', array[]::text[],
  'RLS fence derives access from operator state and caller identity');
select ok((
  select procedure.prosecdef
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum'
    and procedure.proname = 'account_membership_data_access_allowed'
), 'data-access check reads private state with definer rights');
select ok((
  select procedure.proconfig @> array['search_path=""']
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum'
    and procedure.proname = 'account_membership_data_access_allowed'
), 'data-access check pins an empty search path');
select ok(has_function_privilege('authenticated',
  'atum.account_membership_data_access_allowed()', 'EXECUTE'),
  'authenticated RLS evaluation may call the self-bound data fence');
select ok(not has_function_privilege('anon',
  'atum.account_membership_data_access_allowed()', 'EXECUTE'),
  'anonymous callers cannot query the data fence');
select ok(not has_function_privilege('service_role',
  'atum.account_membership_data_access_allowed()', 'EXECUTE'),
  'service runtime cannot use the data fence as an account oracle');
select is((select count(*)::integer from pg_policies
  where policyname = 'account_membership_active_data_fence'
    and schemaname in ('atum', 'realtime')), 14,
  'every authenticated browser data and realtime table has a membership fence');
select is((select count(*)::integer from pg_policies
  where policyname = 'account_membership_active_data_fence'
    and schemaname in ('atum', 'realtime')
    and permissive = 'RESTRICTIVE' and cmd = 'ALL'
    and roles = array['authenticated'::name]), 14,
  'all membership data fences are restrictive for every authenticated command');
select is((select count(*)::integer
  from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum'
    and procedure.proname in (
      'is_conversation_participant', 'can_use_conversation_live',
      'can_read_raw_conversation', 'can_read_raw_message',
      'can_receive_anonymous_live', 'can_receive_conversation_safety',
      'get_anonymous_conversation_presentations',
      'desktop_can_receive_sync', 'desktop_can_use_typing'
    )
    and pg_get_functiondef(procedure.oid) like '%account_membership_data_access_allowed%'), 9,
  'every authenticated definer projection helper also applies the direct-call fence');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('49000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-lifecycle-active@example.test', '',
   now(), '{}', '{}', now(), now()),
  ('49000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-lifecycle-suspended@example.test', '',
   now(), '{}', '{}', now(), now()),
  ('49000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-lifecycle-unenrolled@example.test', '',
   now(), '{}', '{}', now(), now()),
  ('49000000-0000-4000-8000-000000000004', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-lifecycle-atomic@example.test', '',
   now(), '{}', '{}', now(), now()),
  ('49000000-0000-4000-8000-000000000005', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-lifecycle-retired@example.test', '',
   now(), '{}', '{}', now(), now());

insert into atum.handles (user_id, handle, display_name) values
  ('49000000-0000-4000-8000-000000000001', 'm49-active', 'M49 Active'),
  ('49000000-0000-4000-8000-000000000002', 'm49-suspended', 'M49 Suspended'),
  ('49000000-0000-4000-8000-000000000003', 'm49-unenrolled', 'M49 Unenrolled'),
  ('49000000-0000-4000-8000-000000000004', 'm49-atomic', 'M49 Atomic'),
  ('49000000-0000-4000-8000-000000000005', 'm49-retired', 'M49 Retired');

insert into atum.conversations (id, user_id, specialist) values (
  '49000000-0000-4000-8000-000000000901',
  '49000000-0000-4000-8000-000000000002',
  'moon'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, user_id, display_name
) values (
  '49000000-0000-4000-8000-000000000901',
  'user',
  '49000000-0000-4000-8000-000000000002',
  'M49 Suspended'
);
insert into atum.memory_entries (
  user_id, content, category, sensitivity, source_specialist,
  source_kind, source_date, source_app_id
) values (
  '49000000-0000-4000-8000-000000000002',
  'm49 suspended write fence fixture',
  'career', 'normal', 'moon', 'user_stated', current_date,
  '00000000-0000-4000-8000-000000000002'
);

select is((select membership_status from atum.ensure_account_membership(
  '49000000-0000-4000-8000-000000000001', decode(repeat('49', 32), 'hex'), null, 1
)), 'active', 'active fixture receives canonical membership');
select set_config('test.m49_active_membership', (select id::text from atum.account_memberships
  where user_id = '49000000-0000-4000-8000-000000000001'), true);
select is((select membership_status from atum.ensure_account_membership(
  '49000000-0000-4000-8000-000000000002', decode(repeat('4a', 32), 'hex'), null, 1
)), 'active', 'suspension fixture starts with canonical membership');
select set_config('test.m49_suspended_membership', (select id::text from atum.account_memberships
  where user_id = '49000000-0000-4000-8000-000000000002'), true);
select ok(atum.suspend_account_membership(
  '49000000-0000-4000-8000-000000000002', 'operator review', 'm49-suspend'
), 'second fixture enters suspended state');
select set_config('test.m49_atomic_membership', (select membership_id::text
  from atum.ensure_account_membership(
    '49000000-0000-4000-8000-000000000004', decode(repeat('4b', 32), 'hex'), null, 1
  )), true);
select set_config('test.m49_retired_membership', (select membership_id::text
  from atum.ensure_account_membership(
    '49000000-0000-4000-8000-000000000005', decode(repeat('4c', 32), 'hex'), null, 1
  )), true);

set local role authenticated;
select set_config('request.jwt.claim.role', 'authenticated', true);
select set_config('request.jwt.claim.sub', '49000000-0000-4000-8000-000000000001', true);
select ok(atum.has_active_account_membership(), 'active caller receives true for itself');
select ok(atum.account_membership_data_access_allowed(),
  'active caller is allowed while the database fence is disabled');
select set_config('request.jwt.claim.sub', '49000000-0000-4000-8000-000000000002', true);
select ok(not atum.has_active_account_membership(), 'suspended caller receives false');
select ok(atum.account_membership_data_access_allowed(),
  'suspended caller keeps legacy data behavior before operator activation');
select set_config('request.jwt.claim.sub', '49000000-0000-4000-8000-000000000003', true);
select ok(not atum.has_active_account_membership(), 'unenrolled caller receives false');
select ok(atum.account_membership_data_access_allowed(),
  'unenrolled caller keeps legacy data behavior before operator activation');
select is((select count(*)::integer from atum.handles
  where user_id = '49000000-0000-4000-8000-000000000003'), 1,
  'disabled database fence preserves the existing RLS result');
reset role;

delete from atum_private.account_membership_runtime_settings where singleton;
set local role authenticated;
select set_config('request.jwt.claim.sub', '49000000-0000-4000-8000-000000000001', true);
select ok(not atum.account_membership_data_access_allowed(),
  'missing operator activation state fails the data fence closed');
reset role;
insert into atum_private.account_membership_runtime_settings (
  singleton, data_access_enforced
) values (true, false);

update atum_private.account_membership_runtime_settings
set data_access_enforced = true
where singleton;

set local role authenticated;
select set_config('request.jwt.claim.sub', '49000000-0000-4000-8000-000000000001', true);
select ok(atum.account_membership_data_access_allowed(),
  'active caller remains allowed after operator activation');
select is((select count(*)::integer from atum.handles
  where user_id = '49000000-0000-4000-8000-000000000001'), 1,
  'active caller keeps its existing RLS data access');
select set_config('request.jwt.claim.sub', '49000000-0000-4000-8000-000000000002', true);
select ok(not atum.account_membership_data_access_allowed(),
  'suspended caller fails the active data fence');
select is((select count(*)::integer from atum.handles
  where user_id = '49000000-0000-4000-8000-000000000002'), 0,
  'suspended caller receives no browser-readable row');
select is_empty(
  $$delete from atum.memory_entries
    where content = 'm49 suspended write fence fixture'
    returning id$$,
  'suspended caller cannot delete through the active data fence'
);
select set_config(
  'realtime.topic',
  'conversation:49000000-0000-4000-8000-000000000901:live',
  true
);
select throws_ok(
  $$insert into realtime.messages (topic, extension, payload, event, private)
    values (
      'conversation:49000000-0000-4000-8000-000000000901:live',
      'broadcast', '{}'::jsonb, 'message', false
    )$$,
  '42501', 'new row violates row-level security policy for table "messages"',
  'suspended caller cannot publish through the active realtime data fence'
);
select set_config('request.jwt.claim.sub', '49000000-0000-4000-8000-000000000003', true);
select ok(not atum.account_membership_data_access_allowed(),
  'unenrolled caller fails the active data fence');
select is((select count(*)::integer from atum.handles
  where user_id = '49000000-0000-4000-8000-000000000003'), 0,
  'unenrolled caller receives no browser-readable row');
reset role;

update atum_private.account_membership_runtime_settings
set data_access_enforced = false
where singleton;
set local role authenticated;
select set_config('request.jwt.claim.sub', '49000000-0000-4000-8000-000000000002', true);
select is((select count(*)::integer from atum.handles
  where user_id = '49000000-0000-4000-8000-000000000002'), 1,
  'operator rollback immediately restores the pre-fence RLS result');
reset role;

create function pg_temp.reject_m49_atomic_auth_delete()
returns trigger
language plpgsql
as $$
begin
  if old.id = '49000000-0000-4000-8000-000000000004'::uuid then
    raise exception 'forced_m49_auth_delete_failure';
  end if;
  return old;
end;
$$;

create trigger zzz_reject_m49_atomic_auth_delete
  before delete on auth.users
  for each row execute function pg_temp.reject_m49_atomic_auth_delete();

select throws_ok(
  $$select * from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000004',
    current_setting('test.m49_atomic_membership')::uuid,
    'account deletion', 'm49-delete-atomic'
  )$$,
  'P0001', 'forced_m49_auth_delete_failure',
  'an Auth deletion failure aborts the operator transaction'
);
select ok(
  exists(select 1 from auth.users where id = '49000000-0000-4000-8000-000000000004')
  and (select status = 'active' and user_id = '49000000-0000-4000-8000-000000000004'
       from atum.account_memberships
       where id = current_setting('test.m49_atomic_membership')::uuid)
  and not exists(select 1 from atum_private.account_membership_delete_receipts
       where membership_id = current_setting('test.m49_atomic_membership')::uuid),
  'failed Auth deletion rolls back retirement, claims, and retry receipt'
);
drop trigger zzz_reject_m49_atomic_auth_delete on auth.users;

select ok(atum_private.retire_account_membership(
  '49000000-0000-4000-8000-000000000005',
  'prior retirement', 'm49-prior-retirement'
), 'operator fixture can enter the canonical retired-with-Auth state');
select is((select outcome || ':' || auth_user_deleted::text
  from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000005',
    current_setting('test.m49_retired_membership')::uuid,
    'account deletion', 'm49-delete-retired'
  )), 'retired_and_deleted:true',
  'operator path completes deletion from a prior canonical retirement');

select throws_ok(
  $$select * from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000001', null,
    'account deletion', 'm49-missing-confirmation'
  )$$,
  '22023', 'invalid_account_membership_retire_delete',
  'operator path requires an explicit membership confirmation'
);
select throws_ok(
  $$select * from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000001',
    current_setting('test.m49_active_membership')::uuid,
    '   ', 'm49-missing-reason'
  )$$,
  '22023', 'invalid_account_membership_retire_delete',
  'operator path requires a bounded non-empty reason'
);
select throws_ok(
  $$delete from auth.users where id = '49000000-0000-4000-8000-000000000001'$$,
  '55000', 'account_membership_retirement_required',
  'raw deletion remains blocked before the operator lifecycle path'
);
select throws_ok(
  $$select * from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000001',
    current_setting('test.m49_suspended_membership')::uuid,
    'account deletion', 'm49-wrong-confirmation'
  )$$,
  '22023', 'account_membership_confirmation_mismatch',
  'a membership UUID from another account cannot confirm deletion'
);
select is((select outcome || ':' || auth_user_deleted::text
  from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000001',
    current_setting('test.m49_active_membership')::uuid,
    'account deletion', 'm49-delete-active'
  )), 'retired_and_deleted:true', 'operator path atomically retires and deletes an active account');
select ok(
  not exists(select 1 from auth.users where id = '49000000-0000-4000-8000-000000000001')
  and (select status = 'deleted' and user_id is null
       from atum.account_memberships
       where id = current_setting('test.m49_active_membership')::uuid),
  'active account deletion leaves only a redacted membership tombstone'
);
select is((select count(*)::integer from atum.account_membership_identifiers
  where membership_id = current_setting('test.m49_active_membership')::uuid and status = 'active'),
  0, 'operator path releases active identifier authority');
select ok((select octet_length(verification_salt) = 32
                and octet_length(verification_digest) = 32
                and completed_at is not null
           from atum_private.account_membership_delete_receipts
          where membership_id = current_setting('test.m49_active_membership')::uuid),
  'successful deletion leaves only a salted exact-retry receipt');
select is((select outcome || ':' || auth_user_deleted::text
  from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000001',
    current_setting('test.m49_active_membership')::uuid,
    'account deletion', 'm49-delete-active'
  )), 'already_deleted:false', 'exact retry is a no-op after successful deletion');
select throws_ok(
  $$select * from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000003',
    current_setting('test.m49_active_membership')::uuid,
    'account deletion', 'm49-delete-active'
  )$$,
  '22023', 'account_membership_retire_delete_retry_mismatch',
  'retry rejects a different Auth user confirmation'
);
select throws_ok(
  $$select * from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000001',
    current_setting('test.m49_active_membership')::uuid,
    'account deletion', 'm49-delete-active-wrong-key'
  )$$,
  '22023', 'account_membership_retire_delete_retry_mismatch',
  'retry rejects a different operation key'
);
insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '49000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'membership-lifecycle-recreated@example.test', '',
  now(), '{}', '{}', now(), now()
);
select throws_ok(
  $$select * from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000001',
    current_setting('test.m49_active_membership')::uuid,
    'account deletion', 'm49-delete-active'
  )$$,
  '55000', 'account_membership_retire_delete_ambiguous',
  'retry stops if the deleted Auth UUID has been recreated'
);
delete from auth.users where id = '49000000-0000-4000-8000-000000000001';
select is((select outcome || ':' || auth_user_deleted::text
  from atum_private.operator_retire_and_delete_account_membership(
    '49000000-0000-4000-8000-000000000002',
    current_setting('test.m49_suspended_membership')::uuid,
    'account deletion', 'm49-delete-suspended'
  )), 'retired_and_deleted:true', 'operator path retires and deletes a suspended account');
select ok(
  not exists(select 1 from auth.users where id = '49000000-0000-4000-8000-000000000002')
  and (select status = 'deleted' and user_id is null
       from atum.account_memberships
       where id = current_setting('test.m49_suspended_membership')::uuid),
  'suspended deletion also leaves a redacted tombstone'
);

select * from finish();
rollback;
