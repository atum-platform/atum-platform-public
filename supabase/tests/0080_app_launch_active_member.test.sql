begin;
create extension if not exists pgtap with schema extensions;
select plan(42);

-- ---------------------------------------------------------------------------
-- Fixtures: a member who never linked Moon, a member with a revoked
-- installation, a linked member; Moon active with an approved version, a
-- launch key, an enabled declaration.
-- ---------------------------------------------------------------------------
insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('80000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'jit-fresh@example.test', '', now(), '{}', '{}', now(), now()),
  ('80000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'jit-revoked@example.test', '', now(), '{}', '{}', now(), now()),
  ('80000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'jit-linked@example.test', '', now(), '{}', '{}', now(), now());
select atum.ensure_account_membership('80000000-0000-4000-8000-000000000001', decode(repeat('81', 32), 'hex'), null, 1);
select atum.ensure_account_membership('80000000-0000-4000-8000-000000000002', decode(repeat('82', 32), 'hex'), null, 1);
select atum.ensure_account_membership('80000000-0000-4000-8000-000000000003', decode(repeat('83', 32), 'hex'), null, 1);

insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values
  ('80000000-0000-4000-8000-000000000013', '00000000-0000-4000-8000-000000000002',
   '9.4.0-launch', 'remote', 'https://moon.example', 0,
   repeat('a', 64), repeat('e', 64), 'approved', 'passed', repeat('c', 64));
update atum.apps
set active_version_id = '80000000-0000-4000-8000-000000000013', status = 'active'
where id = '00000000-0000-4000-8000-000000000002';
select set_config('test.launch_pub',
  rtrim(translate(replace(encode(decode(repeat('ab', 32), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select ok(atum.register_app_launch_signing_key('jit-key', current_setting('test.launch_pub')), 'a launch key is registered');
select lives_ok(
  $$select atum.set_app_launch_endpoint_enabled(atum.register_app_launch_endpoint(
      '00000000-0000-4000-8000-000000000002', '80000000-0000-4000-8000-000000000013',
      '/atum/launch', array['readings', 'chat'],
      atum.app_launch_declaration_digest('00000000-0000-4000-8000-000000000002',
        '80000000-0000-4000-8000-000000000013', '/atum/launch', array['readings', 'chat'])), true)$$,
  'the declaration is enabled');

-- A revoked installation for member two (created then revoked).
select set_config('test.revoked_installation', (
  select installation_id::text from atum.resolve_or_create_app_installation(
    '00000000-0000-4000-8000-000000000002', '80000000-0000-4000-8000-000000000002')
), true);
update atum.app_installations set status = 'revoked', revoked_at = now()
where id = current_setting('test.revoked_installation')::uuid;

-- A linked member three.
select set_config('test.linked_installation', (
  select installation_id::text from atum.resolve_or_create_app_installation(
    '00000000-0000-4000-8000-000000000002', '80000000-0000-4000-8000-000000000003')
), true);
update atum.app_installations set link_epoch = 2
where id = current_setting('test.linked_installation')::uuid;
insert into atum.app_account_links (
  id, app_id, installation_id, subject_id, established_app_version_id,
  external_account_ref, link_origin, authority_state, linked_at
) select
  '80000000-0000-4000-8000-000000000033', installation.app_id, installation.id, installation.subject_id,
  '80000000-0000-4000-8000-000000000013', repeat('L', 43), 'explicit', 'active', now()
from atum.app_installations installation where installation.id = current_setting('test.linked_installation')::uuid;

-- ---------------------------------------------------------------------------
-- linked_only keeps refusing a never-linked member.
-- ---------------------------------------------------------------------------
select lives_ok($$select atum.configure_app_launch_policy('00000000-0000-4000-8000-000000000002', 'linked_only')$$, 'linked_only');
select throws_ok(
  $$select atum.issue_app_launch_code('80000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'readings', 0, repeat('1', 64), 'https://atum.example', 'https://moon.example')$$,
  '42501', 'app_launch_not_linked', 'linked_only still refuses a never-linked member');

-- ---------------------------------------------------------------------------
-- active_member: first open mints exactly one subject and installation.
-- ---------------------------------------------------------------------------
select lives_ok($$select atum.configure_app_launch_policy('00000000-0000-4000-8000-000000000002', 'active_member')$$, 'active_member');
select set_config('test.subjects_before', (select count(*)::text from atum.app_subjects), true);
select set_config('test.installations_before', (select count(*)::text from atum.app_installations), true);
select set_config('test.links_before', (select count(*)::text from atum.app_account_links), true);
select set_config('test.events_before', (select count(*)::text from atum.app_identity_events where user_id = '80000000-0000-4000-8000-000000000001'), true);
select set_config('test.andy_before', (select count(*)::text from atum.app_subjects where app_id = '00000000-0000-4000-8000-000000000003'), true);

select set_config('test.launch_one', atum.issue_app_launch_code(
  '80000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'readings', 0, repeat('1', 64), 'https://atum.example', 'https://moon.example'
)::text, true);
select is((select count(*) - current_setting('test.subjects_before')::bigint from atum.app_subjects), 1::bigint,
  'the first open creates exactly one subject');
select is((select count(*) - current_setting('test.installations_before')::bigint from atum.app_installations), 1::bigint,
  'the first open creates exactly one installation');
select is((select count(*) - current_setting('test.links_before')::bigint from atum.app_account_links), 0::bigint,
  'the first open creates no link row');
select is((select count(*) - current_setting('test.andy_before')::bigint from atum.app_subjects where app_id = '00000000-0000-4000-8000-000000000003'), 0::bigint,
  'no subject is created for another app');
select is((select count(*)::integer from atum.app_identity_events e
  where e.user_id = '80000000-0000-4000-8000-000000000001' and e.event_type = 'subject_created'), 1,
  'exactly one subject_created event');
select is((select count(*)::integer from atum.app_identity_events e
  where e.user_id = '80000000-0000-4000-8000-000000000001' and e.event_type = 'installation_created'), 1,
  'exactly one installation_created event');
select is((select link_state from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'shadow', 'the code carries the shadow state');
select is((select link_epoch from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), null::integer, 'a shadow code has no epoch');
select is((select (payload_utf8::jsonb -> 'subject' ->> 'link_state') from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'shadow', 'the signed subject is shadow');
select ok((select payload_utf8::jsonb -> 'subject' ? 'link_epoch' from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid) = false, 'the signed shadow subject has no link_epoch key');
select is((select payload_utf8::jsonb -> 'subject' ->> 'pairwise_subject' from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid),
  (select subject.subject_token from atum.app_subjects subject
   where subject.app_id = '00000000-0000-4000-8000-000000000002' and subject.user_id = '80000000-0000-4000-8000-000000000001' and subject.is_primary),
  'the signed subject is the member''s primary pairwise subject for Moon');
select is((select array_agg(k order by k) from atum.app_launch_codes, jsonb_object_keys(payload_utf8::jsonb -> 'subject') k
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid),
  array['installation_id', 'link_state', 'pairwise_subject'], 'the signed shadow subject carries exactly three fields');

-- Second open: same identity, no new rows.
select set_config('test.launch_two', atum.issue_app_launch_code(
  '80000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'chat', 0, repeat('2', 64), 'https://atum.example', 'https://moon.example'
)::text, true);
select is((select count(*) - current_setting('test.subjects_before')::bigint from atum.app_subjects), 1::bigint,
  'the second open creates no subject');
select is((select count(*) - current_setting('test.installations_before')::bigint from atum.app_installations), 1::bigint,
  'the second open creates no installation');
select is((select count(*) - current_setting('test.events_before')::bigint from atum.app_identity_events
  where user_id = '80000000-0000-4000-8000-000000000001'), 2::bigint,
  'no identity event beyond the first open''s two');
select is(
  (select pairwise_subject from atum.app_launch_codes where id = (current_setting('test.launch_two')::jsonb ->> 'launch_id')::uuid),
  (select pairwise_subject from atum.app_launch_codes where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid),
  'the second open reuses the same pairwise subject');
select is(
  (select installation_id from atum.app_launch_codes where id = (current_setting('test.launch_two')::jsonb ->> 'launch_id')::uuid),
  (select installation_id from atum.app_launch_codes where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid),
  'the second open reuses the same installation');

-- Redemption of a shadow launch returns the wire (after signing).
select set_config('test.prepared', atum.prepare_next_app_launch_envelope('jit-key')::text, true);
select ok(atum.store_app_launch_signature(
  (current_setting('test.prepared')::jsonb ->> 'launch_id')::uuid, 'jit-key',
  current_setting('test.prepared')::jsonb ->> 'payload_utf8',
  rtrim(translate(replace(encode(decode(repeat('ab', 64), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '=')),
  'the shadow envelope is signed');
select is(atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000002', repeat('1', 64),
  '80000000-0000-4000-8000-000000000041', repeat('1', 64)) ->> 'outcome', 'redeemed', 'a shadow launch redeems');

-- ---------------------------------------------------------------------------
-- Refusals under active_member.
-- ---------------------------------------------------------------------------
select throws_ok(
  $$select atum.issue_app_launch_code('80000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
      'readings', 0, repeat('3', 64), 'https://atum.example', 'https://moon.example')$$,
  '55000', 'app_launch_link_unavailable', 'a revoked installation is refused, never reactivated');
select is((select status from atum.app_installations where id = current_setting('test.revoked_installation')::uuid), 'revoked',
  'the revoked installation stays revoked');

select set_config('test.launch_linked', atum.issue_app_launch_code(
  '80000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000002',
  'readings', 0, repeat('4', 64), 'https://atum.example', 'https://moon.example'
)::text, true);
select is((select link_state from atum.app_launch_codes
  where id = (current_setting('test.launch_linked')::jsonb ->> 'launch_id')::uuid), 'linked', 'a linked member still signs linked');
select is((select link_epoch from atum.app_launch_codes
  where id = (current_setting('test.launch_linked')::jsonb ->> 'launch_id')::uuid), 2, 'with its epoch');

-- Unlink member three: refused under active_member too (never a silent relink).
update atum.app_account_links set authority_state = 'unlinked', unlinked_at = now()
where id = '80000000-0000-4000-8000-000000000033';
select throws_ok(
  $$select atum.issue_app_launch_code('80000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000002',
      'readings', 0, repeat('5', 64), 'https://atum.example', 'https://moon.example')$$,
  '42501', 'app_launch_unlinked', 'an unlinked member is refused under active_member');

-- ---------------------------------------------------------------------------
-- Retention purge.
-- ---------------------------------------------------------------------------
select throws_ok($$select atum.purge_terminal_app_launch_rows(interval '1 hour')$$, '22023', 'app_launch_invalid_request',
  'the purge refuses an age under a day');
select is(atum.purge_terminal_app_launch_rows(interval '30 days'), 0, 'nothing is old enough yet');
update atum.app_launch_codes
set issued_at = clock_timestamp() - interval '40 days' - interval '30 seconds',
    expires_at = clock_timestamp() - interval '40 days',
    redeemed_at = clock_timestamp() - interval '40 days'
where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid;
select is(atum.purge_terminal_app_launch_rows(interval '30 days'), 1, 'a redeemed row past the age is purged');
select is((select count(*)::integer from atum.app_launch_codes where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 0,
  'the code row and its payload are gone');
select is((select count(*)::integer from atum.app_launch_redemptions where launch_id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 0,
  'its frozen redemption is gone');
select ok((select count(*) from atum.app_launch_events where launch_id is null and kind = 'issued') >= 1,
  'events outlive the purged row with a null launch id');
select ok(not has_function_privilege('authenticated', 'atum.purge_terminal_app_launch_rows(interval, integer)', 'EXECUTE')
  and not has_function_privilege('atum_launch_signing_authority', 'atum.purge_terminal_app_launch_rows(interval, integer)', 'EXECUTE'),
  'the purge is service-only');
select ok(not has_function_privilege('anon', 'atum.purge_terminal_app_launch_rows(interval, integer)', 'EXECUTE')
  and not has_function_privilege('atum_lifecycle_signing_authority', 'atum.purge_terminal_app_launch_rows(interval, integer)', 'EXECUTE')
  and not exists (
    select 1 from pg_proc where oid = 'atum.purge_terminal_app_launch_rows(interval, integer)'::regprocedure
      and (proacl is null or exists (select 1 from aclexplode(proacl) acl where acl.grantee = 0))),
  'anon, the lifecycle signer, and public are refused the purge');
select ok(has_function_privilege('service_role', 'atum.purge_terminal_app_launch_rows(interval, integer)', 'EXECUTE'),
  'service_role may purge');

-- Mixed terminal states, a bounded limit, and non-terminal preservation.
select set_config('test.launch_expired', atum.issue_app_launch_code('80000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002', 'chat', 0, repeat('a', 64), 'https://atum.example', 'https://moon.example')::text, true);
select set_config('test.launch_invalidated', atum.issue_app_launch_code('80000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002', 'chat', 0, repeat('b', 64), 'https://atum.example', 'https://moon.example')::text, true);
select set_config('test.launch_prepared', atum.issue_app_launch_code('80000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002', 'chat', 0, repeat('c', 64), 'https://atum.example', 'https://moon.example')::text, true);
update atum.app_launch_codes
set state = 'expired', code_hash = null, expired_at = clock_timestamp() - interval '41 days',
    issued_at = clock_timestamp() - interval '41 days' - interval '30 seconds', expires_at = clock_timestamp() - interval '41 days'
where id = (current_setting('test.launch_expired')::jsonb ->> 'launch_id')::uuid;
update atum.app_launch_codes
set state = 'invalidated', code_hash = null, invalidated_at = clock_timestamp() - interval '42 days', invalidation_reason = 'operator',
    issued_at = clock_timestamp() - interval '42 days' - interval '30 seconds', expires_at = clock_timestamp() - interval '42 days'
where id = (current_setting('test.launch_invalidated')::jsonb ->> 'launch_id')::uuid;
update atum.app_launch_codes
set issued_at = clock_timestamp() - interval '43 days' - interval '30 seconds', expires_at = clock_timestamp() - interval '43 days'
where id = (current_setting('test.launch_prepared')::jsonb ->> 'launch_id')::uuid;
select is(atum.purge_terminal_app_launch_rows(interval '30 days', 1), 1, 'the bounded limit purges one row at a time');
select is(atum.purge_terminal_app_launch_rows(interval '30 days', 1), 1, 'the second terminal row goes on the next sweep');
select is(atum.purge_terminal_app_launch_rows(interval '30 days'), 0, 'nothing terminal is left');
select is((select state from atum.app_launch_codes where id = (current_setting('test.launch_prepared')::jsonb ->> 'launch_id')::uuid),
  'prepared', 'an old but non-terminal row is preserved');

select * from finish();
rollback;
