begin;

create extension if not exists pgtap with schema extensions;
select plan(62);

select has_table('atum', 'account_memberships', 'account membership is server-owned');
select has_table('atum', 'account_membership_identifiers', 'verified identifier claims are separate');
select ok((select relrowsecurity from pg_class where oid = 'atum.account_memberships'::regclass), 'memberships have RLS');
select ok((select relrowsecurity from pg_class where oid = 'atum.account_membership_identifiers'::regclass), 'identifier claims have RLS');
select ok(not has_table_privilege('anon', 'atum.account_memberships', 'SELECT'), 'anonymous clients cannot read memberships');
select ok(not has_table_privilege('authenticated', 'atum.account_memberships', 'SELECT'), 'authenticated clients cannot read memberships');
select ok(not has_table_privilege('service_role', 'atum.account_memberships', 'SELECT'), 'service runtime cannot enumerate memberships directly');
select ok(not has_table_privilege('anon', 'atum.account_membership_identifiers', 'SELECT'), 'anonymous clients cannot read identifier claims');
select ok(not has_table_privilege('authenticated', 'atum.account_membership_identifiers', 'SELECT'), 'authenticated clients cannot read identifier claims');
select ok(not has_table_privilege('service_role', 'atum.account_membership_identifiers', 'SELECT'), 'service runtime cannot enumerate identifier claims directly');

select ok(has_function_privilege('service_role', 'atum.ensure_account_membership(uuid,bytea,bytea,integer)', 'EXECUTE'), 'service runtime can ensure membership');
select ok(has_function_privilege('service_role', 'atum.resume_account_membership(uuid,bytea,bytea,integer)', 'EXECUTE'), 'service runtime can explicitly resume membership');
select ok(has_function_privilege('service_role', 'atum.resolve_or_create_active_app_installation(uuid,uuid)', 'EXECUTE'), 'service runtime can use the membership-fenced installation wrapper');
select ok(not has_function_privilege('service_role', 'atum.establish_active_app_account_link(uuid,uuid,uuid,text,uuid,text,text)', 'EXECUTE'), 'public runtime cannot use the founder operator-link shortcut');
select ok(has_function_privilege('service_role', 'atum.suspend_account_membership(uuid,text,text)', 'EXECUTE'), 'service runtime can suspend membership');
select ok(has_function_privilege('service_role', 'atum.retire_account_membership(uuid,text,text)', 'EXECUTE'), 'service runtime can retire membership');
select ok(not has_function_privilege('authenticated', 'atum.ensure_account_membership(uuid,bytea,bytea,integer)', 'EXECUTE'), 'browser cannot ensure membership');
select ok(not has_function_privilege('authenticated', 'atum.resolve_or_create_active_app_installation(uuid,uuid)', 'EXECUTE'), 'browser cannot mint pairwise identity');
select ok(not has_function_privilege('service_role', 'atum.resolve_or_create_app_installation(uuid,uuid)', 'EXECUTE'), 'unfenced installation resolver stays private');
select ok(not has_function_privilege('service_role', 'atum.establish_app_account_link(uuid,uuid,uuid,text,uuid,text,text)', 'EXECUTE'), 'unfenced link mutation stays private');
select ok(not exists (
  select 1 from information_schema.columns column_entry
  where column_entry.table_schema = 'atum'
    and column_entry.table_name in ('account_memberships', 'account_membership_identifiers')
    and column_entry.column_name in ('email', 'phone', 'normalized_email', 'normalized_phone', 'identifier_value')
), 'membership storage has no raw contact column');
select is((select count(*)::integer from atum.account_memberships), 0, 'migration seeds no membership');
select is((select count(*)::integer from atum.account_membership_identifiers), 0, 'migration seeds no identifier claim');

insert into atum.apps (id, slug, display_name, verification_tier)
values ('47000000-0000-4000-8000-000000000010', 'membership-probe', 'Membership Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '47000000-0000-4000-8000-000000000011',
  '47000000-0000-4000-8000-000000000010',
  '1.0.0', 'internal', 2, repeat('4', 64), 'approved', 'passed', repeat('5', 64)
);
update atum.apps
set active_version_id = '47000000-0000-4000-8000-000000000011', status = 'active'
where id = '47000000-0000-4000-8000-000000000010';

insert into auth.users (
  id, instance_id, aud, role, email, phone, encrypted_password,
  email_confirmed_at, phone_confirmed_at, raw_app_meta_data,
  raw_user_meta_data, created_at, updated_at
) values
  ('47000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-email@example.test', null, '',
   now(), null, '{}', '{}', now(), now()),
  ('47000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', null, '+84911111111', '',
   null, now(), '{}', '{}', now(), now()),
  ('47000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-both@example.test', '+84922222222', '',
   now(), now(), '{}', '{}', now(), now()),
  ('47000000-0000-4000-8000-000000000004', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-unverified@example.test', null, '',
   null, null, '{}', '{}', now(), now()),
  ('47000000-0000-4000-8000-000000000005', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-conflict@example.test', null, '',
   now(), null, '{}', '{}', now(), now()),
  ('47000000-0000-4000-8000-000000000006', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'membership-inactive@example.test', null, '',
   now(), null, '{}', '{}', now(), now());

