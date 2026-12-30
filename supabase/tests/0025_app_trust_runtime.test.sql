begin;

create extension if not exists pgtap with schema extensions;
select plan(84);

select ok(to_regclass('atum.app_versions') is not null, 'versioned app registry exists');
select ok(to_regclass('atum.app_trust_events') is not null, 'append-only trust ledger exists');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_versions'::regclass), 'app versions have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_trust_events'::regclass), 'trust events have RLS enabled');
select ok(has_table_privilege('service_role', 'atum.app_versions', 'SELECT'), 'runtime can read versions');
select ok(has_table_privilege('service_role', 'atum.app_versions', 'INSERT'), 'runtime can register draft versions');
select ok(has_table_privilege('service_role', 'atum.app_versions', 'UPDATE'), 'runtime can advance version lifecycle');
select ok(not has_table_privilege('service_role', 'atum.app_versions', 'DELETE'), 'runtime cannot delete version history');
select ok(not has_table_privilege('service_role', 'atum.app_versions', 'TRUNCATE'), 'runtime cannot truncate version history');
select ok(has_table_privilege('service_role', 'atum.app_trust_events', 'SELECT'), 'runtime can read trust evidence');
select ok(not has_table_privilege('service_role', 'atum.app_trust_events', 'INSERT'), 'runtime cannot forge trust evidence');
select ok(not has_table_privilege('service_role', 'atum.app_trust_events', 'UPDATE'), 'runtime cannot rewrite trust evidence');
select ok(not has_table_privilege('service_role', 'atum.app_trust_events', 'DELETE'), 'runtime cannot delete trust evidence');
select ok(not has_table_privilege('service_role', 'atum.app_service_credentials', 'DELETE'), 'credential rotation uses revocation, not deletion');
select ok(not has_table_privilege('service_role', 'atum.app_service_credentials', 'TRUNCATE'), 'runtime cannot truncate credentials');
select ok(not has_table_privilege('anon', 'atum.app_versions', 'SELECT'), 'anonymous clients cannot read versions');
select ok(not has_table_privilege('authenticated', 'atum.app_trust_events', 'SELECT'), 'users cannot read trust internals');
select ok(has_function_privilege('service_role', 'atum.authenticate_app_credential(text,text)', 'EXECUTE'), 'runtime can authenticate a machine principal');
select ok(has_function_privilege('service_role', 'atum.resolve_app_runtime(text,text,text)', 'EXECUTE'), 'runtime can resolve an approved app runtime');
select ok(not has_function_privilege('anon', 'atum.authenticate_app_credential(text,text)', 'EXECUTE'), 'anonymous clients cannot authenticate app credentials directly');
select ok(not has_function_privilege('authenticated', 'atum.resolve_app_runtime(text,text,text)', 'EXECUTE'), 'users cannot resolve app runtime credentials');
select ok(not has_function_privilege('service_role', 'atum.guard_app_version()', 'EXECUTE'), 'runtime cannot invoke version guard internals');

select is((select count(*)::integer from atum.app_versions), 0, 'migration fabricates no app versions');
select is(
  (select count(*)::integer from atum.apps where status = 'active' and active_version_id is null),
  5,
  'existing active apps remain on the explicit unversioned compatibility bridge'
);
select is(
  (select disabled_reason from atum.apps where slug = 'legacy'),
  'phase0_registry_state',
  'existing disabled registry rows receive an honest lifecycle reason'
);
select throws_ok(
  $$update atum.apps set status = 'active' where slug = 'legacy'$$,
  '22023',
  'active_app_requires_version',
  'the compatibility bridge cannot be re-entered after disablement'
);

select throws_ok(
  $$insert into atum.apps (slug, display_name, verification_tier, status)
    values ('r1-invalid-active', 'Invalid active app', 'unverified', 'active')$$,
  '22023',
  'new_app_must_start_disabled',
  'new apps cannot enter the compatibility bridge'
);

insert into atum.apps (id, slug, display_name, verification_tier)
values (
  '25000000-0000-4000-8000-000000000001',
  'r1-probe',
  'R1 Probe',
  'unverified'
);
select is(
  (select status from atum.apps where slug = 'r1-probe'),
  'disabled',
  'new apps default to the safe disabled lifecycle state'
);
select ok(
  (select disabled_at is not null from atum.apps where slug = 'r1-probe'),
  'disabled app registration receives a server timestamp'
);

