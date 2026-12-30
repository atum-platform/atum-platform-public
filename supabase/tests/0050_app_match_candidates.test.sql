begin;

create extension if not exists pgtap with schema extensions;
select plan(72);

select has_table('atum', 'app_match_candidates', 'generic migration match state exists');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_match_candidates'::regclass),
  'match candidates have RLS enabled');
select ok(not has_table_privilege('anon', 'atum.app_match_candidates', 'SELECT'),
  'anonymous callers cannot enumerate match candidates');
select ok(not has_table_privilege('authenticated', 'atum.app_match_candidates', 'SELECT'),
  'browser callers cannot enumerate match candidates');
select ok(not has_table_privilege('service_role', 'atum.app_match_candidates', 'SELECT'),
  'service runtime cannot enumerate candidate rows directly');
select ok(not exists (
  select 1 from information_schema.columns column_entry
  where column_entry.table_schema = 'atum'
    and column_entry.table_name = 'app_match_candidates'
    and column_entry.column_name in (
      'email', 'phone', 'identifier', 'identifier_fingerprint',
      'external_account_ref', 'provider_account_id', 'claim_token'
    )
), 'candidate storage contains no contact, match digest, provider identity, or claim token');
select is((select count(*)::integer from atum.app_match_candidates), 0,
  'migration starts with no candidate or cohort');

select has_function('atum_private', 'begin_app_match_probe', array['uuid','uuid','integer'],
  'private authority reserves bounded probes');
select has_function('atum_private', 'record_app_match_probe', array['uuid','uuid','integer','text'],
  'private authority records typed probe outcomes');
select has_function('atum_private', 'app_match_candidate_for_user', array['uuid','uuid'],
  'private authority reads one user and app binding');
select has_function('atum_private', 'dismiss_app_match_candidate', array['uuid','uuid'],
  'private authority persists dismissal');
select has_function('atum_private', 'complete_app_match_link', array['uuid','uuid','uuid','text','text'],
  'private authority links a provider claim atomically');
select has_function('atum_private', 'rearm_app_match_candidate', array['uuid','uuid','integer'],
  'private authority has a targeted operator recovery path');
select ok(has_function_privilege('service_role', 'atum.begin_app_match_probe(uuid,uuid,integer)', 'EXECUTE'),
  'service runtime may reserve a probe through the exposed wrapper');
select ok(has_function_privilege('service_role', 'atum.record_app_match_probe(uuid,uuid,integer,text)', 'EXECUTE'),
  'service runtime may record a probe through the exposed wrapper');
select ok(has_function_privilege('service_role', 'atum.app_match_candidate_for_user(uuid,uuid)', 'EXECUTE'),
  'service runtime may read only the targeted candidate status');
select ok(has_function_privilege('service_role', 'atum.dismiss_app_match_candidate(uuid,uuid)', 'EXECUTE'),
  'service runtime may persist a targeted dismissal');
select ok(not has_function_privilege('service_role', 'atum.complete_app_match_link(uuid,uuid,uuid,text,text)', 'EXECUTE'),
  'discovery completion cannot stand in for a provider-issued claim');
select ok(not has_function_privilege('authenticated', 'atum.begin_app_match_probe(uuid,uuid,integer)', 'EXECUTE'),
  'browser cannot invoke the match oracle');
select ok(not has_schema_privilege('authenticated', 'atum_private', 'USAGE'),
  'browser cannot enter the match authority schema');
select ok(not has_function_privilege(
  'service_role', 'atum_private.rearm_app_match_candidate(uuid,uuid,integer)', 'EXECUTE'
), 'service runtime cannot rearm a terminal candidate');
select ok(not exists (
  select 1 from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname in ('atum', 'atum_private')
    and procedure.proname in (
      'begin_app_match_probe', 'record_app_match_probe',
      'app_match_candidate_for_user', 'dismiss_app_match_candidate',
      'complete_app_match_link', 'rearm_app_match_candidate'
    )
    and not coalesce(procedure.proconfig @> array['search_path=""'], false)
), 'all match authority functions pin an empty search path');
select is((select count(*)::integer from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum'
    and procedure.proname in (
      'begin_app_match_probe', 'record_app_match_probe',
      'app_match_candidate_for_user', 'dismiss_app_match_candidate',
      'complete_app_match_link'
    ) and procedure.prosecdef), 0,
  'exposed wrappers retain caller rights');
select is((select count(*)::integer from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum_private'
    and procedure.proname in (
      'begin_app_match_probe', 'record_app_match_probe',
      'app_match_candidate_for_user', 'dismiss_app_match_candidate',
      'complete_app_match_link', 'rearm_app_match_candidate'
    ) and procedure.prosecdef), 6,
  'unexposed implementations own match state transitions');

