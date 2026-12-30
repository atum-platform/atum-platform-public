begin;

create extension if not exists pgtap with schema extensions;
select plan(115);

-- Structure and authority boundaries.
select has_table('atum', 'app_lifecycle_signing_keys', 'lifecycle signing keys exist');
select has_table('atum', 'app_lifecycle_endpoints', 'lifecycle endpoints exist');
select has_table('atum', 'app_lifecycle_delivery_receipts', 'delivery receipts exist');
select has_table('atum', 'app_lifecycle_dead_letters', 'dead letters exist');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_lifecycle_signing_keys'::regclass),
  'signing keys have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_lifecycle_endpoints'::regclass),
  'endpoints have RLS enabled');
select ok(not has_table_privilege('service_role', 'atum.app_lifecycle_signing_keys', 'SELECT'),
  'the network-capable runtime cannot read the signing-key table');
select ok(not has_table_privilege('atum_lifecycle_signing_authority',
  'atum.app_claim_lifecycle_outbox', 'SELECT'),
  'the signer cannot read the outbox directly');
select ok(not has_table_privilege('atum_lifecycle_signing_authority',
  'atum.app_lifecycle_endpoints', 'SELECT'),
  'the signer cannot read endpoint or network coordinates directly');
select ok(not has_table_privilege('service_role', 'atum.app_lifecycle_endpoints', 'INSERT'),
  'the network-capable runtime cannot provision lifecycle endpoints');
select ok(not has_table_privilege('service_role', 'atum.app_lifecycle_endpoints', 'UPDATE'),
  'the network-capable runtime cannot mutate lifecycle endpoints');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.register_app_lifecycle_signing_key(text,text,integer)', 'EXECUTE'),
  'the isolated signer cannot register or rotate lifecycle public keys');
select ok(has_function_privilege('atum_lifecycle_signing_authority',
  'atum.assert_app_lifecycle_signing_key(text,text)', 'EXECUTE'),
  'the isolated signer can verify its operator-provisioned key');
select ok(has_schema_privilege('atum_lifecycle_signing_authority', 'atum', 'USAGE'),
  'the isolated signer can resolve its explicit function entry points');
select ok(has_function_privilege('atum_lifecycle_signing_authority',
  'atum.prepare_next_app_lifecycle_envelope(text)', 'EXECUTE'),
  'the isolated signer can request server-authored bytes');
select ok(has_function_privilege('atum_lifecycle_signing_authority',
  'atum.store_app_lifecycle_signature(uuid,text,text,text)', 'EXECUTE'),
  'the isolated signer can store a detached signature');
select ok(not has_function_privilege('atum_execution_request_authority',
  'atum.assert_app_lifecycle_signing_key(text,text)', 'EXECUTE'),
  'the execution signer cannot assert lifecycle signing keys');
select ok(not has_function_privilege('atum_execution_request_authority',
  'atum.prepare_next_app_lifecycle_envelope(text)', 'EXECUTE'),
  'the execution signer cannot select lifecycle envelopes');
select ok(not has_function_privilege('atum_execution_request_authority',
  'atum.store_app_lifecycle_signature(uuid,text,text,text)', 'EXECUTE'),
  'the execution signer cannot store lifecycle signatures');
select ok(not has_function_privilege('atum_execution_request_authority',
  'atum.quarantine_app_lifecycle_envelope(uuid,text,text)', 'EXECUTE'),
  'the execution signer cannot quarantine lifecycle envelopes');
select ok(not has_function_privilege('atum_execution_request_authority',
  'atum.configure_app_lifecycle_profiles(uuid,text[])', 'EXECUTE'),
  'the execution signer cannot change lifecycle wire profiles');
select ok(not has_function_privilege('atum_execution_request_authority',
  'atum.requeue_app_lifecycle_envelope(uuid)', 'EXECUTE'),
  'the execution signer cannot resurrect lifecycle dead letters');
select ok(not has_function_privilege('atum_execution_request_authority',
  'atum.claim_app_lifecycle_delivery(integer)', 'EXECUTE'),
  'the execution signer cannot lease lifecycle delivery');
