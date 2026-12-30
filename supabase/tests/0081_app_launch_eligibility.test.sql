begin;
create extension if not exists pgtap with schema extensions;
select plan(45);

-- ---------------------------------------------------------------------------
-- Fixtures: a Moon member, an Andy canary member, an Andy non-cohort member;
-- Moon and Andy active with approved versions, one launch key, both
-- declarations enabled.
-- ---------------------------------------------------------------------------
insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('81000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'elig-moon@example.test', '', now(), '{}', '{}', now(), now()),
  ('81000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'elig-canary@example.test', '', now(), '{}', '{}', now(), now()),
  ('81000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'elig-outsider@example.test', '', now(), '{}', '{}', now(), now());
select atum.ensure_account_membership('81000000-0000-4000-8000-000000000001', decode(repeat('91', 32), 'hex'), null, 1);
select atum.ensure_account_membership('81000000-0000-4000-8000-000000000002', decode(repeat('92', 32), 'hex'), null, 1);
select atum.ensure_account_membership('81000000-0000-4000-8000-000000000003', decode(repeat('93', 32), 'hex'), null, 1);

insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values
  ('81000000-0000-4000-8000-000000000013', '00000000-0000-4000-8000-000000000002',
   '9.5.0-launch', 'remote', 'https://moon.example', 0,
   repeat('a', 64), repeat('e', 64), 'approved', 'passed', repeat('c', 64)),
  ('81000000-0000-4000-8000-000000000014', '00000000-0000-4000-8000-000000000003',
   '1.0.0-launch', 'remote', 'https://andy.example', 0,
   repeat('b', 64), repeat('f', 64), 'approved', 'passed', repeat('d', 64));
update atum.apps set active_version_id = '81000000-0000-4000-8000-000000000013', status = 'active'
where id = '00000000-0000-4000-8000-000000000002';
update atum.apps set active_version_id = '81000000-0000-4000-8000-000000000014', status = 'active'
where id = '00000000-0000-4000-8000-000000000003';
select set_config('test.launch_pub',
  rtrim(translate(replace(encode(decode(repeat('cd', 32), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select ok(atum.register_app_launch_signing_key('elig-key', current_setting('test.launch_pub')), 'a launch key is registered');
select lives_ok(
  $$select atum.set_app_launch_endpoint_enabled(atum.register_app_launch_endpoint(
      '00000000-0000-4000-8000-000000000002', '81000000-0000-4000-8000-000000000013',
      '/atum/launch', array['readings', 'chat'],
      atum.app_launch_declaration_digest('00000000-0000-4000-8000-000000000002',
        '81000000-0000-4000-8000-000000000013', '/atum/launch', array['readings', 'chat'])), true)$$,
  'the Moon declaration is enabled');
select lives_ok(
  $$select atum.set_app_launch_endpoint_enabled(atum.register_app_launch_endpoint(
      '00000000-0000-4000-8000-000000000003', '81000000-0000-4000-8000-000000000014',
      '/atum/launch', array['chat'],
      atum.app_launch_declaration_digest('00000000-0000-4000-8000-000000000003',
        '81000000-0000-4000-8000-000000000014', '/atum/launch', array['chat'])), true)$$,
  'the Andy declaration is enabled');

-- ---------------------------------------------------------------------------
-- Seed: Moon eligible and ungated; Andy absent.
-- ---------------------------------------------------------------------------
select is(
  (select cohort_gated from atum.app_launch_eligible_apps where app_id = '00000000-0000-4000-8000-000000000002'),
  false, 'Moon is seeded eligible without a cohort gate');
select is(
  (select count(*) from atum.app_launch_eligible_apps where app_id = '00000000-0000-4000-8000-000000000003'),
  0::bigint, 'Andy is not seeded');
select is(
  (select count(*) from atum.app_launch_eligibility_events
   where app_id = '00000000-0000-4000-8000-000000000002' and action = 'enabled' and actor = 'migration:0081'),
  1::bigint, 'the Moon seed is audited');

-- Policy requires eligibility.
select lives_ok(
  $$select atum.configure_app_launch_policy('00000000-0000-4000-8000-000000000002', 'active_member')$$,
  'Moon accepts a non-disabled policy');
select throws_ok(
  $$select atum.configure_app_launch_policy('00000000-0000-4000-8000-000000000003', 'active_member')$$,
  'app_launch_app_ineligible', 'Andy refuses a non-disabled policy while ineligible');
select lives_ok(
  $$select atum.configure_app_launch_policy('00000000-0000-4000-8000-000000000003', 'disabled')$$,
  'a disabled policy needs no eligibility');

-- Issuance refuses an ineligible app.
select throws_ok(
  $$select atum.issue_app_launch_code('81000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000003', 'chat', 0, repeat('1', 64),
      'https://atum.example', 'https://andy.example')$$,
  'app_launch_app_unavailable', 'an ineligible app cannot be launched');

-- Enable Andy, cohort-gated.
select is(
  atum.configure_app_launch_eligibility('00000000-0000-4000-8000-000000000003', true, 'slice 5 canary', true),
  '{"eligible": true, "cohort_gated": true}'::jsonb, 'Andy becomes eligible and cohort-gated');
select lives_ok(
  $$select atum.configure_app_launch_policy('00000000-0000-4000-8000-000000000003', 'active_member')$$,
  'Andy now accepts active_member');

-- Out-of-cohort member: refused before any identity or launch row.
select throws_ok(
  $$select atum.issue_app_launch_code('81000000-0000-4000-8000-000000000003',
      '00000000-0000-4000-8000-000000000003', 'chat', 0, repeat('2', 64),
      'https://atum.example', 'https://andy.example')$$,
  'app_launch_not_in_cohort', 'a member outside the cohort is refused');
select is(
  (select count(*) from atum.app_installations
   where app_id = '00000000-0000-4000-8000-000000000003' and user_id = '81000000-0000-4000-8000-000000000003'),
  0::bigint, 'the refusal created no installation');
select is(
  (select count(*) from atum.app_launch_codes where user_id = '81000000-0000-4000-8000-000000000003'),
  0::bigint, 'the refusal created no launch row');

-- Cohort membership.
select is(atum.set_app_launch_cohort_member('00000000-0000-4000-8000-000000000003',
  '81000000-0000-4000-8000-000000000002', true, 'canary'), true, 'the canary member is added');
select is(atum.set_app_launch_cohort_member('00000000-0000-4000-8000-000000000003',
  '81000000-0000-4000-8000-000000000002', true, 'canary'), false, 'adding twice is a no-op');
select throws_ok(
  $$select atum.set_app_launch_cohort_member('00000000-0000-4000-8000-000000000002',
      '81000000-0000-4000-8000-000000000001', true, '')$$,
  'app_launch_invalid_request', 'an empty reason is refused');
select lives_ok(
  $$select atum.issue_app_launch_code('81000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000003', 'chat', 0, repeat('3', 64),
      'https://atum.example', 'https://andy.example')$$,
  'the canary member launches Andy');
-- That code is signed and redeemed so the disable below can prove consumed
-- codes stay terminal.
select set_config('test.prepared', atum.prepare_next_app_launch_envelope('elig-key')::text, true);
select ok(atum.store_app_launch_signature(
  (current_setting('test.prepared')::jsonb ->> 'launch_id')::uuid, 'elig-key',
  current_setting('test.prepared')::jsonb ->> 'payload_utf8',
  rtrim(translate(replace(encode(decode(repeat('ab', 64), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '=')),
  'the Andy envelope is signed');
select is(atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000003', repeat('3', 64),
  '81000000-0000-4000-8000-000000000041', repeat('3', 64)) ->> 'outcome', 'redeemed', 'the Andy launch redeems');
select is(atum.set_app_launch_cohort_member('00000000-0000-4000-8000-000000000003',
  '81000000-0000-4000-8000-000000000002', false, 'pause'), true, 'the canary member is removed');
select throws_ok(
  $$select atum.issue_app_launch_code('81000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000003', 'chat', 0, repeat('4', 64),
      'https://atum.example', 'https://andy.example')$$,
  'app_launch_not_in_cohort', 'removal takes effect immediately');
select is(atum.set_app_launch_cohort_member('00000000-0000-4000-8000-000000000003',
  '81000000-0000-4000-8000-000000000002', true, 'resume'), true, 'the canary member is re-added');
select lives_ok(
  $$select atum.issue_app_launch_code('81000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000003', 'chat', 0, repeat('5', 64),
      'https://atum.example', 'https://andy.example')$$,
  'the re-added member launches again');

-- Disable: issuance blocked, policy disabled, declaration disabled,
-- outstanding codes invalidated, cohort gone, all audited.
select is(
  atum.configure_app_launch_eligibility('00000000-0000-4000-8000-000000000003', false, 'rollback drill'),
  '{"eligible": false, "invalidated_codes": 1, "disabled_endpoints": 1}'::jsonb,
  'disabling reports what it closed (the redeemed code is not counted)');
select is(
  (select state from atum.app_launch_codes where app_id = '00000000-0000-4000-8000-000000000003' and code_hash is null and state = 'redeemed'),
  'redeemed', 'the consumed code stays terminal through the disable');
select is((select launch_policy from atum.apps where id = '00000000-0000-4000-8000-000000000003'),
  'disabled', 'the policy is disabled');
select is((select enabled from atum.app_launch_endpoints where app_id = '00000000-0000-4000-8000-000000000003'),
  false, 'the declaration is disabled');
select is(
  (select count(*) from atum.app_launch_codes
   where app_id = '00000000-0000-4000-8000-000000000003' and state = 'invalidated' and code_hash is null),
  1::bigint, 'the outstanding code is invalidated');
select is(
  (select count(*) from atum.app_launch_cohort_members where app_id = '00000000-0000-4000-8000-000000000003'),
  0::bigint, 'the cohort is removed with eligibility');
select throws_ok(
  $$select atum.issue_app_launch_code('81000000-0000-4000-8000-000000000002',
      '00000000-0000-4000-8000-000000000003', 'chat', 0, repeat('6', 64),
      'https://atum.example', 'https://andy.example')$$,
  'app_launch_app_unavailable', 'a disabled app refuses the canary too');
select is(
  (select array_agg(action order by id) from atum.app_launch_eligibility_events
   where app_id = '00000000-0000-4000-8000-000000000003'),
  array['enabled', 'cohort_member_added', 'cohort_member_removed', 'cohort_member_added', 'disabled'],
  'every change is audited in order');
select is(
  (select count(*) from atum.app_launch_eligibility_events where actor is null or actor = ''),
  0::bigint, 'every event names an actor');

-- The actor is the caller, never the definer: direct SQL names the session
-- user; a PostgREST call names the JWT subject when there is one, otherwise
-- the role PostgREST switched to.
select is(
  (select actor from atum.app_launch_eligibility_events where app_id = '00000000-0000-4000-8000-000000000003' order by id desc limit 1),
  'session:' || session_user::text, 'direct SQL is audited as the session user');
select set_config('request.jwt.claim.sub', '81000000-0000-4000-8000-000000000002', true);
select atum.configure_app_launch_eligibility('00000000-0000-4000-8000-000000000003', true, 'actor probe', true);
select is(
  (select actor from atum.app_launch_eligibility_events where app_id = '00000000-0000-4000-8000-000000000003' order by id desc limit 1),
  '81000000-0000-4000-8000-000000000002', 'a PostgREST call with a subject is audited as that subject');
select set_config('request.jwt.claim.sub', '', true);
set local role service_role;
select atum.set_app_launch_cohort_member('00000000-0000-4000-8000-000000000003', '81000000-0000-4000-8000-000000000002', true, 'actor probe');
reset role;
select is(
  (select actor from atum.app_launch_eligibility_events where app_id = '00000000-0000-4000-8000-000000000003' order by id desc limit 1),
  'role:service_role', 'a subjectless service-role call is audited as that role, not the definer');
select atum.configure_app_launch_eligibility('00000000-0000-4000-8000-000000000003', false, 'actor probe done');

-- Lock order: policy configuration takes the app row before the eligibility
-- row, the same order issuance and disable use.
select ok(
  position('from atum.apps app where app.id = target_app_id for update' in
    pg_get_functiondef('atum.configure_app_launch_policy(uuid, text)'::regprocedure))
  < position('atum.app_launch_eligible_apps' in
    pg_get_functiondef('atum.configure_app_launch_policy(uuid, text)'::regprocedure)),
  'policy configuration locks the app row before the eligibility row');
select ok(
  position('from atum.apps app where app.id = target_app_id for update' in
    pg_get_functiondef('atum.set_app_launch_cohort_member(uuid, uuid, boolean, text)'::regprocedure))
  < position('atum.app_launch_eligible_apps' in
    pg_get_functiondef('atum.set_app_launch_cohort_member(uuid, uuid, boolean, text)'::regprocedure)),
  'cohort mutation locks the app row before the eligibility row');

-- Moon is untouched.
select lives_ok(
  $$select atum.issue_app_launch_code('81000000-0000-4000-8000-000000000001',
      '00000000-0000-4000-8000-000000000002', 'chat', 0, repeat('7', 64),
      'https://atum.example', 'https://moon.example')$$,
  'Moon issuance is unaffected');

-- Grants and RLS.
select is(
  (select bool_or(has_function_privilege(r, f, 'execute'))
   from unnest(array['anon', 'authenticated', 'atum_lifecycle_signing_authority', 'atum_launch_signing_authority']) r,
        unnest(array['atum.configure_app_launch_eligibility(uuid, boolean, text, boolean)',
                     'atum.set_app_launch_cohort_member(uuid, uuid, boolean, text)']) f),
  false, 'no browser or signer role may execute the eligibility RPCs');
select is(
  has_function_privilege('service_role', 'atum.configure_app_launch_eligibility(uuid, boolean, text, boolean)', 'execute')
  and has_function_privilege('service_role', 'atum.set_app_launch_cohort_member(uuid, uuid, boolean, text)', 'execute'),
  true, 'service_role executes both eligibility RPCs');
select is(
  (select bool_or(has_table_privilege(r, t, 'select, insert, update, delete'))
   from unnest(array['anon', 'authenticated']) r,
        unnest(array['atum.app_launch_eligible_apps', 'atum.app_launch_cohort_members', 'atum.app_launch_eligibility_events']) t),
  false, 'browser roles have no direct access to the eligibility tables');
select is(
  has_sequence_privilege('anon', pg_get_serial_sequence('atum.app_launch_eligibility_events', 'id'), 'usage')
  or has_sequence_privilege('authenticated', pg_get_serial_sequence('atum.app_launch_eligibility_events', 'id'), 'usage'),
  false, 'browser roles cannot touch the audit sequence');
select is(
  (select bool_and(relrowsecurity) from pg_class
   where oid in ('atum.app_launch_eligible_apps'::regclass, 'atum.app_launch_cohort_members'::regclass,
                 'atum.app_launch_eligibility_events'::regclass)),
  true, 'the eligibility tables are row-level secured');

select * from finish();
rollback;