insert into atum.apps (id, slug, display_name, verification_tier)
values ('50000000-0000-4000-8000-000000000010', 'match-probe', 'Match Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '50000000-0000-4000-8000-000000000011',
  '50000000-0000-4000-8000-000000000010',
  '1.0.0', 'internal', 2, repeat('5', 64),
  'approved', 'passed', repeat('6', 64)
);
update atum.apps
set active_version_id = '50000000-0000-4000-8000-000000000011', status = 'active'
where id = '50000000-0000-4000-8000-000000000010';

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('50000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'match-one@example.test', '', now(), '{}', '{}', now(), now()),
  ('50000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'match-two@example.test', '', now(), '{}', '{}', now(), now()),
  ('50000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'match-three@example.test', '', now(), '{}', '{}', now(), now()),
  ('50000000-0000-4000-8000-000000000004', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'match-inactive@example.test', '', now(), '{}', '{}', now(), now());

select set_config('test.m50_member_one', (select membership_id::text
  from atum.ensure_account_membership(
    '50000000-0000-4000-8000-000000000001', decode(repeat('51', 32), 'hex'), null, 1
  )), true);
select set_config('test.m50_member_two', (select membership_id::text
  from atum.ensure_account_membership(
    '50000000-0000-4000-8000-000000000002', decode(repeat('52', 32), 'hex'), null, 1
  )), true);
select set_config('test.m50_member_three', (select membership_id::text
  from atum.ensure_account_membership(
    '50000000-0000-4000-8000-000000000003', decode(repeat('53', 32), 'hex'), null, 1
  )), true);

select throws_ok(
  $$select * from atum.begin_app_match_probe(
    '50000000-0000-4000-8000-000000000004',
    '50000000-0000-4000-8000-000000000010', 1
  )$$,
  '42501', 'account_membership_inactive',
  'an inactive Atum account cannot probe an app'
);

create temporary table m50_first_probe as
select * from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010', 1
);
select is((select candidate_status from m50_first_probe),
  'pending', 'first probe creates only pending state');
select ok((select probe_authorized from m50_first_probe),
  'first caller receives probe authority');
select is((select probe_attempts::integer from m50_first_probe),
  1, 'first probe uses attempt one');
select throws_ok(
  $$select atum.complete_app_match_link(
    '50000000-0000-4000-8000-000000000001',
    '50000000-0000-4000-8000-000000000010',
    '50000000-0000-4000-8000-000000000011',
    repeat('P', 43), 'm50-pending-link'
  )$$,
  '42501', 'app_match_link_requires_claim',
  'match discovery never authorizes a pairwise link without a provider claim'
);
select ok(not (select probe_authorized from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010', 1
)), 'a concurrent request cannot duplicate the provider probe');
select is(atum.record_app_match_probe(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010', 1, 'matched'
), 'matched', 'provider success records a typed match');
select ok(not atum_private.rearm_app_match_candidate(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010', 2
), 'operator recovery cannot reopen a matched candidate');
select is(atum.app_match_candidate_for_user(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010'
), 'matched', 'targeted reader returns the stored match state');
select is(atum.dismiss_app_match_candidate(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010'
), 'dismissed', 'the user can persist Not now');
select ok(not atum_private.rearm_app_match_candidate(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010', 2
), 'operator recovery cannot reopen a dismissed candidate');
select is(atum.dismiss_app_match_candidate(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010'
), 'dismissed', 'dismissal is idempotent');

select throws_ok(
  $$select atum.complete_app_match_link(
    '50000000-0000-4000-8000-000000000001',
    '50000000-0000-4000-8000-000000000010',
    '50000000-0000-4000-8000-000000000011', repeat('A', 43), 'm50-link-one'
  )$$,
  '42501', 'app_match_link_requires_claim',
  'even a matched or dismissed discovery requires a real provider claim');
select is(atum.app_match_candidate_for_user(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010'
), 'dismissed', 'refused linking preserves discovery state');
select ok(not atum_private.rearm_app_match_candidate(
  '50000000-0000-4000-8000-000000000001',
  '50000000-0000-4000-8000-000000000010', 2
), 'operator recovery cannot reopen a dismissed candidate');
select is((select count(*)::integer from atum.app_account_links), 0,
  'match completion created no authority row');
select is((select count(*)::integer from atum.app_installations), 0,
  'match completion created no installation side effect');
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox), 0,
  'match completion created no lifecycle work');
select is((select count(*)::integer from atum.app_identity_events), 0,
  'match completion created no identity event');

select is((select candidate_status from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000002',
  '50000000-0000-4000-8000-000000000010', 1
)), 'pending', 'second account gets isolated candidate state');
select is(atum.record_app_match_probe(
  '50000000-0000-4000-8000-000000000002',
  '50000000-0000-4000-8000-000000000010', 1, 'matched'
), 'matched', 'second candidate may be offered before provider authorization');
select throws_ok(
  $$select atum.complete_app_match_link(
    '50000000-0000-4000-8000-000000000002',
    '50000000-0000-4000-8000-000000000010',
    '50000000-0000-4000-8000-000000000011',
    repeat('A', 43), 'm50-link-conflict'
  )$$,
  '42501', 'app_match_link_requires_claim',
  'discovery cannot attach a provider account to any Atum member'
);
select is((select count(*)::integer from atum.app_account_links link
  join atum.app_installations installation on installation.id = link.installation_id
  where installation.user_id = '50000000-0000-4000-8000-000000000002'), 0,
  'link conflict rolls back the installation and link transaction');

