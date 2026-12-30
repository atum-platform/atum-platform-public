begin;

create extension if not exists pgtap with schema extensions;
select plan(76);

-- Structure: claim state is server-owned, private, and holds no raw token,
-- app-local identifier, or contact data.
select has_table('atum', 'app_claims', 'claim state exists');
select has_table('atum', 'app_claim_idempotency', 'claim idempotency ledger exists');
select has_table('atum', 'app_claim_lifecycle_outbox', 'claim lifecycle outbox exists');
select has_table('atum', 'app_claim_return_uris', 'exact return-uri allowlist exists');

select ok((select relrowsecurity from pg_class where oid = 'atum.app_claims'::regclass),
  'claims have RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_claim_idempotency'::regclass),
  'claim idempotency has RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_claim_lifecycle_outbox'::regclass),
  'claim outbox has RLS enabled');
select ok((select relrowsecurity from pg_class where oid = 'atum.app_claim_return_uris'::regclass),
  'return-uri allowlist has RLS enabled');

select ok(not has_table_privilege('anon', 'atum.app_claims', 'SELECT'),
  'anonymous callers cannot enumerate claims');
select ok(not has_table_privilege('authenticated', 'atum.app_claims', 'SELECT'),
  'browser callers cannot enumerate claims');
select ok(not has_table_privilege('service_role', 'atum.app_claims', 'SELECT'),
  'service runtime cannot read claim rows directly');
select ok(not has_table_privilege('service_role', 'atum.app_claim_lifecycle_outbox', 'SELECT'),
  'service runtime cannot read outbox rows directly');

select ok(not exists (
  select 1 from information_schema.columns column_entry
  where column_entry.table_schema = 'atum'
    and column_entry.table_name = 'app_claims'
    and column_entry.column_name in (
      'claim_token', 'token', 'raw_token', 'email', 'phone',
      'identifier', 'provider_account_id', 'upstream_subject'
    )
), 'claim storage holds no raw token, contact, or upstream subject column');
select ok(not exists (
  select 1 from information_schema.columns column_entry
  where column_entry.table_schema = 'atum'
    and column_entry.table_name = 'app_claim_lifecycle_outbox'
    and column_entry.column_name in ('user_id', 'email', 'phone', 'redeemed_user_id')
), 'outbox rows carry no Atum user identity column');

select has_function('atum_private', 'create_app_claim',
  array['uuid','uuid','text','text','integer','text','text','text'],
  'private authority creates claims');
select has_function('atum_private', 'inspect_app_claim', array['text'],
  'private authority inspects a token digest');
select has_function('atum_private', 'redeem_app_claim', array['uuid','uuid','text','text'],
  'private authority redeems a claim');
select has_function('atum_private', 'revoke_app_claim', array['uuid','uuid','uuid','text','text','text'],
  'private authority revokes a claim');
select has_function('atum_private', 'expire_app_claims', array['integer'],
  'private authority sweeps expired claims');
select has_function('atum_private', 'linked_app_subject', array['uuid','uuid'],
  'private authority projects a settled pairwise subject');

select ok(has_function_privilege('service_role',
  'atum.create_app_claim(uuid,uuid,text,text,integer,text,text,text)', 'EXECUTE'),
  'service runtime may create a claim through the exposed wrapper');
select ok(has_function_privilege('service_role', 'atum.inspect_app_claim(text)', 'EXECUTE'),
  'service runtime may inspect a claim through the exposed wrapper');
select ok(has_function_privilege('service_role', 'atum.redeem_app_claim(uuid,uuid,text,text)', 'EXECUTE'),
  'service runtime may redeem a claim through the exposed wrapper');
select ok(has_function_privilege('service_role', 'atum.linked_app_subject(uuid,uuid)', 'EXECUTE'),
  'service runtime may read a settled pairwise subject');
select ok(not has_function_privilege('authenticated', 'atum.redeem_app_claim(uuid,uuid,text,text)', 'EXECUTE'),
  'browser cannot invoke redemption directly');
select ok(not has_function_privilege('anon', 'atum.inspect_app_claim(text)', 'EXECUTE'),
  'anonymous callers cannot invoke inspection directly');

select ok(not exists (
  select 1 from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname in ('atum', 'atum_private')
    and procedure.proname in (
      'create_app_claim', 'inspect_app_claim', 'redeem_app_claim',
      'revoke_app_claim', 'expire_app_claims', 'linked_app_subject',
      'observe_app_claim_expiry'
    )
    and not coalesce(procedure.proconfig @> array['search_path=""'], false)
), 'all claim authority functions pin an empty search path');
select is((select count(*)::integer from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname = 'atum'
    and procedure.proname in (
      'create_app_claim', 'inspect_app_claim', 'redeem_app_claim',
      'revoke_app_claim', 'expire_app_claims', 'linked_app_subject'
    ) and procedure.prosecdef), 0,
  'exposed claim wrappers retain caller rights');