select ok(not has_function_privilege('atum_execution_request_authority',
  'atum.settle_app_lifecycle_delivery(uuid,uuid,boolean,integer,uuid,text,text,integer,boolean)', 'EXECUTE'),
  'the execution signer cannot settle lifecycle delivery');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.register_execution_request_signing_key(text,text)', 'EXECUTE'),
  'the lifecycle signer cannot register execution signing keys');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.get_next_execution_request_for_signing(text)', 'EXECUTE'),
  'the lifecycle signer cannot select execution requests');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.get_execution_request_for_signing(uuid,text)', 'EXECUTE'),
  'the lifecycle signer cannot read execution signing bytes');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.get_next_agent_grant_for_signing(text)', 'EXECUTE'),
  'the lifecycle signer cannot select agent grants');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.get_agent_grant_for_signing(uuid,text)', 'EXECUTE'),
  'the lifecycle signer cannot read agent-grant signing bytes');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.store_agent_grant_signature(uuid,text,text,text)', 'EXECUTE'),
  'the lifecycle signer cannot store agent-grant signatures');
select ok(not has_function_privilege('service_role',
  'atum.store_app_lifecycle_signature(uuid,text,text,text)', 'EXECUTE'),
  'the network-capable runtime cannot inject signatures');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.claim_app_lifecycle_delivery(integer)', 'EXECUTE'),
  'the key-holding signer cannot lease network delivery');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.settle_app_lifecycle_delivery(uuid,uuid,boolean,integer,uuid,text,text,integer,boolean)', 'EXECUTE'),
  'the key-holding signer cannot settle network delivery');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.configure_app_lifecycle_profiles(uuid,text[])', 'EXECUTE'),
  'the key-holding signer cannot change lifecycle wire profiles');
select ok(not has_function_privilege('atum_lifecycle_signing_authority',
  'atum.requeue_app_lifecycle_envelope(uuid)', 'EXECUTE'),
  'the key-holding signer cannot resurrect its quarantined envelopes');
select ok(has_function_privilege('service_role',
  'atum.claim_app_lifecycle_delivery(integer)', 'EXECUTE'),
  'the keyless runtime can lease a signed delivery');
select ok(has_function_privilege('service_role',
  'atum.settle_app_lifecycle_delivery(uuid,uuid,boolean,integer,uuid,text,text,integer,boolean)', 'EXECUTE'),
  'the keyless runtime can settle its own delivery lease');
select ok(not has_function_privilege('authenticated',
  'atum.claim_app_lifecycle_delivery(integer)', 'EXECUTE'),
  'browser callers cannot lease lifecycle delivery');
select is((select count(*)::integer from atum.app_lifecycle_signing_keys), 0,
  'migration registers no signing key');
select is((select count(*)::integer from atum.app_lifecycle_endpoints), 0,
  'migration configures no endpoint');
select is((select count(*)::integer from atum.app_service_credentials credential
  where credential.scopes @> array['lifecycle.deliver']::text[]), 0,
  'migration mints no lifecycle credential');

-- The new outbound vocabulary is narrow and direction-bound.
insert into atum.apps (id, slug, display_name, verification_tier)
values ('55000000-0000-4000-8000-000000000010', 'lifecycle-probe', 'Lifecycle Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values (
  '55000000-0000-4000-8000-000000000011',
  '55000000-0000-4000-8000-000000000010',
  '1.0.0', 'remote', 'https://moon.example', 0,
  repeat('a', 64), repeat('b', 64), 'approved', 'passed', repeat('c', 64)
);
update atum.apps
set active_version_id = '55000000-0000-4000-8000-000000000011', status = 'active'
where id = '55000000-0000-4000-8000-000000000010';

select lives_ok(
  $$insert into atum.app_service_credentials (id, app_id, direction, secret_hash, scopes)
    values ('55000000-0000-4000-8000-000000000021',
      '55000000-0000-4000-8000-000000000010', 'platform_to_app', repeat('d', 64),
      array['lifecycle.deliver'])$$,
  'the lifecycle delivery scope is accepted outbound'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values ('55000000-0000-4000-8000-000000000010', 'app_to_platform', repeat('e', 64),
      array['lifecycle.deliver'])$$,
  '22023', 'invalid_app_credential_scopes',
  'the lifecycle delivery scope cannot cross into inbound authority'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values ('55000000-0000-4000-8000-000000000010', 'platform_to_app', repeat('f', 64),
      array['lifecycle.*'])$$,
  '22023', 'invalid_app_credential_scopes', 'wildcard lifecycle authority is rejected'
);

