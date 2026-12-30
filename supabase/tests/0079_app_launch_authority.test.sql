begin;

create extension if not exists pgtap with schema extensions;
select plan(141);

-- ---------------------------------------------------------------------------
-- Structure, RLS, and the privilege matrix.
-- ---------------------------------------------------------------------------
select has_table('atum', 'app_launch_signing_keys', 'launch signing keys exist');
select has_table('atum', 'app_launch_endpoints', 'launch endpoints exist');
select has_table('atum', 'app_launch_codes', 'launch codes exist');
select has_table('atum', 'app_launch_redemptions', 'launch redemptions exist');
select has_table('atum', 'app_launch_events', 'launch events exist');
select has_column('atum', 'apps', 'launch_policy', 'apps carry a launch policy');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_launch_signing_keys'::regclass),
  'signing keys have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_launch_codes'::regclass),
  'codes have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_launch_redemptions'::regclass),
  'redemptions have RLS enabled');
select ok(not has_table_privilege('service_role', 'atum.app_launch_signing_keys', 'SELECT'),
  'the network-capable runtime cannot read the launch key table');
select ok(not has_table_privilege('service_role', 'atum.app_launch_codes', 'SELECT'),
  'the network-capable runtime cannot read launch codes directly');
select ok(not has_table_privilege('atum_launch_signing_authority', 'atum.app_launch_codes', 'SELECT'),
  'the launch signer cannot read codes directly');
select ok(not has_table_privilege('atum_launch_signing_authority', 'atum.app_launch_endpoints', 'SELECT'),
  'the launch signer cannot read declarations directly');
select ok(not has_table_privilege('atum_lifecycle_signing_authority', 'atum.app_launch_codes', 'SELECT'),
  'the lifecycle signer cannot read launch codes');
select ok(has_schema_privilege('atum_launch_signing_authority', 'atum', 'USAGE'),
  'the launch signer can resolve its explicit entry points');

select ok(has_function_privilege('atum_launch_signing_authority',
  'atum.assert_app_launch_signing_key(text,text)', 'EXECUTE'),
  'the launch signer can assert its operator-provisioned key');
select ok(has_function_privilege('atum_launch_signing_authority',
  'atum.prepare_next_app_launch_envelope(text)', 'EXECUTE'),
  'the launch signer can fetch prepared bytes');
select ok(has_function_privilege('atum_launch_signing_authority',
  'atum.store_app_launch_signature(uuid,text,text,text)', 'EXECUTE'),
  'the launch signer can store a detached signature');
select ok(has_function_privilege('atum_launch_signing_authority',
  'atum.quarantine_app_launch_envelope(uuid,text)', 'EXECUTE'),
  'the launch signer can quarantine a malformed row');
select ok(not has_function_privilege('atum_launch_signing_authority',
  'atum.register_app_launch_signing_key(text,text,integer)', 'EXECUTE'),
  'the launch signer cannot register or rotate keys');
select ok(not has_function_privilege('atum_launch_signing_authority',
  'atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text)', 'EXECUTE'),
  'the launch signer cannot mint codes');
select ok(not has_function_privilege('atum_launch_signing_authority',
  'atum.redeem_app_launch_code(uuid,text,uuid,text)', 'EXECUTE'),
  'the launch signer cannot redeem codes');
select ok(not has_function_privilege('atum_launch_signing_authority',
  'atum.prepare_next_app_lifecycle_envelope(text)', 'EXECUTE'),
  'the launch signer cannot touch lifecycle envelopes');
select ok(not has_function_privilege('atum_launch_signing_authority',
  'atum.store_app_lifecycle_signature(uuid,text,text,text)', 'EXECUTE'),
  'the launch signer cannot store lifecycle signatures');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.prepare_next_app_launch_envelope(text)', 'EXECUTE'),
  'the lifecycle signer cannot fetch launch bytes');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.store_app_launch_signature(uuid,text,text,text)', 'EXECUTE'),
  'the lifecycle signer cannot store launch signatures');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.assert_app_launch_signing_key(text,text)', 'EXECUTE'),
  'the lifecycle signer cannot assert launch keys');
select ok(not has_function_privilege('service_role',
  'atum.store_app_launch_signature(uuid,text,text,text)', 'EXECUTE'),
  'the network-capable runtime cannot inject launch signatures');