select is((select candidate_status from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 1
)), 'pending', 'failure fixture reserves its first probe');
select is(atum.record_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 1, 'probe_failed'
), 'probe_failed', 'provider failure is not collapsed into unmatched');
select is(atum.app_match_candidate_for_user(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010'
), 'probe_failed', 'failure remains explicit in server state');
select ok(not (select probe_authorized from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 1
)), 'immediate provider retry is rate bounded');
update atum.app_match_candidates
set last_probe_at = now() - interval '31 seconds'
where membership_id = current_setting('test.m50_member_three')::uuid
  and app_id = '50000000-0000-4000-8000-000000000010';
select ok((select probe_authorized from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 1
)), 'bounded backoff permits the second provider attempt');
select is((select probe_attempts::integer from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 1
)), 2, 'retry advances the server-owned attempt counter');
select throws_ok(
  $$select atum.record_app_match_probe(
    '50000000-0000-4000-8000-000000000003',
    '50000000-0000-4000-8000-000000000010', 1, 'matched'
  )$$,
  '55000', 'app_match_probe_result_stale',
  'a stale provider response cannot overwrite a newer attempt'
);
select is(atum.record_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 2, 'unmatched'
), 'unmatched', 'the current attempt may record a real no-match');
select ok(not (select probe_authorized from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 1
)), 'unmatched is terminal and does not enumerate repeatedly');
select throws_ok(
  $$select * from atum.begin_app_match_probe(
    '50000000-0000-4000-8000-000000000003',
    '50000000-0000-4000-8000-000000000010', 2
  )$$,
  '22023', 'app_match_key_version_conflict',
  'a key version cannot silently reinterpret a terminal candidate'
);
select throws_ok(
  $$select atum.complete_app_match_link(
    '50000000-0000-4000-8000-000000000003',
    '50000000-0000-4000-8000-000000000010',
    '50000000-0000-4000-8000-000000000011',
    repeat('U', 43), 'm50-unmatched-link'
  )$$,
  '42501', 'app_match_link_requires_claim',
  'an unmatched candidate cannot bypass the provider-claim authority'
);
select ok(atum_private.rearm_app_match_candidate(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 2
), 'an operator can target and rearm a false unmatched result');
create temporary table m50_rearmed_probe as
select * from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 2
);
select ok((select probe_authorized from m50_rearmed_probe),
  'the rearmed candidate authorizes a fresh provider probe');
select is((select probe_attempts::integer from m50_rearmed_probe), 1,
  'operator rearm resets the server-owned attempt budget');
select is(atum.record_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 1, 'probe_failed'
), 'probe_failed', 'rearmed attempt one retains provider failure');
select is(atum.dismiss_app_match_candidate(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010'
), 'probe_failed', 'dismissal cannot mutate a failed probe into dismissed');
update atum.app_match_candidates
set last_probe_at = now() - interval '31 seconds'
where membership_id = current_setting('test.m50_member_three')::uuid
  and app_id = '50000000-0000-4000-8000-000000000010';
select ok((select probe_authorized from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 2
)), 'the second rearmed attempt respects backoff and is authorized');
select is(atum.record_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 2, 'probe_failed'
), 'probe_failed', 'rearmed attempt two retains provider failure');
update atum.app_match_candidates
set last_probe_at = now() - interval '31 seconds'
where membership_id = current_setting('test.m50_member_three')::uuid
  and app_id = '50000000-0000-4000-8000-000000000010';
select ok((select probe_authorized from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 2
)), 'the third and final rearmed attempt is authorized');
select is(atum.record_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 3, 'probe_failed'
), 'probe_failed', 'rearmed attempt three retains provider failure');
update atum.app_match_candidates
set last_probe_at = now() - interval '31 seconds'
where membership_id = current_setting('test.m50_member_three')::uuid
  and app_id = '50000000-0000-4000-8000-000000000010';
select ok(not (select probe_authorized from atum.begin_app_match_probe(
  '50000000-0000-4000-8000-000000000003',
  '50000000-0000-4000-8000-000000000010', 2
)), 'the fourth provider probe remains blocked until an operator rearm');

select ok(atum.retire_account_membership(
  '50000000-0000-4000-8000-000000000001', 'account deletion', 'm50-retire-one'
), 'canonical membership retirement still succeeds');
select is((select status from atum.app_match_candidates
  where membership_id = current_setting('test.m50_member_one')::uuid
    and app_id = '50000000-0000-4000-8000-000000000010'),
  'retired', 'retirement terminalizes migration discovery state');
select is((select count(*)::integer from atum.app_account_links), 0,
  'retirement preserves the absence of unauthorized links');
select throws_ok(
  $$select atum.complete_app_match_link(
    '50000000-0000-4000-8000-000000000001',
    '50000000-0000-4000-8000-000000000010',
    '50000000-0000-4000-8000-000000000011',
    repeat('R', 43), 'm50-retired-link'
  )$$,
  '42501', 'app_match_link_requires_claim',
  'a retired membership cannot use discovery as a provider claim'
);

select * from finish();
rollback;