select lives_ok(
  $$insert into atum.app_lifecycle_endpoints (
      app_id, app_version_id, issuer, audience, delivery_url, credential_id
    ) values (
      '55000000-0000-4000-8000-000000000010',
      '55000000-0000-4000-8000-000000000011',
      'https://atum.example', 'https://moon.example',
      'https://moon.example/api/atum/lifecycle',
      '55000000-0000-4000-8000-000000000021'
    )$$,
  'a valid endpoint can be staged disabled'
);
select is((select enabled from atum.app_lifecycle_endpoints
  where app_id = '55000000-0000-4000-8000-000000000010'), false,
  'endpoint staging is fail-closed by default');
select throws_ok(
  $$update atum.app_lifecycle_endpoints set audience = 'https://evil.example'$$,
  '22023', 'app_lifecycle_endpoint_binding_is_immutable',
  'an endpoint audience cannot be retargeted in place'
);
select throws_ok(
  $$insert into atum.app_lifecycle_endpoints (
      app_id, app_version_id, issuer, audience, delivery_url, credential_id
    ) values (
      '00000000-0000-4000-8000-000000000003',
      '55000000-0000-4000-8000-000000000011',
      'https://atum.example', 'https://moon.example',
      'https://moon.example/api/atum/lifecycle',
      '55000000-0000-4000-8000-000000000021'
    )$$,
  '22023', 'invalid_app_lifecycle_credential',
  'the endpoint cannot cross an app or credential boundary'
);

-- Produce one real transactional redemption/outbox event through 0053.
insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
values ('55000000-0000-4000-8000-000000000010',
  '55000000-0000-4000-8000-000000000011', 'https://moon.example/linked');
insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '55000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'lifecycle@example.test', '', now(), '{}', '{}', now(), now()
);
select set_config('test.m55_membership', (select membership_id::text
  from atum.ensure_account_membership(
    '55000000-0000-4000-8000-000000000001', decode(repeat('a5', 32), 'hex'), null, 1
  )), true);
select is(atum.app_link_state(
  '55000000-0000-4000-8000-000000000001',
  '55000000-0000-4000-8000-000000000010') ->> 'state', 'never_linked',
  'an active member with no app identity resolves as never linked');
select is(atum.app_link_state(
  '55000000-0000-4000-8000-000000000099',
  '55000000-0000-4000-8000-000000000010') ->> 'state', 'unavailable',
  'an account outside membership authority resolves as unavailable');

-- Model a pre-v2 founder/operator link. It remains persisted for compatibility
-- but cannot become public linked authority until a provider-issued claim
-- drives the first epoch transition.
select set_config('test.m55_installation', (select installation_id::text
  from atum_private.resolve_or_create_active_app_installation(
    '55000000-0000-4000-8000-000000000010',
    '55000000-0000-4000-8000-000000000001'
  )), true);
select atum_private.establish_active_app_account_link(
  '55000000-0000-4000-8000-000000000010',
  '55000000-0000-4000-8000-000000000001',
  current_setting('test.m55_installation')::uuid,
  (select subject_token from atum.app_subjects
    where user_id = '55000000-0000-4000-8000-000000000001'
      and app_id = '55000000-0000-4000-8000-000000000010'),
  '55000000-0000-4000-8000-000000000011',
  repeat('A', 43), 'm55-legacy-founder-link'
);
select is(atum.app_link_state(
  '55000000-0000-4000-8000-000000000001',
  '55000000-0000-4000-8000-000000000010') ->> 'reason', 'authority_not_claimed',
  'a persisted epoch-zero founder link is not public claim authority');
select set_config('test.m55_claim', (select atum.create_app_claim(
  '55000000-0000-4000-8000-000000000010', '55000000-0000-4000-8000-000000000011',
  repeat('A', 43), 'm55-create-0001', 600,
  'https://moon.example/linked', repeat('1', 64), repeat('2', 64)
) ->> 'claim_id'), true);
select set_config('test.m55_pairwise', (select atum.redeem_app_claim(
  current_setting('test.m55_claim')::uuid,
  '55000000-0000-4000-8000-000000000001', 'm55-redeem-0001', repeat('3', 64)
) ->> 'pairwise_subject'), true);

