begin;

create extension if not exists pgtap with schema extensions;
select plan(14);

select has_function('atum_private', 'guard_auth_user_delete', array[]::text[], 'Auth deletion guard exists outside the exposed API schema');
select has_trigger('auth', 'users', 'auth_users_require_account_membership_retirement', 'Auth users run the membership retirement guard before deletion');
select ok(
  (select procedure.prosecdef
   from pg_proc procedure
   join pg_namespace namespace on namespace.oid = procedure.pronamespace
   where namespace.nspname = 'atum_private'
     and procedure.proname = 'guard_auth_user_delete'),
  'deletion guard reads membership state with definer rights'
);
select ok(
  (select procedure.proconfig @> array['search_path=""']
   from pg_proc procedure
   join pg_namespace namespace on namespace.oid = procedure.pronamespace
   where namespace.nspname = 'atum_private'
     and procedure.proname = 'guard_auth_user_delete'),
  'deletion guard pins an empty search path'
);
select ok(not has_function_privilege('public', 'atum_private.guard_auth_user_delete()', 'EXECUTE'), 'public cannot invoke the trigger function');
select ok(not has_function_privilege('anon', 'atum_private.guard_auth_user_delete()', 'EXECUTE'), 'anonymous clients cannot invoke the trigger function');
select ok(not has_function_privilege('authenticated', 'atum_private.guard_auth_user_delete()', 'EXECUTE'), 'authenticated clients cannot invoke the trigger function');
select ok(not has_function_privilege('service_role', 'atum_private.guard_auth_user_delete()', 'EXECUTE'), 'service runtime cannot bypass the lifecycle RPC');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '48000000-0000-4000-8000-000000000001',
  '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'membership-delete-guard@example.test', '',
  now(), '{}', '{}', now(), now()
);

select is(
  (select membership_status from atum.ensure_account_membership(
    '48000000-0000-4000-8000-000000000001', decode(repeat('48', 32), 'hex'), null, 1
  )),
  'active',
  'guard fixture starts with an active membership'
);
select throws_ok(
  $$delete from auth.users where id = '48000000-0000-4000-8000-000000000001'$$,
  '55000', 'account_membership_retirement_required',
  'active membership blocks raw Supabase Auth deletion'
);
select ok(
  atum.suspend_account_membership(
    '48000000-0000-4000-8000-000000000001', 'security review', 'm48-suspend'
  ),
  'fixture can enter the suspended lifecycle state'
);
select throws_ok(
  $$delete from auth.users where id = '48000000-0000-4000-8000-000000000001'$$,
  '55000', 'account_membership_retirement_required',
  'suspension does not substitute for retirement'
);
select ok(
  atum.retire_account_membership(
    '48000000-0000-4000-8000-000000000001', 'account deletion', 'm48-retire'
  ),
  'canonical retirement releases membership authority'
);
delete from auth.users where id = '48000000-0000-4000-8000-000000000001';
select ok(
  not exists(select 1 from auth.users where id = '48000000-0000-4000-8000-000000000001')
  and (select user_id is null from atum.account_memberships
       where id = (select membership_id from atum.account_membership_identifiers
                   where identifier_fingerprint = decode(repeat('48', 32), 'hex') limit 1)),
  'retired membership permits Auth deletion and preserves a redacted tombstone'
);

select * from finish();
rollback;