select ok(not has_function_privilege('service_role',
  'atum.prepare_next_app_launch_envelope(text)', 'EXECUTE'),
  'the network-capable runtime cannot fetch signing bytes');
select ok(has_function_privilege('service_role',
  'atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text)', 'EXECUTE'),
  'the runtime can mint codes');
select ok(has_function_privilege('service_role',
  'atum.redeem_app_launch_code(uuid,text,uuid,text)', 'EXECUTE'),
  'the runtime can redeem codes');
select ok(has_function_privilege('service_role',
  'atum.get_app_launch_verification_keys()', 'EXECUTE'),
  'the runtime can read verification keys');
select ok(not has_function_privilege('authenticated',
  'atum.issue_app_launch_code(uuid,uuid,text,integer,text,text,text)', 'EXECUTE'),
  'browser callers cannot mint codes');
select ok(not has_function_privilege('authenticated',
  'atum.redeem_app_launch_code(uuid,text,uuid,text)', 'EXECUTE'),
  'browser callers cannot redeem codes');

-- Dark start.
select is((select count(*)::integer from atum.app_launch_signing_keys), 0, 'no launch key after migration');
select is((select count(*)::integer from atum.app_launch_endpoints), 0, 'no launch declaration after migration');
select is((select count(*)::integer from atum.app_launch_codes), 0, 'no launch code after migration');
select is((select count(*)::integer from atum.apps where launch_policy <> 'disabled'), 0,
  'every app starts with launch disabled');