select is((select count(*)::integer from atum.app_claim_lifecycle_outbox), 1,
  'a real claim redemption supplies the lifecycle outbox row');
select throws_ok(
  $$select atum.prepare_next_app_lifecycle_envelope('missing-key')$$,
  '22023', 'unknown_app_lifecycle_signing_key',
  'an unknown lifecycle signing key fails closed'
);
select is(atum.claim_app_lifecycle_delivery(60), null,
  'an unsigned event cannot be leased for delivery');

-- Register fixture-shaped keys. Rotation moves key one to verification-only,
-- but an already prepared envelope can still finish signing during overlap.
select ok(atum.register_app_lifecycle_signing_key(
  'lifecycle-key-1', 'A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg', 3600
), 'the signer registers its first public key');
select is(atum.prepare_next_app_lifecycle_envelope('lifecycle-key-1'), null,
  'a disabled endpoint keeps even a keyed signer dark');
update atum.app_lifecycle_endpoints
set enabled = true;
select is((atum.app_lifecycle_unroutable_backlog() ->> 'count')::integer, 1,
  'a v2 transition is observable while the receiver remains v1-only');
select is(atum.prepare_next_app_lifecycle_envelope('lifecycle-key-1'), null,
  'a receiver cannot receive v2 before explicit profile opt-in');
select ok(atum.configure_app_lifecycle_profiles(
  '55000000-0000-4000-8000-000000000011',
  array['atum.app-lifecycle/1','atum.app-lifecycle/2']::text[]
), 'the operator explicitly opts the reviewed receiver into lifecycle v2');

create temporary table m55_prepared as
select atum.prepare_next_app_lifecycle_envelope('lifecycle-key-1') as body;
select ok((select body is not null from m55_prepared),
  'the signer receives one server-authored payload after explicit enablement');
select is((select body ->> 'event_id' from m55_prepared),
  (select event_id::text from atum.app_claim_lifecycle_outbox),
  'the prepared outer event id is the stable outbox event id');
select is((select (body ->> 'payload_utf8')::jsonb ->> 'profile' from m55_prepared),
  'atum.app-lifecycle/2', 'new claim transitions use the frozen v2 lifecycle profile');
select is((select (body ->> 'payload_utf8')::jsonb ->> 'issuer' from m55_prepared),
  'https://atum.example', 'issuer is signed from endpoint state');
select is((select (body ->> 'payload_utf8')::jsonb ->> 'audience' from m55_prepared),
  'https://moon.example', 'audience is signed from endpoint state');