select throws_ok(
  $$insert into atum.app_versions (
      app_id, version, runtime_kind, runtime_base_url, config_digest
    ) values (
      '25000000-0000-4000-8000-000000000001', 'bad-http', 'remote',
      'http://evil.example', repeat('1', 64)
    )$$,
  '23514', null, 'public HTTP runtimes are rejected'
);
select throws_ok(
  $$insert into atum.app_versions (
      app_id, version, runtime_kind, runtime_base_url, config_digest
    ) values (
      '25000000-0000-4000-8000-000000000001', 'bad-userinfo', 'remote',
      'https://user:pass@app.example', repeat('1', 64)
    )$$,
  '23514', null, 'runtime URLs cannot embed credentials'
);
select throws_ok(
  $$insert into atum.app_versions (
      app_id, version, runtime_kind, runtime_base_url, config_digest
    ) values (
      '25000000-0000-4000-8000-000000000001', 'bad-query', 'remote',
      'https://app.example?target=other', repeat('1', 64)
    )$$,
  '23514', null, 'runtime base URLs cannot contain query state'
);
select throws_ok(
  $$insert into atum.app_versions (
      app_id, version, runtime_kind, runtime_base_url, config_digest
    ) values (
      '25000000-0000-4000-8000-000000000001', 'bad-private', 'remote',
      'https://169.254.169.254', repeat('1', 64)
    )$$,
  '23514', null, 'obvious private and link-local literals are rejected'
);
select lives_ok(
  $$insert into atum.app_versions (
      app_id, version, runtime_kind, runtime_base_url, config_digest
    ) values (
      '25000000-0000-4000-8000-000000000001', 'dev-loopback', 'remote',
      'http://127.0.0.1:4312/atum', repeat('2', 64)
    )$$,
  'explicit loopback HTTP remains available for local conformance'
);

insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url,
  protocol_version, manifest_digest, config_digest
) values (
  '25000000-0000-4000-8000-000000000011',
  '25000000-0000-4000-8000-000000000001',
  '1.0.0',
  'remote',
  'https://app.example/atum',
  1,
  repeat('3', 64),
  repeat('4', 64)
);
select is(
  (select event_type from atum.app_trust_events where app_version_id = '25000000-0000-4000-8000-000000000011'),
  'version_registered',
  'version registration is audited'
);
select throws_ok(
  $$update atum.app_versions set version = '1.0.1'
    where id = '25000000-0000-4000-8000-000000000011'$$,
  '22023', 'app_version_identity_is_immutable', 'draft version labels are durable identity'
);
select throws_ok(
  $$update atum.app_versions set app_id = '00000000-0000-4000-8000-000000000002'
    where id = '25000000-0000-4000-8000-000000000011'$$,
  '22023', 'app_version_identity_is_immutable', 'a version cannot move between apps'
);

insert into atum.app_service_credentials (
  id, app_id, direction, secret_hash, scopes
) values (
  '25000000-0000-4000-8000-000000000021',
  '25000000-0000-4000-8000-000000000001',
  'app_to_platform',
  repeat('a', 64),
  array['messages.write']
);
select is(
  (select count(*)::integer from atum.authenticate_app_credential(repeat('a', 64), 'messages.write')),
  0,
  'credential authentication fails closed without an active conformant version'
);
select throws_ok(
  $$update atum.apps
    set active_version_id = '25000000-0000-4000-8000-000000000011'
    where id = '25000000-0000-4000-8000-000000000001'$$,
  '22023', 'invalid_active_app_version', 'draft versions cannot be activated'
);

update atum.app_versions
set conformance_status = 'passed', conformance_evidence_digest = repeat('5', 64)
where id = '25000000-0000-4000-8000-000000000011';
select ok(
  (select conformance_checked_at is not null from atum.app_versions where id = '25000000-0000-4000-8000-000000000011'),
  'conformance evaluation receives a server timestamp'
);
select throws_ok(
  $$update atum.app_versions
    set conformance_status = 'failed'
    where id = '25000000-0000-4000-8000-000000000011'$$,
  '22023', 'new_conformance_evidence_required', 'a changed conformance result requires new evidence'
);
select throws_ok(
  $$update atum.app_versions
    set conformance_status = 'failed', conformance_evidence_digest = null
    where id = '25000000-0000-4000-8000-000000000011'$$,
  '22023', 'conformance_evidence_required', 'a conformance result cannot omit evidence'
);
select throws_ok(
  $$update atum.apps
    set active_version_id = '25000000-0000-4000-8000-000000000011'
    where id = '25000000-0000-4000-8000-000000000001'$$,
  '22023', 'invalid_active_app_version', 'conformant but unapproved versions cannot be activated'
);