select is((select count(*)::integer from atum.app_claims), 0,
  'migration starts with no claim');
select is((select count(*)::integer from atum.app_claim_return_uris), 0,
  'migration starts with no registered return uri');

-- Fixtures.
insert into atum.apps (id, slug, display_name, verification_tier)
values ('53000000-0000-4000-8000-000000000010', 'claim-probe', 'Claim Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '53000000-0000-4000-8000-000000000011',
  '53000000-0000-4000-8000-000000000010',
  '1.0.0', 'internal', 2, repeat('a', 64),
  'approved', 'passed', repeat('b', 64)
);
update atum.apps
set active_version_id = '53000000-0000-4000-8000-000000000011', status = 'active'
where id = '53000000-0000-4000-8000-000000000010';

insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
values (
  '53000000-0000-4000-8000-000000000010',
  '53000000-0000-4000-8000-000000000011',
  'https://claim-probe.example.test/linked'
);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('53000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'claim-one@example.test', '', now(), '{}', '{}', now(), now()),
  ('53000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'claim-two@example.test', '', now(), '{}', '{}', now(), now()),
  ('53000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'claim-inactive@example.test', '', now(), '{}', '{}', now(), now());

select set_config('test.m53_member_one', (select membership_id::text
  from atum.ensure_account_membership(
    '53000000-0000-4000-8000-000000000001', decode(repeat('a1', 32), 'hex'), null, 1
  )), true);
select set_config('test.m53_member_two', (select membership_id::text
  from atum.ensure_account_membership(
    '53000000-0000-4000-8000-000000000002', decode(repeat('a2', 32), 'hex'), null, 1
  )), true);

-- claim.create input and authority rules.
select throws_ok(
  $$select atum.create_app_claim(
    '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
    'not-a-valid-pseudonym', 'idem-bad-ref-0001', 600,
    'https://claim-probe.example.test/linked', repeat('c', 64), repeat('d', 64)
  )$$,
  '22023', 'claim_invalid_request',
  'a raw or malformed app account reference is rejected'
);
select throws_ok(
  $$select atum.create_app_claim(
    '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
    repeat('A', 43), 'idem-bad-ttl-0001', 5400,
    'https://claim-probe.example.test/linked', repeat('c', 64), repeat('d', 64)
  )$$,
  '22023', 'claim_invalid_request',
  'a ttl beyond the fifteen minute ceiling is rejected'
);
select throws_ok(
  $$select atum.create_app_claim(
    '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
    repeat('A', 43), 'idem-open-redirect-1', 600,
    'https://claim-probe.example.test.evil.test/linked', repeat('c', 64), repeat('d', 64)
  )$$,
  '22023', 'claim_return_uri_not_allowed',
  'a suffix-extended return uri is not an allowlist match'
);

create temporary table m53_created as
select atum.create_app_claim(
  '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
  repeat('A', 43), 'idem-create-0001', 600,
  'https://claim-probe.example.test/linked', repeat('c', 64), repeat('d', 64)
) as body;
select set_config('test.m53_claim_one',
  (select body ->> 'claim_id' from m53_created), true);

select is((select (body ->> 'replay')::boolean from m53_created), false,
  'a first create is not a replay');
select is(
  (select status from atum.app_claims where id = current_setting('test.m53_claim_one')::uuid),
  'pending', 'a created claim is pending');

select is(
  (select (atum.create_app_claim(
    '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
    repeat('A', 43), 'idem-create-0001', 600,
    'https://claim-probe.example.test/linked', repeat('e', 64), repeat('d', 64)
  ) ->> 'replay')::boolean),
  true, 'an exact create replay is idempotent and mints no second claim');
select is((select count(*)::integer from atum.app_claims), 1,
  'an exact create replay stores no additional claim');
select throws_ok(
  $$select atum.create_app_claim(
    '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
    repeat('A', 43), 'idem-create-0001', 600,
    'https://claim-probe.example.test/linked', repeat('f', 64), repeat('9', 64)
  )$$,
  '23505', 'claim_idempotency_conflict',
  'a reused key with a different request digest is a conflict'
);

-- Replacement terminalizes the predecessor before it becomes observable.
select set_config('test.m53_claim_two', (select atum.create_app_claim(
  '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
  repeat('A', 43), 'idem-create-0002', 600,
  'https://claim-probe.example.test/linked', repeat('1', 64), repeat('2', 64)
) ->> 'claim_id'), true);
select is(
  (select status from atum.app_claims where id = current_setting('test.m53_claim_one')::uuid),
  'superseded', 'a replacement supersedes the previous live claim');
select is(
  (select superseded_by_claim_id from atum.app_claims
   where id = current_setting('test.m53_claim_one')::uuid),
  current_setting('test.m53_claim_two')::uuid,
  'the superseded claim records its replacement');
select is((select count(*)::integer from atum.app_claims where status = 'pending'), 1,
  'only one live pending claim exists for an app account');

-- claim.inspect collapses every non-live state.
select is(atum.inspect_app_claim(repeat('1', 64)) ->> 'claim_id',
  current_setting('test.m53_claim_two'),
  'inspection resolves a live pending claim');
select is(atum.inspect_app_claim(repeat('1', 64)) ->> 'app_slug', 'claim-probe',
  'inspection returns server-owned registry metadata');
select ok(atum.inspect_app_claim(repeat('c', 64)) is null,
  'a superseded claim is indistinguishable from an unknown token');
select ok(atum.inspect_app_claim(repeat('7', 64)) is null,
  'an unknown token digest reveals nothing');
select ok(atum.inspect_app_claim('not-a-digest') is null,
  'a malformed token digest reveals nothing');
select ok(not exists (
  select 1 from jsonb_object_keys(atum.inspect_app_claim(repeat('1', 64))) as key
  where key in ('external_account_ref', 'token_hash', 'return_uri', 'redeemed_user_id')
), 'inspection never echoes claim token or app account material');

-- claim.redeem authority rules.
select throws_ok(
  format($$select atum.redeem_app_claim(
    %L, '53000000-0000-4000-8000-000000000003', 'idem-redeem-inactive', %L
  )$$, current_setting('test.m53_claim_two'), repeat('3', 64)),
  '42501', 'account_membership_inactive',
  'an inactive Atum account cannot redeem a claim'
);
select is((select status from atum.app_claims
  where id = current_setting('test.m53_claim_two')::uuid), 'pending',
  'a failed redemption leaves the claim pending');
select is((select count(*)::integer from atum.app_account_links), 0,
  'a failed redemption creates no link');

create temporary table m53_redeemed as
select atum.redeem_app_claim(
  current_setting('test.m53_claim_two')::uuid,
  '53000000-0000-4000-8000-000000000001',
  'idem-redeem-0001', repeat('3', 64)
) as body;

select is((select (body ->> 'replay')::boolean from m53_redeemed), false,
  'a first redemption is not a replay');
select is((select status from atum.app_claims
  where id = current_setting('test.m53_claim_two')::uuid), 'redeemed',
  'a redeemed claim is terminal');
select is((select count(*)::integer from atum.app_account_links
  where app_id = '53000000-0000-4000-8000-000000000010' and authority_state = 'active'), 1,
  'redemption mints exactly one active link');
select is((select external_account_ref from atum.app_account_links
  where app_id = '53000000-0000-4000-8000-000000000010'), repeat('A', 43),
  'the link binds the app-provided pseudonym, not an Atum identifier');
select matches((select body ->> 'pairwise_subject' from m53_redeemed),
  '^ps_[A-Za-z0-9_-]{43}$',
  'redemption returns the app-scoped pairwise subject');

-- The lifecycle event is enqueued, never delivered synchronously.
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox
  where claim_id = current_setting('test.m53_claim_two')::uuid), 1,
  'redemption enqueues exactly one lifecycle event');
select is((select delivered_at from atum.app_claim_lifecycle_outbox
  where claim_id = current_setting('test.m53_claim_two')::uuid), null,
  'the lifecycle event is undelivered at commit');
select is((select payload ->> 'external_account_ref_hash' from atum.app_claim_lifecycle_outbox
  where claim_id = current_setting('test.m53_claim_two')::uuid), repeat('A', 43),
  'the lifecycle payload echoes only the app-owned pseudonym');
select ok((select payload from atum.app_claim_lifecycle_outbox
  where claim_id = current_setting('test.m53_claim_two')::uuid) ? 'pairwise_subject',
  'the lifecycle payload carries the pairwise subject');
select ok(not (select payload from atum.app_claim_lifecycle_outbox
  where claim_id = current_setting('test.m53_claim_two')::uuid) ? 'user_id',
  'the lifecycle payload carries no Atum user id');

-- Replay and cross-user theft.
select is((select (atum.redeem_app_claim(
    current_setting('test.m53_claim_two')::uuid,
    '53000000-0000-4000-8000-000000000001',
    'idem-redeem-0001', repeat('3', 64)
  ) ->> 'replay')::boolean), true,
  'same-user redemption replay returns the original result');
select is((select count(*)::integer from atum.app_account_links), 1,
  'redemption replay mints no second link');
select throws_ok(
  format($$select atum.redeem_app_claim(
    %L, '53000000-0000-4000-8000-000000000002', 'idem-redeem-theft', %L
  )$$, current_setting('test.m53_claim_two'), repeat('4', 64)),
  '23505', 'claim_already_redeemed',
  'another Atum user cannot redeem a spent claim'
);
select throws_ok(
  format($$select atum.revoke_app_claim(
    '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
    %L, 'idem-revoke-late', %L, 'user_cancelled'
  )$$, current_setting('test.m53_claim_two'), repeat('5', 64)),
  '23505', 'claim_already_redeemed',
  'a redeemed claim cannot be revoked afterwards'
);

-- A second app-local account cannot silently merge onto the same Atum user.
select set_config('test.m53_claim_three', (select atum.create_app_claim(
  '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
  repeat('B', 43), 'idem-create-0003', 600,
  'https://claim-probe.example.test/linked', repeat('8', 64), repeat('9', 64)
) ->> 'claim_id'), true);
select throws_ok(
  format($$select atum.redeem_app_claim(
    %L, '53000000-0000-4000-8000-000000000001', 'idem-redeem-second', %L
  )$$, current_setting('test.m53_claim_three'), repeat('6', 64)),
  '23505', 'installation_link_conflict',
  'one Atum user cannot silently merge two local accounts in one app'
);

-- Revocation and expiry.
select set_config('test.m53_claim_four', (select atum.create_app_claim(
  '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
  repeat('C', 43), 'idem-create-0004', 600,
  'https://claim-probe.example.test/linked', repeat('b', 64), repeat('7', 64)
) ->> 'claim_id'), true);
select ok((select atum.revoke_app_claim(
    '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
    current_setting('test.m53_claim_four')::uuid, 'idem-revoke-0001',
    repeat('7', 64), 'user_cancelled'
  ) ->> 'revoked_at') is not null,
  'a pending claim can be revoked by its issuer');
select is((select status from atum.app_claims
  where id = current_setting('test.m53_claim_four')::uuid), 'revoked',
  'a revoked claim is terminal');
select is((select atum.revoke_app_claim(
    '53000000-0000-4000-8000-000000000010', '53000000-0000-4000-8000-000000000011',
    current_setting('test.m53_claim_four')::uuid, 'idem-revoke-0001',
    repeat('7', 64), 'user_cancelled'
  ) ->> 'claim_id'), current_setting('test.m53_claim_four'),
  'an exact revoke replay returns the original revocation');
select ok(atum.inspect_app_claim(repeat('b', 64)) is null,
  'a revoked claim is indistinguishable from an unknown token');

update atum.app_claims set expires_at = clock_timestamp() - interval '1 second'
where id = current_setting('test.m53_claim_three')::uuid;
select ok(atum.inspect_app_claim(repeat('8', 64)) is null,
  'a claim past its ttl is not inspectable');
select is((select status from atum.app_claims
  where id = current_setting('test.m53_claim_three')::uuid), 'expired',
  'expiry is observed synchronously, not only by the sweeper');
select is(atum.expire_app_claims(50), 0,
  'the bounded sweeper finds nothing left to expire');
select throws_ok(
  $$select atum.expire_app_claims(100000)$$,
  '22023', 'claim_invalid_request',
  'the sweeper refuses an unbounded batch'
);

-- The settled link is readable as a pairwise subject, and only as one.
select is(
  atum.linked_app_subject(
    '53000000-0000-4000-8000-000000000001', '53000000-0000-4000-8000-000000000010'
  ) ->> 'subject_id',
  (select body ->> 'pairwise_subject' from m53_redeemed),
  'a settled link projects the same pairwise subject the claim returned');
select ok(atum.linked_app_subject(
    '53000000-0000-4000-8000-000000000002', '53000000-0000-4000-8000-000000000010'
  ) is null,
  'an unlinked Atum user projects no app subject');
select ok(not exists (
  select 1 from jsonb_object_keys(atum.linked_app_subject(
    '53000000-0000-4000-8000-000000000001', '53000000-0000-4000-8000-000000000010'
  )) as key
  where key in ('external_account_ref', 'user_id', 'email')
), 'the projection exposes no app account reference or Atum identifier');

select * from finish();
rollback;