-- ---------------------------------------------------------------------------
-- Fixtures: two members, one active app with an approved version.
-- ---------------------------------------------------------------------------
insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('76000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'launch-linked@example.test', '', now(), '{}', '{}', now(), now()),
  ('76000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'launch-unlinked@example.test', '', now(), '{}', '{}', now(), now()),
  ('76000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'launch-nomember@example.test', '', now(), '{}', '{}', now(), now());
select atum.ensure_account_membership(
  '76000000-0000-4000-8000-000000000001', decode(repeat('71', 32), 'hex'), null, 1
);
select atum.ensure_account_membership(
  '76000000-0000-4000-8000-000000000002', decode(repeat('72', 32), 'hex'), null, 1
);

insert into atum.apps (id, slug, display_name, verification_tier)
values ('76000000-0000-4000-8000-000000000010', 'launch-probe', 'Launch Probe', 'verified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values
  ('76000000-0000-4000-8000-000000000011', '76000000-0000-4000-8000-000000000010',
   '1.0.0', 'remote', 'https://probe.example', 0,
   repeat('a', 64), repeat('b', 64), 'approved', 'passed', repeat('c', 64)),
  ('76000000-0000-4000-8000-000000000012', '76000000-0000-4000-8000-000000000010',
   '1.1.0', 'remote', 'https://probe.example', 0,
   repeat('a', 64), repeat('d', 64), 'draft', 'untested', null);
update atum.apps
set active_version_id = '76000000-0000-4000-8000-000000000011', status = 'active'
where id = '76000000-0000-4000-8000-000000000010';
-- Moon (seeded by 0012) gets an approved active version and a draft one.
insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values
  ('76000000-0000-4000-8000-000000000013', '00000000-0000-4000-8000-000000000002',
   '9.0.0-launch', 'remote', 'https://moon.example', 0,
   repeat('a', 64), repeat('e', 64), 'approved', 'passed', repeat('c', 64)),
  ('76000000-0000-4000-8000-000000000014', '00000000-0000-4000-8000-000000000002',
   '9.1.0-launch', 'remote', 'https://moon.example', 0,
   repeat('a', 64), repeat('f', 64), 'draft', 'untested', null);
update atum.apps
set active_version_id = '76000000-0000-4000-8000-000000000013', status = 'active'
where id = '00000000-0000-4000-8000-000000000002';

-- Scope vocabulary.
select lives_ok(
  $$insert into atum.app_service_credentials (id, app_id, direction, secret_hash, scopes)
    values ('76000000-0000-4000-8000-000000000021',
      '76000000-0000-4000-8000-000000000010', 'app_to_platform', repeat('e', 64),
      array['launch.redeem'])$$,
  'launch.redeem is accepted inbound'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values ('76000000-0000-4000-8000-000000000010', 'platform_to_app', repeat('f', 64),
      array['launch.redeem'])$$,
  '22023', 'invalid_app_credential_scopes',
  'launch.redeem cannot cross into outbound authority'
);

-- ---------------------------------------------------------------------------
-- Declaration: version-bound, immutable except `enabled`.
-- ---------------------------------------------------------------------------
select throws_ok(
  $$select atum.register_app_launch_endpoint(
      '00000000-0000-4000-8000-000000000002', '76000000-0000-4000-8000-000000000013',
      '/atum/%2e%2e/launch', array['readings'],
      atum.app_launch_declaration_digest('00000000-0000-4000-8000-000000000002',
        '76000000-0000-4000-8000-000000000013', '/atum/%2e%2e/launch', array['readings']))$$,
  '23514', null, 'a percent-escaped launch path is rejected by the grammar'
);
select throws_ok(
  $$select atum.register_app_launch_endpoint(
      '00000000-0000-4000-8000-000000000002', '76000000-0000-4000-8000-000000000013',
      '/atum/launch', array['readings', 'readings'],
      atum.app_launch_declaration_digest('00000000-0000-4000-8000-000000000002',
        '76000000-0000-4000-8000-000000000013', '/atum/launch', array['readings', 'readings']))$$,
  '23514', null, 'duplicate session route ids are rejected'
);
select throws_ok(
  $$select atum.register_app_launch_endpoint(
      '00000000-0000-4000-8000-000000000002', '76000000-0000-4000-8000-000000000013',
      '/atum/launch', array['readings', 'chat'], repeat('1', 64))$$,
  '22023', 'app_launch_declaration_digest_mismatch', 'a digest that does not match the canonical declaration is refused'
);
select set_config('test.launch_endpoint', atum.register_app_launch_endpoint(
  '00000000-0000-4000-8000-000000000002', '76000000-0000-4000-8000-000000000013',
  '/atum/launch', array['readings', 'chat'],
  atum.app_launch_declaration_digest('00000000-0000-4000-8000-000000000002',
    '76000000-0000-4000-8000-000000000013', '/atum/launch', array['readings', 'chat'])
)::text, true);
select is((select enabled from atum.app_launch_endpoints where id = current_setting('test.launch_endpoint')::uuid),
  false, 'a registered declaration starts disabled');
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002'), null::jsonb,
  'a disabled declaration is invisible to the manifest');
select throws_ok(
  format($$update atum.app_launch_endpoints set path = '/other' where id = %L$$,
    current_setting('test.launch_endpoint')),
  '22023', 'app_launch_endpoint_declaration_is_immutable', 'the declaration path is immutable'
);
select lives_ok(
  $$select atum.register_app_launch_endpoint(
      '00000000-0000-4000-8000-000000000002', '76000000-0000-4000-8000-000000000014',
      '/atum/launch', array['readings'],
      atum.app_launch_declaration_digest('00000000-0000-4000-8000-000000000002',
        '76000000-0000-4000-8000-000000000014', '/atum/launch', array['readings']))$$,
  'a declaration may be registered for a draft version while disabled'
);
select throws_ok(
  $$update atum.app_launch_endpoints set enabled = true
    where app_version_id = '76000000-0000-4000-8000-000000000014'$$,
  '22023', 'app_launch_endpoint_requires_active_approved_version',
  'enabling a declaration for a non-active version fails'
);
select lives_ok(
  format($$select atum.set_app_launch_endpoint_enabled(%L, true)$$, current_setting('test.launch_endpoint')),
  'the declaration for the active approved version can be enabled'
);
select is(atum.app_launch_declaration('00000000-0000-4000-8000-000000000002') ->> 'path', '/atum/launch',
  'the manifest reads the enabled declaration path');
select is((atum.app_launch_declaration('00000000-0000-4000-8000-000000000002') -> 'session_route_ids')::text,
  '["readings", "chat"]', 'the manifest reads the session route ids');

-- ---------------------------------------------------------------------------
-- Issuance gates.
-- ---------------------------------------------------------------------------
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'readings', 1, repeat('a', 64), 'https://atum.example', 'https://probe.example')$$,
  '55000', 'app_launch_app_unavailable', 'launch disabled by policy mints nothing'
);
select lives_ok(
  $$select atum.configure_app_launch_policy('00000000-0000-4000-8000-000000000002', 'linked_only')$$,
  'policy can be set to linked_only'
);
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'readings', 1, repeat('a', 64), 'https://atum.example', 'https://probe.example')$$,
  '55000', 'app_launch_signing_key_unavailable', 'issuance fails closed without an active launch key'
);

