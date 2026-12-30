begin;

create extension if not exists pgtap with schema extensions;
select plan(26);

-- 0054 widens the `app_to_platform` scope allowlist inside
-- atum.guard_app_service_credential by exactly two names. These assertions
-- cover the three things that can go wrong with a vocabulary change: the new
-- names must be accepted, the old names must keep working, and nothing else the
-- guard fences may have been loosened along the way.

select ok(
  to_regprocedure('atum.guard_app_service_credential()') is not null,
  'the credential guard survived the replacement'
);
select ok(
  not has_function_privilege('service_role', 'atum.guard_app_service_credential()', 'EXECUTE'),
  'runtime still cannot invoke the credential guard directly'
);
select ok(
  exists (
    select 1 from pg_trigger trigger_entry
    where trigger_entry.tgrelid = 'atum.app_service_credentials'::regclass
      and trigger_entry.tgname = 'app_service_credentials_guard'
      and not trigger_entry.tgisinternal
  ),
  'the guard trigger binding is intact after create or replace'
);
select is(
  (select count(*)::integer from atum.app_service_credentials credential
    where credential.scopes && array['identity.claim.create', 'identity.claim.revoke']::text[]),
  0,
  'the migration mints no claims-scoped credential'
);

insert into atum.apps (id, slug, display_name, verification_tier)
values (
  '54000000-0000-4000-8000-000000000001',
  'r1-claims-probe',
  'Claims Scope Probe',
  'unverified'
);
insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url,
  protocol_version, manifest_digest, config_digest
) values (
  '54000000-0000-4000-8000-000000000011',
  '54000000-0000-4000-8000-000000000001',
  '1.0.0',
  'remote',
  'https://claims.example/atum',
  1,
  repeat('3', 64),
  repeat('4', 64)
);

-- The new inbound vocabulary.
select lives_ok(
  $$insert into atum.app_service_credentials (id, app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000021',
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('a', 64),
      array['identity.claim.create']
    )$$,
  'a claim-creation scope is accepted'
);
select lives_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('b', 64),
      array['identity.claim.revoke']
    )$$,
  'a claim-revocation scope is accepted'
);
select lives_ok(
  $$insert into atum.app_service_credentials (id, app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000022',
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('c', 64),
      array['identity.claim.create', 'identity.claim.revoke']
    )$$,
  'the registry credential the claim routes require is storable'
);
select lives_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('d', 64),
      array['messages.write', 'identity.claim.create']
    )$$,
  'claims scopes compose with the messaging vocabulary'
);

-- The vocabulary 0025 shipped still works exactly as it did.
select lives_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('e', 64),
      array['messages.write', 'memory.write', 'conversations.write']
    )$$,
  'the original inbound scope vocabulary is still accepted'
);
select lives_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'platform_to_app', repeat('f', 64),
      array['invoke']
    )$$,
  'the outbound scope vocabulary is unchanged'
);

-- Everything outside the two added names is still refused.
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('1', 64),
      array['identity.claim.mint']
    )$$,
  '22023', 'invalid_app_credential_scopes', 'an invented claims scope name is rejected'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('2', 64),
      array['identity.claim.redeem']
    )$$,
  '22023', 'invalid_app_credential_scopes',
  'redemption is user authority and is not mintable as an app scope'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('3', 64),
      array['identity.claim.inspect']
    )$$,
  '22023', 'invalid_app_credential_scopes',
  'inspection is unauthenticated and is not mintable as an app scope'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('4', 64),
      array['identity.claim']
    )$$,
  '22023', 'invalid_app_credential_scopes', 'a scope prefix does not match by prefix'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('5', 64),
      array['IDENTITY.CLAIM.CREATE']
    )$$,
  '22023', 'invalid_app_credential_scopes', 'scope matching stays case sensitive'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('6', 64),
      array['memory.promote']
    )$$,
  '22023', 'invalid_app_credential_scopes', 'stale inbound scope names are still rejected'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'app_to_platform', repeat('7', 64),
      array['identity.claim.create', 'identity.claim.create']
    )$$,
  '22023', 'invalid_app_credential_scopes', 'duplicate claims scopes are rejected'
);
select throws_ok(
  $$insert into atum.app_service_credentials (app_id, direction, secret_hash, scopes)
    values (
      '54000000-0000-4000-8000-000000000001', 'platform_to_app', repeat('8', 64),
      array['identity.claim.create']
    )$$,
  '22023', 'invalid_app_credential_scopes',
  'the claims vocabulary is inbound only and does not cross the direction fence'
);

-- The guard's remaining invariants are untouched by the widening.
select throws_ok(
  $$update atum.app_service_credentials
      set scopes = array['identity.claim.create', 'identity.claim.revoke']
      where id = '54000000-0000-4000-8000-000000000021'$$,
  '22023', 'app_credential_binding_is_immutable',
  'a stored credential cannot be widened into the claims vocabulary in place'
);
select throws_ok(
  $$update atum.app_service_credentials set revoked_at = now() + interval '1 day'
      where id = '54000000-0000-4000-8000-000000000021'$$,
  '22023', 'app_credential_revocation_cannot_be_future',
  'future-dated revocation is still refused'
);
select throws_ok(
  $$update atum.app_service_credentials set last_used_at = now() + interval '1 hour'
      where id = '54000000-0000-4000-8000-000000000021'$$,
  '22023', 'app_credential_usage_cannot_be_future',
  'future-dated usage is still refused'
);

-- End to end: the credential the claim routes authenticate with resolves to a
-- machine principal, and only for the scope it was actually minted with.
update atum.app_versions
set conformance_status = 'passed', conformance_evidence_digest = repeat('5', 64)
where id = '54000000-0000-4000-8000-000000000011';
update atum.app_versions
set status = 'approved'
where id = '54000000-0000-4000-8000-000000000011';
update atum.apps
set active_version_id = '54000000-0000-4000-8000-000000000011', status = 'active'
where id = '54000000-0000-4000-8000-000000000001';

select is(
  (select app_slug from atum.authenticate_app_credential(repeat('c', 64), 'identity.claim.create')),
  'r1-claims-probe',
  'the claims credential authenticates for claim creation'
);
select is(
  (select app_slug from atum.authenticate_app_credential(repeat('c', 64), 'identity.claim.revoke')),
  'r1-claims-probe',
  'the same credential authenticates for claim revocation'
);
select is(
  (select count(*)::integer
    from atum.authenticate_app_credential(repeat('a', 64), 'identity.claim.revoke')),
  0,
  'a create-only credential cannot revoke'
);
select is(
  (select count(*)::integer
    from atum.authenticate_app_credential(repeat('a', 64), 'messages.write')),
  0,
  'a claims credential carries no messaging authority'
);
select is(
  (select count(*)::integer
    from atum.authenticate_app_credential(repeat('c', 64), 'identity.claim.mint')),
  0,
  'an unminted scope authenticates nothing'
);

select * from finish();
rollback;