update atum.app_versions
set status = 'approved'
where id = '25000000-0000-4000-8000-000000000011';
update atum.apps
set active_version_id = '25000000-0000-4000-8000-000000000011', status = 'active'
where id = '25000000-0000-4000-8000-000000000001';
select is(
  (select active_version_id from atum.apps where id = '25000000-0000-4000-8000-000000000001'),
  '25000000-0000-4000-8000-000000000011'::uuid,
  'only an approved conformant same-app version can become active'
);
select is(
  (select app_slug from atum.authenticate_app_credential(repeat('a', 64), 'messages.write')),
  'r1-probe',
  'inbound machine principal is derived from the authenticated credential'
);
select is(
  (select app_version from atum.authenticate_app_credential(repeat('a', 64), 'messages.write')),
  '1.0.0',
  'inbound principal is pinned to the selected version'
);
select is(
  (select count(*)::integer from atum.authenticate_app_credential(repeat('a', 64), 'memory.write')),
  0,
  'credential scopes are enforced by the authenticator'
);

select throws_ok(
  $$update atum.app_versions set config_digest = repeat('6', 64)
    where id = '25000000-0000-4000-8000-000000000011'$$,
  '22023', 'approved_app_version_is_immutable', 'approved version configuration is immutable'
);
select throws_ok(
  $$update atum.app_versions set status = 'draft'
    where id = '25000000-0000-4000-8000-000000000011'$$,
  '22023', 'invalid_app_version_status_transition', 'approved versions cannot return to draft'
);
select throws_ok(
  $$update atum.app_versions set status = 'retired'
    where id = '25000000-0000-4000-8000-000000000011'$$,
  '22023', 'active_app_version_cannot_be_retired', 'the selected version cannot be retired'
);

select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '25000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('b', 64),
      array['memory.promote']
    )$$,
  '22023', 'invalid_app_credential_scopes', 'stale inbound scope names are rejected'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '25000000-0000-4000-8000-000000000001', 'platform_to_app', repeat('b', 64),
      array['artifacts.read']
    )$$,
  '22023', 'invalid_app_credential_scopes', 'unminted outbound permissions are rejected'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '25000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('b', 64),
      array['memory.write', 'memory.write']
    )$$,
  '22023', 'invalid_app_credential_scopes', 'duplicate scopes are rejected'
);
select lives_ok(
  $$insert into atum.app_service_credentials (id, app_id, direction, secret_hash, scopes)
    values (
      '25000000-0000-4000-8000-000000000022',
      '25000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('b', 64),
      array['memory.write', 'conversations.write']
    )$$,
  'current inbound scope vocabulary is accepted'
);
select is(
  (select count(*)::integer from atum.app_trust_events
    where credential_id = '25000000-0000-4000-8000-000000000022'
      and event_type = 'credential_rotated'),
  1,
  'overlap rotation is audited'
);
select throws_ok(
  $$update atum.app_service_credentials set scopes = array['messages.write']
    where id = '25000000-0000-4000-8000-000000000022'$$,
  '22023', 'app_credential_binding_is_immutable', 'credential scope binding is immutable'
);
select throws_ok(
  $$update atum.app_service_credentials set secret_hash = repeat('c', 64)
    where id = '25000000-0000-4000-8000-000000000022'$$,
  '22023', 'app_credential_binding_is_immutable', 'credential secret binding is immutable'
);

update atum.app_service_credentials
set last_used_at = now()
where id = '25000000-0000-4000-8000-000000000022';
select throws_ok(
  $$update atum.app_service_credentials set last_used_at = null
    where id = '25000000-0000-4000-8000-000000000022'$$,
  '22023', 'app_credential_usage_cannot_move_backward', 'credential use telemetry cannot be cleared'
);
select throws_ok(
  $$update atum.app_service_credentials set last_used_at = now() - interval '1 hour'
    where id = '25000000-0000-4000-8000-000000000022'$$,
  '22023', 'app_credential_usage_cannot_move_backward', 'credential use telemetry is monotonic'
);
select throws_ok(
  $$update atum.app_service_credentials set last_used_at = now() + interval '10 minutes'
    where id = '25000000-0000-4000-8000-000000000022'$$,
  '22023', 'app_credential_usage_cannot_be_future', 'credential use telemetry cannot jump into the future'
);