-- A key already in the lifecycle ring can never enter the launch ring.
select set_config('test.lifecycle_pub',
  rtrim(translate(replace(encode(decode(repeat('ef', 32), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select ok(atum.register_app_lifecycle_signing_key('lifecycle-collide', current_setting('test.lifecycle_pub')),
  'a lifecycle key is registered for the collision check');
select throws_ok(
  format($$select atum.register_app_launch_signing_key('launch-collide', %L)$$, current_setting('test.lifecycle_pub')),
  '23505', 'app_launch_key_collides_with_lifecycle_ring',
  'lifecycle key material is refused by the launch ring'
);

-- Register a launch key (32 bytes of 0xab; base64url without padding).
select set_config('test.launch_pub',
  rtrim(translate(replace(encode(decode(repeat('ab', 32), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select ok(atum.register_app_launch_signing_key('launch-test-key', current_setting('test.launch_pub')),
  'a launch key can be registered');
select is((select count(*)::integer from atum.get_app_launch_verification_keys()), 1,
  'one verification key is visible');

select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000002',
      'readings', 1, repeat('a', 64), 'https://atum.example', 'https://probe.example')$$,
  '42501', 'account_membership_inactive', 'an inactive member cannot mint a code'
);
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
      'readings', 1, repeat('a', 64), 'https://atum.example', 'https://probe.example')$$,
  '42501', 'app_launch_not_linked', 'a never-linked member gets not_linked'
);
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'pricing', 1, repeat('a', 64), 'https://atum.example', 'https://probe.example')$$,
  '22023', 'app_launch_route_unknown', 'a route outside the declaration is refused'
);
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'readings', 1, repeat('a', 64), 'https://Atum.example', 'https://probe.example')$$,
  '22023', 'app_launch_invalid_request', 'a non-canonical issuer origin is refused'
);

-- Not Moon: a probe app still mints nothing. Since 0081 a policy needs
-- eligibility first, and the probe app is deliberately outside that set.
select throws_ok(
  $$select atum.configure_app_launch_policy('76000000-0000-4000-8000-000000000010', 'linked_only')$$,
  '55000', 'app_launch_app_ineligible', 'an ineligible probe app cannot carry a policy');
select lives_ok(
  $$select atum.set_app_launch_endpoint_enabled(atum.register_app_launch_endpoint(
      '76000000-0000-4000-8000-000000000010', '76000000-0000-4000-8000-000000000011',
      '/atum/launch', array['readings'],
      atum.app_launch_declaration_digest('76000000-0000-4000-8000-000000000010',
        '76000000-0000-4000-8000-000000000011', '/atum/launch', array['readings'])), true)$$,
  'the probe app can carry an enabled declaration');
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '76000000-0000-4000-8000-000000000010',
      'readings', 1, repeat('a', 64), 'https://atum.example', 'https://probe.example')$$,
  '55000', 'app_launch_app_unavailable', 'an app outside the eligibility set never mints a code'
);
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000003',
      'readings', 1, repeat('a', 64), 'https://atum.example', 'https://andy.example')$$,
  '55000', 'app_launch_app_unavailable', 'Andy is refused inside the RPC regardless of shell gating'
);
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'readings', 1, repeat('a', 64), 'https://atum.example:443', 'https://moon.example')$$,
  '22023', 'app_launch_invalid_request', 'the default port spelled out is not a canonical origin'
);
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'readings', 1, repeat('a', 64), 'https://atum.example:65536', 'https://moon.example')$$,
  '22023', 'app_launch_invalid_request', 'a port above 65535 is not a canonical origin'
);
select throws_ok(
  format($$select atum.register_app_lifecycle_signing_key('lifecycle-from-launch', %L)$$, current_setting('test.launch_pub')),
  '23505', 'app_lifecycle_key_collides_with_launch_ring', 'launch key material is refused by the lifecycle ring'
);

-- Seed a settled link for member one.
insert into atum.app_subjects (id, app_id, user_id, subject_token)
values ('76000000-0000-4000-8000-000000000031', '00000000-0000-4000-8000-000000000002',
  '76000000-0000-4000-8000-000000000001', 'ps_' || repeat('A', 43));
insert into atum.app_installations (id, app_id, user_id, subject_id, link_epoch)
values ('76000000-0000-4000-8000-000000000032', '00000000-0000-4000-8000-000000000002',
  '76000000-0000-4000-8000-000000000001', '76000000-0000-4000-8000-000000000031', 3);
