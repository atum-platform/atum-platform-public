begin;

create extension if not exists pgtap with schema extensions;
select plan(15);

select has_function('atum_private', 'redeemed_app_claim_return_uri', array['uuid','uuid'],
  'private authority projects a redeemed claim return uri');
select has_function('atum', 'redeemed_app_claim_return_uri', array['uuid','uuid'],
  'service wrapper exposes the return projection');
select ok(has_function_privilege('service_role',
  'atum.redeemed_app_claim_return_uri(uuid,uuid)', 'EXECUTE'),
  'service runtime may resolve a redeemed return target');
select ok(not has_function_privilege('authenticated',
  'atum.redeemed_app_claim_return_uri(uuid,uuid)', 'EXECUTE'),
  'authenticated browsers cannot invoke the projection directly');
select ok(not has_function_privilege('anon',
  'atum.redeemed_app_claim_return_uri(uuid,uuid)', 'EXECUTE'),
  'anonymous browsers cannot invoke the projection directly');
select ok(not exists (
  select 1 from pg_proc procedure
  join pg_namespace namespace on namespace.oid = procedure.pronamespace
  where namespace.nspname in ('atum', 'atum_private')
    and procedure.proname = 'redeemed_app_claim_return_uri'
    and not coalesce(procedure.proconfig @> array['search_path=""'], false)
), 'both return projection functions pin an empty search path');
select ok(atum.redeemed_app_claim_return_uri(null, null) is null,
  'missing authority resolves to no target');

insert into atum.apps (id, slug, display_name, verification_tier)
values ('59000000-0000-4000-8000-000000000010', 'return-probe', 'Return Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '59000000-0000-4000-8000-000000000011',
  '59000000-0000-4000-8000-000000000010',
  '1.0.0', 'internal', 2, repeat('a', 64),
  'approved', 'passed', repeat('b', 64)
);
update atum.apps
set active_version_id = '59000000-0000-4000-8000-000000000011', status = 'active'
where id = '59000000-0000-4000-8000-000000000010';
insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
values (
  '59000000-0000-4000-8000-000000000010',
  '59000000-0000-4000-8000-000000000011',
  'https://return-probe.example.test/linked?source=atum'
);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('59000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'return-one@example.test', '', now(), '{}', '{}', now(), now()),
  ('59000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'return-two@example.test', '', now(), '{}', '{}', now(), now());
select atum.ensure_account_membership(
  '59000000-0000-4000-8000-000000000001', decode(repeat('a1', 32), 'hex'), null, 1
);
select atum.ensure_account_membership(
  '59000000-0000-4000-8000-000000000002', decode(repeat('a2', 32), 'hex'), null, 1
);

select set_config('test.m59_claim', (select atum.create_app_claim(
  '59000000-0000-4000-8000-000000000010',
  '59000000-0000-4000-8000-000000000011',
  repeat('R', 43), 'idem-return-create-0001', 600,
  'https://return-probe.example.test/linked?source=atum',
  repeat('c', 64), repeat('d', 64)
) ->> 'claim_id'), true);

select ok(atum.redeemed_app_claim_return_uri(
  current_setting('test.m59_claim')::uuid,
  '59000000-0000-4000-8000-000000000001'
) is null, 'a pending claim grants no return target');

select atum.redeem_app_claim(
  current_setting('test.m59_claim')::uuid,
  '59000000-0000-4000-8000-000000000001',
  'idem-return-redeem-0001', repeat('e', 64)
);

create temporary table m59_counts as select
  (select count(*) from atum.app_claims) as claims,
  (select count(*) from atum.app_account_links) as links,
  (select count(*) from atum.app_claim_lifecycle_outbox) as outbox;

select is(atum.redeemed_app_claim_return_uri(
  current_setting('test.m59_claim')::uuid,
  '59000000-0000-4000-8000-000000000001'
), 'https://return-probe.example.test/linked?source=atum',
  'the redeeming user receives the exact registered string');
select ok(atum.redeemed_app_claim_return_uri(
  current_setting('test.m59_claim')::uuid,
  '59000000-0000-4000-8000-000000000002'
) is null, 'another Atum user receives no target');
select is((select count(*) from atum.app_claims), (select claims from m59_counts),
  'return projection writes no claim state');
select is((select count(*) from atum.app_account_links), (select links from m59_counts),
  'return projection writes no link state');
select is((select count(*) from atum.app_claim_lifecycle_outbox), (select outbox from m59_counts),
  'return projection writes no lifecycle state');

delete from atum.app_claim_return_uris
where app_version_id = '59000000-0000-4000-8000-000000000011';
select ok(atum.redeemed_app_claim_return_uri(
  current_setting('test.m59_claim')::uuid,
  '59000000-0000-4000-8000-000000000001'
) is null, 'a deregistered URI grants no return target');

insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
values (
  '59000000-0000-4000-8000-000000000010',
  '59000000-0000-4000-8000-000000000011',
  'https://return-probe.example.test/linked?source=atum'
);
update atum.apps set status = 'disabled'
where id = '59000000-0000-4000-8000-000000000010';
select ok(atum.redeemed_app_claim_return_uri(
  current_setting('test.m59_claim')::uuid,
  '59000000-0000-4000-8000-000000000001'
) is null, 'a disabled app grants no return target');

select * from finish();
rollback;