select throws_ok(
  $$select * from atum.ensure_account_membership('47000000-0000-4000-8000-000000000004',null,null,1)$$,
  '42501', 'account_membership_identifier_unverified', 'unverified identifiers cannot activate membership'
);
select throws_ok(
  $$select * from atum.ensure_account_membership('47000000-0000-4000-8000-000000000001',null,null,1)$$,
  '22023', 'account_membership_fingerprint_mismatch', 'verified auth state requires the corresponding server fingerprint'
);

select is(
  (select membership_status from atum.ensure_account_membership(
    '47000000-0000-4000-8000-000000000001', decode(repeat('11', 32), 'hex'), null, 1
  )), 'active', 'email-first account activates'
);
select ok((select email_verified and not phone_verified from atum.account_memberships where user_id = '47000000-0000-4000-8000-000000000001'), 'email verification snapshot is server-owned');
select is((select count(*)::integer from atum.account_memberships where user_id = '47000000-0000-4000-8000-000000000001'), 1, 'email-first activation creates one membership');
select is((select count(*)::integer from atum.account_membership_identifiers where identifier_kind = 'email' and status = 'active'), 1, 'email-first activation creates one opaque claim');
select set_config('test.m47_email_membership', (select membership_id::text from atum.ensure_account_membership(
  '47000000-0000-4000-8000-000000000001', decode(repeat('11', 32), 'hex'), null, 1
)), true);
select is((select membership_id::text from atum.ensure_account_membership(
  '47000000-0000-4000-8000-000000000001', decode(repeat('11', 32), 'hex'), null, 1
)), current_setting('test.m47_email_membership'), 'membership ensure is idempotent');
select is((select count(*)::integer from atum.account_membership_identifiers where membership_id = current_setting('test.m47_email_membership')::uuid), 1, 'idempotent ensure creates no duplicate identifier');

select is(
  (select membership_status from atum.ensure_account_membership(
    '47000000-0000-4000-8000-000000000002', null, decode(repeat('22', 32), 'hex'), 1
  )), 'active', 'phone-first account activates'
);
select ok((select not email_verified and phone_verified from atum.account_memberships where user_id = '47000000-0000-4000-8000-000000000002'), 'phone verification is first-class membership input');
select is(
  (select membership_status from atum.ensure_account_membership(
    '47000000-0000-4000-8000-000000000003', decode(repeat('33', 32), 'hex'), decode(repeat('44', 32), 'hex'), 1
  )), 'active', 'account with both verified identifiers activates'
);
select is((select count(*)::integer from atum.account_membership_identifiers identifier join atum.account_memberships membership on membership.id = identifier.membership_id where membership.user_id = '47000000-0000-4000-8000-000000000003' and identifier.status = 'active'), 2, 'both verified identifiers receive distinct opaque claims');
select throws_ok(
  $$select * from atum.ensure_account_membership('47000000-0000-4000-8000-000000000005',decode(repeat('11',32),'hex'),null,1)$$,
  '23505', 'account_membership_identifier_conflict', 'one verified fingerprint cannot activate two accounts'
);
select is((select count(*)::integer from atum.account_memberships where user_id = '47000000-0000-4000-8000-000000000005'), 0, 'conflict creates no partial membership');
select throws_ok(
  $$select * from atum.resolve_or_create_active_app_installation('47000000-0000-4000-8000-000000000010','47000000-0000-4000-8000-000000000006')$$,
  '42501', 'account_membership_inactive', 'installation wrapper rejects an account without active membership'
);

select set_config('test.m47_installation', (select installation_id::text
  from atum.resolve_or_create_active_app_installation(
    '47000000-0000-4000-8000-000000000010', '47000000-0000-4000-8000-000000000001'
  )), true);
select ok(current_setting('test.m47_installation')::uuid is not null, 'active member receives an installation');
select set_config('test.m47_subject', (select subject_token
  from atum.resolve_or_create_active_app_installation(
    '47000000-0000-4000-8000-000000000010', '47000000-0000-4000-8000-000000000001'
  )), true);