select is((select (body ->> 'payload_utf8')::jsonb #>> '{event,data,pairwise_subject}' from m55_prepared),
  current_setting('test.m55_pairwise'), 'the signed event carries only the pairwise subject');
select ok((select (body ->> 'payload_utf8')::jsonb #>> '{event,data,pairwise_subject}'
  from m55_prepared) ~ '^ps_[A-Za-z0-9_-]{43}$',
  'the signed pairwise subject cannot regress to a UUID');
select ok(not ((select body ->> 'payload_utf8' from m55_prepared)::jsonb::text ~
  'lifecycle@example.test|55000000-0000-4000-8000-000000000001'),
  'the signed payload contains no email or Atum user UUID');
select ok((select expires_at - issued_at <= interval '10 minutes'
  from atum.app_claim_lifecycle_outbox), 'the signed payload TTL stays within the frozen bound');

select ok(atum.register_app_lifecycle_signing_key(
  'lifecycle-key-2', 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8', 3600
), 'a rotation installs a new signing key');
select is((select state from atum.app_lifecycle_signing_keys where key_id = 'lifecycle-key-1'),
  'verify_only', 'the predecessor remains verification-only during overlap');
select is((select count(*)::integer from atum.get_app_lifecycle_verification_keys()), 2,
  'consumers can resolve both keys during rotation overlap');

select throws_ok(
  $$select atum.store_app_lifecycle_signature(
      (select (body ->> 'outbox_id')::uuid from m55_prepared), 'lifecycle-key-1',
      (select body ->> 'payload_utf8' from m55_prepared) || ' ', repeat('A', 86)
    )$$,
  '22023', 'app_lifecycle_payload_mismatch',
  'the signer cannot store a signature over normalized or altered bytes'
);
select ok(atum.store_app_lifecycle_signature(
  (select (body ->> 'outbox_id')::uuid from m55_prepared), 'lifecycle-key-1',
  (select body ->> 'payload_utf8' from m55_prepared), repeat('A', 86)
), 'an in-flight envelope can finish under the overlap key');

create temporary table m55_delivery as select atum.claim_app_lifecycle_delivery(60) as body;
select ok((select body is not null from m55_delivery), 'a signed event can be leased');
select is((select body #>> '{wire,key_id}' from m55_delivery), 'lifecycle-key-1',
  'the wire echoes the signed key id');
select is((select convert_from(decode(
    translate(body #>> '{wire,payload_base64url}', '-_', '+/')
      || repeat('=', (4 - length(body #>> '{wire,payload_base64url}') % 4) % 4),
    'base64'), 'UTF8') from m55_delivery),
  (select body ->> 'payload_utf8' from m55_prepared),
  'wire base64url decodes to the exact PostgreSQL-authored signed bytes');
select is(atum.claim_app_lifecycle_delivery(60), null,
  'a live lease prevents concurrent duplicate delivery');
select throws_ok(
  $$select atum.settle_app_lifecycle_delivery(
      (select (body ->> 'outbox_id')::uuid from m55_delivery),
      gen_random_uuid(), true, 200,
      (select (body #>> '{wire,event_id}')::uuid from m55_delivery), repeat('4', 64), null, 30
    )$$,
  '42501', 'app_lifecycle_lease_not_owned', 'a worker cannot settle another lease'
);
select throws_ok(
  $$select atum.settle_app_lifecycle_delivery(
      (select (body ->> 'outbox_id')::uuid from m55_delivery),
      (select (body ->> 'lease_token')::uuid from m55_delivery), true, 200,
      gen_random_uuid(), repeat('4', 64), null, 30
    )$$,
  '22023', 'invalid_app_lifecycle_receipt',
  'a success receipt must echo the stable signed event id'
);
select is(atum.settle_app_lifecycle_delivery(
  (select (body ->> 'outbox_id')::uuid from m55_delivery),
  (select (body ->> 'lease_token')::uuid from m55_delivery), false,
  null, null, null, 'credential_unavailable', 1, false
), 'retry_scheduled', 'a preflight configuration failure schedules a durable retry');
select is((select attempts::integer from atum.app_claim_lifecycle_outbox), 0,
  'a failure before network contact does not consume the delivery budget');
select ok((select signature is null and payload_utf8 is null
  from atum.app_claim_lifecycle_outbox),
  'retry clears the expired-prone envelope so it must be freshly signed');

update atum.app_claim_lifecycle_outbox set next_attempt_at = clock_timestamp();
create temporary table m55_prepared_retry as
select atum.prepare_next_app_lifecycle_envelope('lifecycle-key-2') as body;
select is((select body ->> 'event_id' from m55_prepared_retry),
  (select body ->> 'event_id' from m55_prepared),
  'retry preserves the event id while refreshing signed bytes');
select ok(atum.store_app_lifecycle_signature(
  (select (body ->> 'outbox_id')::uuid from m55_prepared_retry), 'lifecycle-key-2',
  (select body ->> 'payload_utf8' from m55_prepared_retry), repeat('A', 86)
), 'the retry is signed with the current key');
create temporary table m55_delivery_retry as select atum.claim_app_lifecycle_delivery(60) as body;
select is(atum.settle_app_lifecycle_delivery(
  (select (body ->> 'outbox_id')::uuid from m55_delivery_retry),
  (select (body ->> 'lease_token')::uuid from m55_delivery_retry), true, 200,
  (select (body #>> '{wire,event_id}')::uuid from m55_delivery_retry), repeat('5', 64), null, 30
), 'delivered', 'an exact 2xx event-bound receipt settles delivery');
select is((select count(*)::integer from atum.app_lifecycle_delivery_receipts), 1,
  'successful settlement writes one immutable receipt');
select ok((select delivered_at is not null from atum.app_claim_lifecycle_outbox),
  'successful settlement terminalizes the outbox row');
select is(atum.claim_app_lifecycle_delivery(60), null,
  'a delivered event is never leased again');

update atum.app_lifecycle_signing_keys
set state = 'retired', verify_until = null, retired_at = clock_timestamp()
where key_id = 'lifecycle-key-1';
select throws_ok(
  $$select atum.register_app_lifecycle_signing_key(
      'lifecycle-key-1', 'A6EHv_POEL4dcN0Y50vAmWfk1jCbpQ1fHdyGZBJVMbg', 3600
    )$$,
  '42501', 'app_lifecycle_signing_key_retired',
  'operator registration cannot resurrect a retired lifecycle key'
);

-- Simulate a worker disappearing after it took the final allowed lease. The
-- next claim sweep must terminalize the row instead of raising forever.
delete from atum.app_lifecycle_delivery_receipts;
update atum.app_claim_lifecycle_outbox
set delivered_at = null, attempts = 12,
    lease_token = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    lease_expires_at = clock_timestamp() - interval '1 second';
select is(atum.claim_app_lifecycle_delivery(60), null,
  'an expired twelfth lease is swept instead of blocking the queue');
select is((select count(*)::integer from atum.app_lifecycle_dead_letters), 1,
  'a crashed final attempt produces one durable dead letter');

select ok(atum.unlink_app_account(
  '55000000-0000-4000-8000-000000000010',
  '55000000-0000-4000-8000-000000000001',
  'member_disconnected', 'm55-unlink-0001'
), 'member disconnect commits the provider lifecycle transition');
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox
  where event_type = 'link.unlinked'), 1,
  'unlink appends exactly one successor event to the existing queue');
select is((select link_epoch from atum.app_installations
  where user_id = '55000000-0000-4000-8000-000000000001'), 2,
  'redeem epoch one is followed by unlink epoch two');
select is((select payload ->> 'data_disposition' from atum.app_claim_lifecycle_outbox
  where event_type = 'link.unlinked'), 'app_retains',
  'unlink explicitly preserves app-owned data');
select ok((select state ->> 'state' = 'unlinked'
    and not state ? 'pairwise_subject'
  from (select atum.app_link_state(
    '55000000-0000-4000-8000-000000000001',
    '55000000-0000-4000-8000-000000000010') as state) resolved),
  'unlinked resolution withholds pairwise subject bytes');
create temporary table m55_unlink_prepared as
select atum.prepare_next_app_lifecycle_envelope('lifecycle-key-2') as body;
select is(((select body ->> 'payload_utf8' from m55_unlink_prepared)::jsonb
  ->> 'operation'), 'link.unlinked',
  'the database authors the frozen unlink operation bytes');
select ok(atum.unlink_app_account(
  '55000000-0000-4000-8000-000000000010',
  '55000000-0000-4000-8000-000000000001',
  'member_disconnected', 'm55-unlink-0001'
) and (select link_epoch = 2 from atum.app_installations
  where user_id = '55000000-0000-4000-8000-000000000001'),
  'exact unlink replay mints no new epoch');

select ok(atum.quarantine_app_lifecycle_envelope(
  (select (body ->> 'outbox_id')::uuid from m55_unlink_prepared),
  'lifecycle-key-2', 'payload_schema_invalid'
), 'the signer can quarantine one malformed server-authored envelope');
select is((select count(*)::integer from atum.app_lifecycle_dead_letters dead_letter
  where dead_letter.outbox_id =
    (select (body ->> 'outbox_id')::uuid from m55_unlink_prepared)), 1,
  'quarantine records one durable poison-envelope dead letter');
select ok(atum.requeue_app_lifecycle_envelope(
  (select (body ->> 'outbox_id')::uuid from m55_unlink_prepared)
), 'an operator can requeue a corrected quarantined envelope');
select ok((select dead_lettered_at is null and last_error_code is null
    and attempts = 0
  from atum.app_claim_lifecycle_outbox
  where id = (select (body ->> 'outbox_id')::uuid from m55_unlink_prepared)),
  'requeue clears only quarantine terminal state and retry accounting');

-- A new provider-issued claim is the only route back to linked. Each link and
-- unlink transition advances the same installation epoch monotonically.
select set_config('test.m55_claim_2', (select atum.create_app_claim(
  '55000000-0000-4000-8000-000000000010',
  '55000000-0000-4000-8000-000000000011',
  repeat('B', 43), 'm55-create-0002', 600,
  'https://moon.example/linked', repeat('6', 64), repeat('7', 64)
) ->> 'claim_id'), true);
select atum.redeem_app_claim(
  current_setting('test.m55_claim_2')::uuid,
  '55000000-0000-4000-8000-000000000001',
  'm55-redeem-0002', repeat('8', 64)
);
select is((select link_epoch from atum.app_installations
  where user_id = '55000000-0000-4000-8000-000000000001'), 3,
  'relink after unlink advances the stable installation to epoch three');
select is(atum.app_link_state(
  '55000000-0000-4000-8000-000000000001',
  '55000000-0000-4000-8000-000000000010') ->> 'state', 'linked',
  'the four-state resolver exposes the newly claim-authorized link');

-- Incident suspension must not depend on the app or active-version switch.
update atum.apps
set status = 'disabled', active_version_id = null,
    disabled_reason = 'security incident'
where id = '55000000-0000-4000-8000-000000000010';
select ok(atum.suspend_account_membership(
  '55000000-0000-4000-8000-000000000001',
  'security review', 'm55-suspend-0001'
), 'membership suspension succeeds while the linked app is disabled');
select is((select link_epoch from atum.app_installations
  where id = (select installation_id from atum.app_claims
    where id = current_setting('test.m55_claim_2')::uuid)), 4,
  'suspension emits the next unlink epoch');
select is((select payload ->> 'reason' from atum.app_claim_lifecycle_outbox
  where event_type = 'link.unlinked' order by link_epoch desc limit 1),
  'membership_suspended',
  'suspension carries the bounded provider-facing reason');
select is((select status from atum.account_memberships
  where user_id = '55000000-0000-4000-8000-000000000001'), 'suspended',
  'suspension terminalizes membership access after provider unlink is queued');
select ok((atum.app_lifecycle_unroutable_backlog() ->> 'count')::integer >= 1,
  'incident-disabled app work remains visible in the unroutable backlog');

select is((select membership_status from atum.resume_account_membership(
  '55000000-0000-4000-8000-000000000001',
  decode(repeat('a5', 32), 'hex'), null, 1
)), 'active', 'an explicit resume restores membership before a new claim');
update atum.apps
set status = 'active',
    active_version_id = '55000000-0000-4000-8000-000000000011',
    disabled_reason = null
where id = '55000000-0000-4000-8000-000000000010';
select set_config('test.m55_claim_3', (select atum.create_app_claim(
  '55000000-0000-4000-8000-000000000010',
  '55000000-0000-4000-8000-000000000011',
  repeat('C', 43), 'm55-create-0003', 600,
  'https://moon.example/linked', repeat('9', 64), repeat('a', 64)
) ->> 'claim_id'), true);
select atum.redeem_app_claim(
  current_setting('test.m55_claim_3')::uuid,
  '55000000-0000-4000-8000-000000000001',
  'm55-redeem-0003', repeat('b', 64)
);
select is((select link_epoch from atum.app_installations
  where user_id = '55000000-0000-4000-8000-000000000001'), 5,
  'a post-suspension provider claim advances the same installation to epoch five');

select ok(atum.retire_account_membership(
  '55000000-0000-4000-8000-000000000001',
  'account deletion', 'm55-retire-0001'
), 'membership retirement queues provider unlink before identity deletion');
select is((select payload ->> 'reason' from atum.app_claim_lifecycle_outbox
  where event_type = 'link.unlinked' order by link_epoch desc limit 1),
  'membership_retired',
  'retirement carries the bounded provider-facing reason');
select is((select max(link_epoch) from atum.app_installations
  where app_id = '55000000-0000-4000-8000-000000000010'), 6,
  'retirement emits epoch six before detaching the installation from the user');
select is((select status from atum.account_memberships
  where user_id = '55000000-0000-4000-8000-000000000001'), 'deleted',
  'retirement completes only after provider unlink and identity deletion');

select * from finish();
rollback;