update atum.app_service_credentials
set revoked_at = now()
where id = '25000000-0000-4000-8000-000000000022';
select is(
  (select count(*)::integer from atum.app_trust_events
    where credential_id = '25000000-0000-4000-8000-000000000022'
      and event_type = 'credential_revoked'),
  1,
  'credential revocation is audited'
);
select throws_ok(
  $$update atum.app_service_credentials set revoked_at = null
    where id = '25000000-0000-4000-8000-000000000022'$$,
  '22023', 'revoked_app_credential_is_immutable', 'revocation is terminal'
);

select is(
  (select count(*)::integer from atum.resolve_app_runtime(null, 'r1-probe', 'invoke')),
  0,
  'remote runtime resolution fails without its directional credential'
);
insert into atum.app_service_credentials (
  id, app_id, direction, secret_hash, scopes
) values (
  '25000000-0000-4000-8000-000000000023',
  '25000000-0000-4000-8000-000000000001',
  'platform_to_app',
  repeat('c', 64),
  array['invoke']
);
select is(
  (select runtime_base_url from atum.resolve_app_runtime(repeat('c', 64), 'r1-probe', 'invoke')),
  'https://app.example/atum',
  'outbound runtime is selected by app-bound directional credential'
);
select is(
  (select count(*)::integer from atum.resolve_app_runtime(repeat('d', 64), 'r1-probe', 'invoke')),
  0,
  'wrong outbound credentials disclose no runtime'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '25000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('c', 64),
      array['messages.write']
    )$$,
  '23505', null, 'one raw secret cannot authenticate both directions'
);

insert into atum.apps (
  id, slug, display_name, verification_tier, status, disabled_reason
) values (
  '25000000-0000-4000-8000-000000000002',
  'r1-internal', 'R1 Internal', 'official', 'disabled', 'test_registration'
);
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '25000000-0000-4000-8000-000000000012',
  '25000000-0000-4000-8000-000000000002',
  '1-internal', 'internal', 1, repeat('7', 64),
  'approved', 'passed', repeat('8', 64)
);
update atum.apps
set active_version_id = '25000000-0000-4000-8000-000000000012', status = 'active'
where id = '25000000-0000-4000-8000-000000000002';
select is(
  (select runtime_kind from atum.resolve_app_runtime(null, 'r1-internal', 'invoke')),
  'internal',
  'internal runtime resolves without a service secret'
);
select is(
  (select count(*)::integer from atum.resolve_app_runtime(repeat('f', 64), 'r1-internal', 'invoke')),
  0,
  'internal runtime rejects a stray service secret'
);
select is(
  (select count(*)::integer from atum.resolve_app_runtime(null, 'r1-internal', 'artifacts.read')),
  0,
  'internal runtime accepts only the minted invoke permission'
);

select set_config('test.r1_user_id', gen_random_uuid()::text, true);
insert into auth.users (id, email, created_at, updated_at) values (
  current_setting('test.r1_user_id')::uuid,
  'atum-r1-trust@example.test',
  now(),
  now()
);
-- Specialist admission uses an enrolled Atum account, independently of app linking.
update auth.users set email_confirmed_at = now()
where id = current_setting('test.r1_user_id')::uuid;
select atum.ensure_account_membership(
  current_setting('test.r1_user_id')::uuid,
  extensions.digest(current_setting('test.r1_user_id'), 'sha256'), null, 1
);
select set_config('test.r1_conversation_id', gen_random_uuid()::text, true);
insert into atum.conversations (id, user_id, specialist) values (
  current_setting('test.r1_conversation_id')::uuid,
  current_setting('test.r1_user_id')::uuid,
  'r1-probe'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, user_id, display_name
) values (
  current_setting('test.r1_conversation_id')::uuid,
  'user', current_setting('test.r1_user_id')::uuid, 'R1 User'
);
insert into atum.conversation_participants (
  conversation_id, participant_type, specialist, display_name
) values (
  current_setting('test.r1_conversation_id')::uuid,
  'specialist', 'r1-probe', 'R1 Probe'
);

