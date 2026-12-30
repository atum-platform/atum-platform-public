begin;

create extension if not exists pgtap with schema extensions;
select plan(37);

select has_table('atum', 'app_link_initiations', 'link initiations have a server-owned ledger');
select has_column('atum', 'apps', 'link_initiation_policy', 'apps choose an explicit enforcement policy');
select has_function('atum', 'issue_app_link_initiation', array['uuid','uuid','text','text','integer','integer'],
  'service runtime can issue a bounded initiation');
select has_function('atum', 'bind_app_link_initiation', array['text'],
  'the Atum bounce can consume a raw-ticket hash');
select has_function('atum', 'redeem_app_claim', array['uuid','uuid','text','text','uuid'],
  'claim redemption accepts an initiation precondition');
select ok(has_function_privilege('service_role',
  'atum.issue_app_link_initiation(uuid,uuid,text,text,integer,integer)', 'EXECUTE'),
  'service runtime may issue initiations');
select ok(not has_function_privilege('authenticated',
  'atum.issue_app_link_initiation(uuid,uuid,text,text,integer,integer)', 'EXECUTE'),
  'browser users cannot issue initiations directly');
select ok(not has_table_privilege('service_role', 'atum.app_link_initiations', 'SELECT'),
  'service runtime has RPC authority but no raw-ledger reads');
select ok(not has_function_privilege('authenticated',
  'atum_private.cancel_initiations_after_link_unlink()', 'EXECUTE'),
  'browser users cannot invoke the unlink trigger authority');
select ok(not has_function_privilege('authenticated',
  'atum_private.cancel_initiations_after_membership_change()', 'EXECUTE'),
  'browser users cannot invoke the membership trigger authority');
select is((select link_initiation_policy from atum.apps where slug = 'moon'), 'optional',
  'the migration does not activate enforcement');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('60000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'init-one@example.test', '', now(), '{}', '{}', now(), now()),
  ('60000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'init-two@example.test', '', now(), '{}', '{}', now(), now());
select atum.ensure_account_membership(
  '60000000-0000-4000-8000-000000000001', decode(repeat('61', 32), 'hex'), null, 1
);
select atum.ensure_account_membership(
  '60000000-0000-4000-8000-000000000002', decode(repeat('62', 32), 'hex'), null, 1
);

select set_config('test.m60_first', (atum.issue_app_link_initiation(
  '60000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'desktop', repeat('a', 64), 120, 1800
) ->> 'initiation_id'), true);
select ok(current_setting('test.m60_first')::uuid is not null, 'desktop start mints an opaque initiation id');
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m60_first')::uuid), 'issued', 'new initiation is issued');
select is((select ticket_hash from atum.app_link_initiations
  where id = current_setting('test.m60_first')::uuid), repeat('a', 64), 'only the ticket hash is stored');

select is((atum.bind_app_link_initiation(repeat('a', 64)) ->> 'user_id')::uuid,
  '60000000-0000-4000-8000-000000000001'::uuid, 'bounce recovers only server-owned binding identity');
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m60_first')::uuid), 'bound', 'binding is a one-way state transition');
select is((select ticket_hash from atum.app_link_initiations
  where id = current_setting('test.m60_first')::uuid), null::text, 'binding destroys the ticket hash');
select is(atum.bind_app_link_initiation(repeat('a', 64)), null::jsonb, 'the same ticket cannot be replayed');

select set_config('test.m60_second', (atum.issue_app_link_initiation(
  '60000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'desktop', repeat('b', 64), 120, 1800
) ->> 'initiation_id'), true);
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m60_first')::uuid), 'superseded', 'a newer start invalidates the prior binding');
select is((select count(*)::integer from atum.app_link_initiations
  where user_id = '60000000-0000-4000-8000-000000000001' and state in ('issued','bound')), 1,
  'there is at most one live initiation per user and app');

select is((atum.bind_app_link_initiation(repeat('b', 64)) ->> 'initiation_id')::uuid,
  current_setting('test.m60_second')::uuid, 'the successor ticket binds once');
select throws_ok(
  format($$select atum_private.consume_app_link_initiation(
    %L, '60000000-0000-4000-8000-000000000002',
    '00000000-0000-4000-8000-000000000002', '60000000-0000-4000-8000-000000000099'
  )$$, current_setting('test.m60_second')),
  '42501', 'link_initiation_account_mismatch',
  'a different Atum account cannot inherit the initiation'
);
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m60_second')::uuid), 'bound', 'account mismatch has no state side effect');

select is(atum.configure_app_link_initiation_policy(
  '00000000-0000-4000-8000-000000000002', 'required'), true,
  'an operator can explicitly require initiation after rollout evidence');
select is((select link_initiation_policy from atum.apps where slug = 'moon'), 'required',
  'required policy is durable server state');

insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '60000000-0000-4000-8000-000000000010', '00000000-0000-4000-8000-000000000002',
  '60.0.0', 'internal', 2, repeat('c', 64), 'approved', 'passed', repeat('d', 64)
);
update atum.apps set active_version_id = '60000000-0000-4000-8000-000000000010'
where id = '00000000-0000-4000-8000-000000000002';
insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri) values (
  '00000000-0000-4000-8000-000000000002',
  '60000000-0000-4000-8000-000000000010', 'https://moon.example.test/atum/linked'
);
select set_config('test.m60_claim', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002',
  '60000000-0000-4000-8000-000000000010', repeat('C', 43),
  'm60-claim-create-0001', 600, 'https://moon.example.test/atum/linked',
  repeat('e', 64), repeat('f', 64)
) ->> 'claim_id'), true);
select throws_ok(
  format($$select atum.redeem_app_claim(
    %L, '60000000-0000-4000-8000-000000000001',
    'm60-claim-redeem-0001', %L
  )$$, current_setting('test.m60_claim'), repeat('1', 64)),
  '42501', 'link_initiation_required',
  'required policy rejects an otherwise valid standalone claim'
);
select is((select status from atum.app_claims where id = current_setting('test.m60_claim')::uuid),
  'pending', 'missing initiation leaves claim authority untouched');