insert into atum.app_account_links (
  id, app_id, installation_id, subject_id, established_app_version_id,
  external_account_ref, link_origin, authority_state, linked_at
) values (
  '76000000-0000-4000-8000-000000000033', '00000000-0000-4000-8000-000000000002',
  '76000000-0000-4000-8000-000000000032', '76000000-0000-4000-8000-000000000031',
  '76000000-0000-4000-8000-000000000013', repeat('B', 43), 'explicit', 'active', now()
);
select is(atum_private.app_link_state('76000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002') ->> 'state', 'linked', 'the fixture member is linked');

-- ---------------------------------------------------------------------------
-- Issue, sign, redeem.
-- ---------------------------------------------------------------------------
select set_config('test.launch_one', atum.issue_app_launch_code(
  '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'readings', 7, repeat('a', 64), 'https://atum.example', 'https://probe.example'
)::text, true);
select is(current_setting('test.launch_one')::jsonb ->> 'path', '/atum/launch',
  'issuance returns the declared launch path');
select ok((current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid is not null,
  'issuance returns a launch id');
select is((select state from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'prepared',
  'a new code is prepared, not signed');
select is((select code_hash from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), repeat('a', 64),
  'only the code hash is stored');
select is((select payload_utf8::jsonb ->> 'profile' from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'atum.app-launch/1',
  'the prepared payload carries the launch profile');
select is((select payload_utf8::jsonb -> 'subject' ->> 'link_state' from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'linked',
  'the prepared payload carries a linked subject');
select is((select (payload_utf8::jsonb -> 'subject' ->> 'link_epoch')::integer from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 3,
  'the prepared payload carries the current link epoch');
select is((select payload_utf8::jsonb -> 'launch' ->> 'route_id' from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'readings',
  'the prepared payload binds the route id');
select is((select payload_utf8::jsonb ->> 'key_id' from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'launch-test-key',
  'the prepared payload names the active launch key');
select ok((select payload_utf8 !~ 'email|user_id|display_name' from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid),
  'the prepared payload carries no global identity');
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'readings', 7, repeat('a', 64), 'https://atum.example', 'https://probe.example')$$,
  '23505', null, 'a code hash is unique across live codes'
);

-- Redemption before signing is a pending signal, not consumption.
select throws_ok(
  $$select atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000002', repeat('a', 64),
      '76000000-0000-4000-8000-000000000041', repeat('1', 64))$$,
  '55000', 'app_launch_signature_pending', 'redeeming a prepared code reports a pending signature'
);
select is((select state from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'prepared',
  'a pending redemption consumes nothing');

-- The signer lane (security-definer entry points; EXECUTE grants are asserted above).
select ok(atum.assert_app_launch_signing_key('launch-test-key', current_setting('test.launch_pub')),
  'the signer asserts its registered key');
select throws_ok(
  $$select atum.assert_app_launch_signing_key('launch-test-key', repeat('B', 43))$$,
  '22023', 'unknown_app_launch_signing_key', 'the signer refuses a mismatched key'
);
select set_config('test.prepared', atum.prepare_next_app_launch_envelope('launch-test-key')::text, true);
select is((current_setting('test.prepared')::jsonb ->> 'launch_id')::uuid,
  (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid,
  'the signer receives the prepared row');
select is(current_setting('test.prepared')::jsonb ->> 'payload_utf8',
  (select payload_utf8 from atum.app_launch_codes
    where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid),
  'the signer receives the exact stored bytes');
select set_config('test.sig',
  rtrim(translate(replace(encode(decode(repeat('ab', 64), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select throws_ok(
  format($$select atum.store_app_launch_signature(%L, 'launch-test-key', 'tampered', %L)$$,
    current_setting('test.prepared')::jsonb ->> 'launch_id', current_setting('test.sig')),
  '22023', 'app_launch_payload_mismatch', 'a signature over different bytes is refused'
);
select throws_ok(
  format($$select atum.store_app_launch_signature(%L, 'launch-test-key', %L, 'short')$$,
    current_setting('test.prepared')::jsonb ->> 'launch_id', current_setting('test.prepared')::jsonb ->> 'payload_utf8'),
  '22023', 'invalid_app_launch_signature', 'a malformed signature is refused'
);
select ok(atum.store_app_launch_signature(
  (current_setting('test.prepared')::jsonb ->> 'launch_id')::uuid, 'launch-test-key',
  current_setting('test.prepared')::jsonb ->> 'payload_utf8', current_setting('test.sig')),
  'the signer stores a detached signature');
select is(atum.prepare_next_app_launch_envelope('launch-test-key'), null::jsonb,
  'nothing else is waiting for the signer');

select is((select state from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'signed',
  'the code is signed');
select is((select count(*)::integer from atum.app_launch_events
  where launch_id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid and kind = 'signed'), 1,
  'signing records one content-free event');

-- Redemption.
select is(atum.redeem_app_launch_code('55555555-5555-4555-8555-555555555555', repeat('a', 64),
      '76000000-0000-4000-8000-000000000041', repeat('1', 64)) ->> 'outcome', 'invalid', 'another app cannot redeem the code');
select is(atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000002', repeat('9', 64),
      '76000000-0000-4000-8000-000000000041', repeat('1', 64)) ->> 'outcome', 'invalid', 'an unknown code is invalid and indistinguishable');
select set_config('test.redeemed', atum.redeem_app_launch_code(
  '00000000-0000-4000-8000-000000000002', repeat('a', 64),
  '76000000-0000-4000-8000-000000000041', repeat('1', 64)
)::text, true);
select is((current_setting('test.redeemed')::jsonb ->> 'replay')::boolean, false, 'first redemption is not a replay');
select is(current_setting('test.redeemed')::jsonb -> 'wire' ->> 'profile', 'atum.app-launch/1',
  'redemption returns the launch wire profile');
select is(current_setting('test.redeemed')::jsonb -> 'wire' ->> 'key_id', 'launch-test-key',
  'the wire names the signing key');
select is(current_setting('test.redeemed')::jsonb -> 'wire' ->> 'signature', current_setting('test.sig'),
  'the wire carries the stored signature');
select is(
  convert_from(decode(translate(current_setting('test.redeemed')::jsonb -> 'wire' ->> 'payload_base64url', '-_', '+/')
    || repeat('=', (4 - length(current_setting('test.redeemed')::jsonb -> 'wire' ->> 'payload_base64url') % 4) % 4), 'base64'), 'UTF8'),
  current_setting('test.prepared')::jsonb ->> 'payload_utf8',
  'the wire payload decodes to the exact signed bytes'
);
select is((select state from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), 'redeemed',
  'the code is redeemed');
select is((select code_hash from atum.app_launch_codes
  where id = (current_setting('test.launch_one')::jsonb ->> 'launch_id')::uuid), null::text,
  'the code hash is destroyed on redemption');
select is(atum.redeem_app_launch_code(
  '00000000-0000-4000-8000-000000000002', repeat('a', 64),
  '76000000-0000-4000-8000-000000000041', repeat('1', 64)
) ->> 'replay', 'true', 'the same idempotency tuple replays');
select is(atum.redeem_app_launch_code(
  '00000000-0000-4000-8000-000000000002', repeat('a', 64),
  '76000000-0000-4000-8000-000000000041', repeat('1', 64)
) -> 'wire', current_setting('test.redeemed')::jsonb -> 'wire', 'a replay returns the identical wire');
select is(atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000002', repeat('a', 64),
      '76000000-0000-4000-8000-000000000041', repeat('2', 64)) ->> 'outcome', 'invalid', 'the same idempotency key with a different digest is invalid');
select is(atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000002', repeat('a', 64),
      '76000000-0000-4000-8000-000000000042', repeat('1', 64)) ->> 'outcome', 'invalid', 'a different idempotency key after redemption is invalid');
select is((select count(*)::integer from atum.app_launch_redemptions), 1, 'one frozen redemption exists');

-- ---------------------------------------------------------------------------
-- Expiry, quarantine, invalidation, aggregates.
-- ---------------------------------------------------------------------------
select set_config('test.launch_two', atum.issue_app_launch_code(
  '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'chat', 8, repeat('b', 64), 'https://atum.example', 'https://probe.example'
)::text, true);
-- Server-owned pending state for the retry budget: only an unexpired
-- prepared row for the same app counts.
select is(atum.app_launch_code_pending('00000000-0000-4000-8000-000000000002', repeat('b', 64)), true,
  'a prepared, unexpired code is pending for its app');
select is(atum.app_launch_code_pending('55555555-5555-4555-8555-555555555555', repeat('b', 64)), false,
  'a prepared code is not pending for another app');
select is(atum.app_launch_code_pending('00000000-0000-4000-8000-000000000002', repeat('a', 64)), false,
  'a redeemed code is not pending');
select is(atum.app_launch_code_pending('00000000-0000-4000-8000-000000000002', repeat('9', 64)), false,
  'an unknown code is not pending');
select ok(not has_function_privilege('authenticated', 'atum.app_launch_code_pending(uuid, text)', 'EXECUTE'),
  'the pending probe is not exposed to authenticated');
update atum.app_launch_codes
set issued_at = clock_timestamp() - interval '90 seconds',
    expires_at = clock_timestamp() - interval '31 seconds'
where id = (current_setting('test.launch_two')::jsonb ->> 'launch_id')::uuid;
select is(atum.app_launch_code_pending('00000000-0000-4000-8000-000000000002', repeat('b', 64)), false,
  'an expired code is not pending even before it is observed');
select is(atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000002', repeat('b', 64),
      '76000000-0000-4000-8000-000000000043', repeat('1', 64)) ->> 'outcome', 'invalid', 'an expired code is observed synchronously and invalid');
select is((select state from atum.app_launch_codes
  where id = (current_setting('test.launch_two')::jsonb ->> 'launch_id')::uuid), 'expired',
  'the expired code is terminal');
select is((select code_hash from atum.app_launch_codes
  where id = (current_setting('test.launch_two')::jsonb ->> 'launch_id')::uuid), null::text,
  'expiry destroys the code hash');

select set_config('test.launch_three', atum.issue_app_launch_code(
  '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'chat', 9, repeat('c', 64), 'https://atum.example', 'https://probe.example'
)::text, true);
select ok(atum.quarantine_app_launch_envelope(
  (current_setting('test.launch_three')::jsonb ->> 'launch_id')::uuid, 'launch-test-key'),
  'the signer can quarantine a row it cannot sign');
select is((select invalidation_reason from atum.app_launch_codes
  where id = (current_setting('test.launch_three')::jsonb ->> 'launch_id')::uuid), 'malformed_payload',
  'quarantine records its reason');
select is(atum.redeem_app_launch_code('00000000-0000-4000-8000-000000000002', repeat('c', 64),
      '76000000-0000-4000-8000-000000000044', repeat('1', 64)) ->> 'outcome', 'invalid', 'a quarantined code is invalid');

select set_config('test.launch_four', atum.issue_app_launch_code(
  '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'chat', 10, repeat('d', 64), 'https://atum.example', 'https://probe.example'
)::text, true);
select is(atum.invalidate_outstanding_app_launch_codes('00000000-0000-4000-8000-000000000002', 'suspected_compromise'), 1,
  'emergency invalidation terminalises every outstanding code');
select is((select state from atum.app_launch_codes
  where id = (current_setting('test.launch_four')::jsonb ->> 'launch_id')::uuid), 'invalidated',
  'the outstanding code is invalidated');
select is((select count(*)::integer from atum.app_launch_events where kind in ('quarantined', 'invalidated')), 2,
  'quarantine and emergency invalidation each record their own event kind');
select is(atum.expire_app_launch_codes(100), 0, 'the sweeper finds nothing live to expire');
select ok((atum.app_launch_operational_aggregates() ->> 'signing_keys')::integer = 1,
  'aggregates report the active key count');
select ok(not exists (
  select 1 from atum.app_launch_events
  where launch_id is not null and exists (
    select 1 from atum.app_launch_codes code where code.id = app_launch_events.launch_id
      and app_launch_events.kind not in ('issued','signed','quarantined','redeemed','replayed','expired','invalidated')
  )), 'events use only the closed kind vocabulary');

-- Rotation: a second key becomes the signer; the first verifies during overlap.
select set_config('test.launch_pub2',
  rtrim(translate(replace(encode(decode(repeat('cd', 32), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select ok(atum.register_app_launch_signing_key('launch-test-key-2', current_setting('test.launch_pub2'), 600),
  'a successor key can be registered');
select is((select state from atum.app_launch_signing_keys where key_id = 'launch-test-key'), 'verify_only',
  'the predecessor moves to verify_only');
select is((select count(*)::integer from atum.get_app_launch_verification_keys()), 2,
  'both keys verify during overlap');
-- A restarted predecessor still asserts its own key during the overlap.
select ok(atum.assert_app_launch_signing_key('launch-test-key', current_setting('test.launch_pub')),
  'a verify_only predecessor inside its overlap can still assert its key at startup');
select throws_ok(
  format($$select atum.assert_app_launch_signing_key('launch-test-key', %L)$$, current_setting('test.launch_pub2')),
  '22023', 'unknown_app_launch_signing_key', 'assertion during overlap still requires the exact public key'
);
-- Issue under K2 (now current) so the next rotation leaves a K2-bound row
-- for the K2 worker to drain.
select set_config('test.launch_pre', atum.issue_app_launch_code(
  '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'readings', 12, repeat('f', 64), 'https://atum.example', 'https://moon.example'
)::text, true);
select is((select signing_key_id from atum.app_launch_codes
  where id = (current_setting('test.launch_pre')::jsonb ->> 'launch_id')::uuid), 'launch-test-key-2',
  'before rotation the current key binds new codes');
select set_config('test.launch_five', atum.issue_app_launch_code(
  '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'chat', 11, repeat('e', 64), 'https://atum.example', 'https://probe.example'
)::text, true);
select is((select signing_key_id from atum.app_launch_codes
  where id = (current_setting('test.launch_five')::jsonb ->> 'launch_id')::uuid), 'launch-test-key-2',
  'new codes bind the successor key');
-- Rotate again: K3 becomes the signer, K2 the predecessor holding a row it
-- issued while current. The K2 worker keeps draining that row.
select set_config('test.launch_pub3',
  rtrim(translate(replace(encode(decode(repeat('12', 32), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select ok(atum.register_app_launch_signing_key('launch-test-key-3', current_setting('test.launch_pub3'), 600),
  'a third key rotates K2 into verify_only');
-- `issued_at` is truncated to milliseconds and ties break on a random id, so
-- which of the two K2-bound rows comes first is not determined. What must
-- hold is that the predecessor drains a row it signed, never another key's.
select is(
  (select signing_key_id from atum.app_launch_codes
   where id = (atum.prepare_next_app_launch_envelope('launch-test-key-2') ->> 'launch_id')::uuid),
  'launch-test-key-2',
  'the predecessor worker still fetches its own prepared rows during overlap');
update atum.app_launch_signing_keys set verify_until = clock_timestamp() - interval '1 second'
where key_id = 'launch-test-key';
select throws_ok(
  $$select atum.prepare_next_app_launch_envelope('launch-test-key')$$,
  '22023', 'unknown_app_launch_signing_key', 'a key whose overlap has ended cannot fetch work even before the sweeper retires it'
);
select throws_ok(
  format($$select atum.assert_app_launch_signing_key('launch-test-key', %L)$$, current_setting('test.launch_pub')),
  '22023', 'unknown_app_launch_signing_key', 'a key whose overlap has ended cannot start a worker'
);
select is(atum.expire_app_launch_codes(10), 0, 'the sweeper runs after overlap');
select is((select state from atum.app_launch_signing_keys where key_id = 'launch-test-key'), 'retired',
  'the predecessor is retired once overlap ends');
select is((select count(*)::integer from atum.get_app_launch_verification_keys()), 2,
  'a retired key no longer verifies while the overlapping predecessor still does');

-- Full table privilege matrix: no role touches a launch table directly.
select ok(not exists (
  select 1
  from (values ('anon'), ('authenticated'), ('service_role'),
               ('atum_lifecycle_signing_authority'), ('atum_launch_signing_authority')) roles(role_name),
       (values ('atum.app_launch_signing_keys'), ('atum.app_launch_endpoints'), ('atum.app_launch_codes'),
               ('atum.app_launch_redemptions'), ('atum.app_launch_events')) tables(table_name),
       (values ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE')) privileges(privilege)
  where has_table_privilege(roles.role_name, tables.table_name, privileges.privilege)
), 'no role has any direct privilege on any launch table');

-- Unlink after link-state evaluation cannot be simulated across sessions in
-- pgTAP; the RPC re-asserts the active link row under the identity lock. Prove
-- the re-assertion by unlinking and issuing again.
update atum.app_account_links set authority_state = 'unlinked', unlinked_at = now()
where id = '76000000-0000-4000-8000-000000000033';
select throws_ok(
  $$select atum.issue_app_launch_code(
      '76000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
      'readings', 13, repeat('9', 64), 'https://atum.example', 'https://moon.example')$$,
  '42501', 'app_launch_unlinked', 'an unlinked member is refused'
);

select * from finish();
rollback;