select set_config('test.r1_processing_message', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.r1_processing_message')::uuid,
  current_setting('test.r1_conversation_id')::uuid,
  'user', current_setting('test.r1_user_id'), 'processing kill-switch probe'
);
select is(
  (select count(*)::integer from atum.claim_specialist_turn_job(
    current_setting('test.r1_processing_message')::uuid, 'r1-probe', 150
  )),
  1,
  'kill-switch fixture has an in-flight lease'
);

select set_config('test.r1_pending_message', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.r1_pending_message')::uuid,
  current_setting('test.r1_conversation_id')::uuid,
  'user', current_setting('test.r1_user_id'), 'pending kill-switch probe'
);
select set_config('test.r1_completed_message', gen_random_uuid()::text, true);
insert into atum.messages (id, conversation_id, sender_type, sender_id, content) values (
  current_setting('test.r1_completed_message')::uuid,
  current_setting('test.r1_conversation_id')::uuid,
  'user', current_setting('test.r1_user_id'), 'completed kill-switch control'
);
update atum.specialist_turn_jobs
set status = 'completed', completed_at = now()
where source_message_id = current_setting('test.r1_completed_message')::uuid;

update atum.apps
set status = 'disabled', disabled_reason = 'test_kill_switch'
where id = '25000000-0000-4000-8000-000000000001';
select is(
  (select status from atum.specialist_turn_jobs
    where source_message_id = current_setting('test.r1_processing_message')::uuid),
  'failed',
  'disablement terminalizes in-flight jobs'
);
select is(
  (select last_error_code from atum.specialist_turn_jobs
    where source_message_id = current_setting('test.r1_processing_message')::uuid),
  'app_disabled',
  'kill switch records a stable failure code'
);
select ok(
  (select lease_token is null and lease_expires_at is null and completed_at is not null
    from atum.specialist_turn_jobs
    where source_message_id = current_setting('test.r1_processing_message')::uuid),
  'kill switch clears the lease and records terminal time'
);
select is(
  (select status from atum.specialist_turn_jobs
    where source_message_id = current_setting('test.r1_pending_message')::uuid),
  'failed',
  'disablement terminalizes pending jobs'
);
select is(
  (select status from atum.specialist_turn_jobs
    where source_message_id = current_setting('test.r1_completed_message')::uuid),
  'completed',
  'disablement leaves completed jobs unchanged'
);
select is(
  (select metadata #>> '{specialist_dispatch,state}' from atum.messages
    where id = current_setting('test.r1_processing_message')::uuid),
  'failed',
  'kill switch mirrors terminal state to the source message'
);
select is(
  (select metadata #>> '{specialist_dispatch,error_code}' from atum.messages
    where id = current_setting('test.r1_processing_message')::uuid),
  'app_disabled',
  'source message exposes the kill-switch reason'
);
select is(
  (select count(*)::integer from atum.authenticate_app_credential(repeat('a', 64), 'messages.write')),
  0,
  'disabled apps cannot authenticate through the trust runtime'
);
select is(
  (select count(*)::integer from atum.app_trust_events
    where app_id = '25000000-0000-4000-8000-000000000001'
      and event_type = 'app_disabled'),
  1,
  'disablement is audited once'
);

update atum.apps
set status = 'active'
where id = '25000000-0000-4000-8000-000000000001';
select is(
  (select status from atum.specialist_turn_jobs
    where source_message_id = current_setting('test.r1_processing_message')::uuid),
  'failed',
  're-enabling an app never resurrects failed work'
);
select is(
  (select count(*)::integer from atum.app_trust_events
    where app_id = '25000000-0000-4000-8000-000000000001'
      and event_type = 'app_enabled'),
  2,
  'initial activation and later re-enablement are each audited'
);
select is(
  (select count(*)::integer from atum.app_trust_events
    where app_id = '25000000-0000-4000-8000-000000000001'
      and event_type = 'version_activated'),
  1,
  'active-version selection is audited once'
);
select cmp_ok(
  (select count(*)::integer from atum.app_trust_events
    where app_version_id = '25000000-0000-4000-8000-000000000011'
      and event_type = 'conformance_evaluated'),
  '>=', 1, 'conformance evaluation is retained as trust evidence'
);
select cmp_ok(
  (select count(*)::integer from atum.app_trust_events
    where app_version_id = '25000000-0000-4000-8000-000000000011'
      and event_type = 'version_status_changed'),
  '>=', 1, 'version approval is retained as trust evidence'
);

select * from finish();
rollback;