select is((select count(*)::integer from atum.app_account_links), 0,
  'missing initiation creates no durable link');
select set_config('test.m60_foreign', (atum.issue_app_link_initiation(
  '60000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
  'browser', repeat('4', 64), 120, 1800
) ->> 'initiation_id'), true);
select set_config('test.m60_foreign_bound', (atum.bind_app_link_initiation(repeat('4', 64))
  ->> 'initiation_id'), true);
select throws_ok(
  format($$select atum.redeem_app_claim(
    %L, '60000000-0000-4000-8000-000000000001',
    'm60-claim-redeem-foreign', %L, %L
  )$$, current_setting('test.m60_claim'), repeat('2', 64), current_setting('test.m60_foreign')),
  '42501', 'link_initiation_account_mismatch',
  'a foreign-account initiation aborts the complete redemption transaction'
);
select is((select status from atum.app_claims where id = current_setting('test.m60_claim')::uuid),
  'pending', 'foreign-account rollback leaves the provider claim pending');
select is((select count(*)::integer from atum.app_account_links), 0,
  'foreign-account rollback creates no durable link');
create temporary table m60_redeemed as select atum.redeem_app_claim(
  current_setting('test.m60_claim')::uuid,
  '60000000-0000-4000-8000-000000000001', 'm60-claim-redeem-0001', repeat('1', 64),
  current_setting('test.m60_second')::uuid
) as body;
select is((select (body ->> 'replay')::boolean from m60_redeemed), false,
  'the bound initiation permits the first provider-claim redemption');
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m60_second')::uuid), 'consumed',
  'claim authority and initiation consumption commit together');
select is((atum.redeem_app_claim(
  current_setting('test.m60_claim')::uuid,
  '60000000-0000-4000-8000-000000000001', 'm60-claim-redeem-0001', repeat('1', 64)
) ->> 'replay')::boolean, true,
  'same-user replay does not require an expired browser initiation');

select set_config('test.m60_third', (atum.issue_app_link_initiation(
  '60000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'browser', repeat('3', 64), 120, 1800
) ->> 'initiation_id'), true);
select is(atum_private.cancel_app_link_initiations(
  '60000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002', 'test_cancel'), 1,
  'lifecycle cancellation terminates live initiation state');
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m60_third')::uuid), 'cancelled', 'cancelled initiation is terminal');
select is(atum_private.cancel_app_link_initiations(
  '60000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002', 'test_cancel'), 0,
  'cancellation is idempotent');

select * from finish();
rollback;