select ok(current_setting('test.m47_subject') ~ '^ps_[A-Za-z0-9_-]{43}$', 'membership wrapper preserves opaque pairwise subject bytes');
select set_config('test.m47_link', (
  atum.establish_active_app_account_link(
    '47000000-0000-4000-8000-000000000010',
    '47000000-0000-4000-8000-000000000001',
    current_setting('test.m47_installation')::uuid,
    current_setting('test.m47_subject'),
    '47000000-0000-4000-8000-000000000011',
    repeat('M', 43), 'm47-link'
  ) ->> 'link_id'
), true);
select is((select authority_state from atum.app_account_links where id = current_setting('test.m47_link')::uuid), 'active', 'active member can establish account authority');
select ok(atum.suspend_account_membership('47000000-0000-4000-8000-000000000001', 'security review', 'm47-suspend'), 'membership suspension succeeds');
select is((select status from atum.app_installations where id = current_setting('test.m47_installation')::uuid), 'revoked', 'suspension revokes active installations');
select is((select authority_state from atum.app_account_links where id = current_setting('test.m47_link')::uuid), 'unlinked', 'suspension unlinks account authority');
select throws_ok(
  $$select * from atum.resolve_or_create_active_app_installation('47000000-0000-4000-8000-000000000010','47000000-0000-4000-8000-000000000001')$$,
  '42501', 'account_membership_inactive', 'suspended membership cannot reactivate an installation'
);
select throws_ok(
  $$select * from atum.ensure_account_membership('47000000-0000-4000-8000-000000000001',decode(repeat('11',32),'hex'),null,1)$$,
  '42501', 'account_membership_suspended', 'ordinary login sync cannot silently resume a suspended membership'
);
select is(
  (select membership_status from atum.resume_account_membership(
    '47000000-0000-4000-8000-000000000001', decode(repeat('11', 32), 'hex'), null, 1
  )), 'active', 'explicit recovery resumes membership'
);
select is((select installation_id::text from atum.resolve_or_create_active_app_installation(
  '47000000-0000-4000-8000-000000000010', '47000000-0000-4000-8000-000000000001'
)), current_setting('test.m47_installation'), 'resumed membership reuses the same installation');
select ok(atum.retire_account_membership('47000000-0000-4000-8000-000000000001', 'account deletion', 'm47-retire'), 'membership retirement succeeds');
select is((select status from atum.account_memberships where id = current_setting('test.m47_email_membership')::uuid), 'deleted', 'retirement leaves a membership tombstone');
select is((select count(*)::integer from atum.account_membership_identifiers where membership_id = current_setting('test.m47_email_membership')::uuid and status = 'active'), 0, 'retirement releases identifier claims');
select is((select status from atum.app_subjects where id = (select subject_id from atum.app_installations where id = current_setting('test.m47_installation')::uuid)), 'deleted', 'retirement deletes pairwise identity through canonical lifecycle');
select throws_ok(
  $$select * from atum.ensure_account_membership('47000000-0000-4000-8000-000000000001',decode(repeat('11',32),'hex'),null,1)$$,
  '55000', 'account_membership_deleted', 'retired Auth user cannot silently reactivate membership'
);
delete from auth.users where id = '47000000-0000-4000-8000-000000000001';
select ok(not exists(select 1 from auth.users where id = '47000000-0000-4000-8000-000000000001'), 'retired membership permits explicit Auth deletion');
select ok((select user_id is null from atum.account_memberships where id = current_setting('test.m47_email_membership')::uuid), 'Auth deletion redacts the membership user reference');
select is((select count(*)::integer from pg_policies where schemaname = 'atum' and tablename in ('account_memberships', 'account_membership_identifiers')), 0, 'no browser policy exposes membership data');
select has_schema('atum_private', 'membership authority has an unexposed implementation schema');
select is((select count(*)::integer from pg_proc procedure join pg_namespace namespace on namespace.oid = procedure.pronamespace where namespace.nspname = 'atum' and procedure.prosecdef and procedure.proname in ('ensure_account_membership','resume_account_membership','resolve_or_create_active_app_installation','establish_active_app_account_link','suspend_account_membership','retire_account_membership')), 0, 'exposed membership RPCs use caller rights');
select is((select count(*)::integer from pg_proc procedure join pg_namespace namespace on namespace.oid = procedure.pronamespace where namespace.nspname = 'atum_private' and procedure.prosecdef and procedure.proname in ('sync_account_membership','require_active_account_membership','resolve_or_create_active_app_installation','establish_active_app_account_link','suspend_account_membership','retire_account_membership')), 6, 'membership authority implementations use definer rights outside the exposed schema');
select ok(not exists (
  select 1 from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname in ('atum', 'atum_private')
    and procedure.proname in ('sync_account_membership','ensure_account_membership','resume_account_membership','require_active_account_membership','resolve_or_create_active_app_installation','establish_active_app_account_link','suspend_account_membership','retire_account_membership')
    and not coalesce(procedure.proconfig @> array['search_path=""'], false)
), 'all membership authority functions pin an empty search path');
select ok(not has_schema_privilege('authenticated', 'atum_private', 'USAGE'), 'browser cannot enter the membership authority schema');
select ok(has_schema_privilege('service_role', 'atum_private', 'USAGE'), 'service runtime can enter the membership authority schema');

select * from finish();
rollback;
