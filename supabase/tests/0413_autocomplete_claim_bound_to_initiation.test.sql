-- Audit lead claims/autocomplete_app_claim/silent-redeem-not-bound-to-provider-attempt.
-- A claim minted BEFORE the member's own initiation was bound cannot have come
-- from that initiation, so it must never be redeemed silently with it.
begin;

create extension if not exists pgtap with schema extensions;
select plan(10);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('41300000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'victim-413@example.test', '', now(), '{}', '{}', now(), now()),
  ('41300000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'victim-413b@example.test', '', now(), '{}', '{}', now(), now());
select atum.ensure_account_membership(
  '41300000-0000-4000-8000-000000000001', decode(repeat('41', 32), 'hex'), null, 1);
select atum.ensure_account_membership(
  '41300000-0000-4000-8000-000000000002', decode(repeat('42', 32), 'hex'), null, 1);

insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '41300000-0000-4000-8000-000000000010', '00000000-0000-4000-8000-000000000002',
  '413.0.0', 'internal', 2, repeat('c', 64), 'approved', 'passed', repeat('d', 64));
update atum.apps set active_version_id = '41300000-0000-4000-8000-000000000010',
  link_initiation_policy = 'optional'
where id = '00000000-0000-4000-8000-000000000002';
insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri) values (
  '00000000-0000-4000-8000-000000000002',
  '41300000-0000-4000-8000-000000000010', 'https://moon.example.test/atum/linked');

-- The attacker's own app-X account claim is minted first and kept unredeemed.
select set_config('test.m413_stockpiled', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002', '41300000-0000-4000-8000-000000000010',
  repeat('A', 43), 'm413-claim-create-0001', 600, 'https://moon.example.test/atum/linked',
  repeat('a', 64), repeat('b', 64)) ->> 'claim_id'), true);

-- The victim then starts their own connect and binds it.
select set_config('test.m413_init', (atum.issue_app_link_initiation(
  '41300000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'browser', repeat('1', 64), 120, 1800) ->> 'initiation_id'), true);
select atum.bind_app_link_initiation(repeat('1', 64));

select throws_ok(
  format($$select atum.autocomplete_app_claim(%L, '41300000-0000-4000-8000-000000000001',
    'redeem-m413-0001', %L, %L, 600)$$,
    current_setting('test.m413_stockpiled'), repeat('e', 64), current_setting('test.m413_init')),
  '42501', 'link_initiation_not_eligible',
  'a claim minted before the initiation was bound cannot redeem silently with it');
select is((select status from atum.app_claims where id = current_setting('test.m413_stockpiled')::uuid),
  'pending', 'the refused substituted claim stays pending (no link, no redemption)');
select is((select count(*) from atum.app_account_links l
  join atum.app_installations i on i.id = l.installation_id
  where i.user_id = '41300000-0000-4000-8000-000000000001'), 0::bigint,
  'the refusal created no app account link for the victim');
select is((select state from atum.app_link_initiations where id = current_setting('test.m413_init')::uuid),
  'bound', 'the refusal leaves the member''s own initiation bound and usable');

-- Legitimate flow: the provider mints the claim after the member's own bind.
select set_config('test.m413_own', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002', '41300000-0000-4000-8000-000000000010',
  repeat('B', 43), 'm413-claim-create-0002', 600, 'https://moon.example.test/atum/linked',
  repeat('2', 64), repeat('3', 64)) ->> 'claim_id'), true);
select lives_ok(
  format($$select atum.autocomplete_app_claim(%L, '41300000-0000-4000-8000-000000000001',
    'redeem-m413-0002', %L, %L, 600)$$,
    current_setting('test.m413_own'), repeat('4', 64), current_setting('test.m413_init')),
  'the member''s own claim, minted after the bind, still redeems silently');
select is((select status from atum.app_claims where id = current_setting('test.m413_own')::uuid),
  'redeemed', 'the legitimate claim is redeemed');
select is((select state from atum.app_link_initiations where id = current_setting('test.m413_init')::uuid),
  'consumed', 'the legitimate claim consumes the initiation');

-- A second member (desktop origin): refusal, then the unchanged explicit-confirmation path.
select set_config('test.m413_init2', (atum.issue_app_link_initiation(
  '41300000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
  'desktop', repeat('5', 64), 120, 1800) ->> 'initiation_id'), true);
select atum.bind_app_link_initiation(repeat('5', 64));
select throws_ok(
  format($$select atum.autocomplete_app_claim(%L, '41300000-0000-4000-8000-000000000002',
    'redeem-m413-0001b', %L, %L, 600)$$,
    current_setting('test.m413_stockpiled'), repeat('6', 64), current_setting('test.m413_init2')),
  '42501', 'link_initiation_not_eligible',
  'the same applies to desktop-origin initiations');
select ok(not exists(select 1 from atum.app_link_initiations
  where id = current_setting('test.m413_init2')::uuid and state = 'consumed'),
  'the desktop initiation is not consumed by the refused substitution');
select lives_ok(
  format($$select atum.redeem_app_claim(%L, '41300000-0000-4000-8000-000000000002',
    'redeem-m413-manual', %L, %L)$$,
    current_setting('test.m413_stockpiled'), repeat('7', 64), current_setting('test.m413_init2')),
  'explicit confirmation of a pending claim is unchanged (the member sees and clicks Connect)');

select * from finish();
rollback;
