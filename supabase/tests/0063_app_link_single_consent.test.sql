begin;

create extension if not exists pgtap with schema extensions;
select plan(22);

select has_column('atum', 'app_link_initiations', 'consent_source',
  'consumed initiation records retain consent provenance');
select has_function('atum', 'autocomplete_app_claim', array['uuid','uuid','text','text','uuid','integer'],
  'service runtime exposes an atomic desktop auto-connect authority');
select ok(has_function_privilege('service_role',
  'atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)', 'EXECUTE'),
  'service runtime may invoke automatic completion');
select ok(not has_function_privilege('authenticated',
  'atum.autocomplete_app_claim(uuid,uuid,text,text,uuid,integer)', 'EXECUTE'),
  'browser users cannot invoke automatic completion directly');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values
  ('63000000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'single-one@example.test', '', now(), '{}', '{}', now(), now()),
  ('63000000-0000-4000-8000-000000000002', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'single-two@example.test', '', now(), '{}', '{}', now(), now()),
  ('63000000-0000-4000-8000-000000000003', '00000000-0000-0000-0000-000000000000',
   'authenticated', 'authenticated', 'single-three@example.test', '', now(), '{}', '{}', now(), now());
select atum.ensure_account_membership(
  '63000000-0000-4000-8000-000000000001', decode(repeat('71', 32), 'hex'), null, 1
);
select atum.ensure_account_membership(
  '63000000-0000-4000-8000-000000000002', decode(repeat('72', 32), 'hex'), null, 1
);
select atum.ensure_account_membership(
  '63000000-0000-4000-8000-000000000003', decode(repeat('73', 32), 'hex'), null, 1
);

insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '63000000-0000-4000-8000-000000000010', '00000000-0000-4000-8000-000000000002',
  '63.0.0', 'internal', 2, repeat('c', 64), 'approved', 'passed', repeat('d', 64)
);
update atum.apps set active_version_id = '63000000-0000-4000-8000-000000000010',
  link_initiation_policy = 'optional'
where id = '00000000-0000-4000-8000-000000000002';
insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri) values (
  '00000000-0000-4000-8000-000000000002',
  '63000000-0000-4000-8000-000000000010', 'https://moon.example.test/atum/linked'
);

select set_config('test.m63_desktop', (atum.issue_app_link_initiation(
  '63000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000002',
  'desktop', repeat('1', 64), 120, 1800
) ->> 'initiation_id'), true);
select atum.bind_app_link_initiation(repeat('1', 64));
select set_config('test.m63_claim_one', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002',
  '63000000-0000-4000-8000-000000000010', repeat('A', 43),
  'm63-claim-create-0001', 600, 'https://moon.example.test/atum/linked',
  repeat('a', 64), repeat('b', 64)
) ->> 'claim_id'), true);
create temporary table m63_auto as select atum.autocomplete_app_claim(
  current_setting('test.m63_claim_one')::uuid,
  '63000000-0000-4000-8000-000000000001', 'redeem-m63-auto-0001', repeat('e', 64),
  current_setting('test.m63_desktop')::uuid, 600
) as body;
select is((select body ->> 'replay' from m63_auto), 'false',
  'fresh desktop initiation auto-connects on first redemption');
select is((select status from atum.app_claims where id = current_setting('test.m63_claim_one')::uuid),
  'redeemed', 'automatic completion redeems the provider claim');
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m63_desktop')::uuid), 'consumed',
  'automatic claim redemption consumes the initiation atomically');
select is((select consent_source from atum.app_link_initiations
  where id = current_setting('test.m63_desktop')::uuid), 'desktop_initiation',
  'automatic completion records desktop initiation as consent provenance');
select is((atum.autocomplete_app_claim(
  current_setting('test.m63_claim_one')::uuid,
  '63000000-0000-4000-8000-000000000001', 'redeem-m63-auto-0001', repeat('e', 64),
  current_setting('test.m63_desktop')::uuid, 600
) ->> 'replay'), 'true', 'same-user automatic replay is idempotent');

select set_config('test.m63_browser', (atum.issue_app_link_initiation(
  '63000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
  'browser', repeat('2', 64), 120, 1800
) ->> 'initiation_id'), true);
select atum.bind_app_link_initiation(repeat('2', 64));
select set_config('test.m63_claim_two', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002',
  '63000000-0000-4000-8000-000000000010', repeat('B', 43),
  'm63-claim-create-0002', 600, 'https://moon.example.test/atum/linked',
  repeat('2', 64), repeat('3', 64)
) ->> 'claim_id'), true);
select lives_ok(
  format($$select atum.autocomplete_app_claim(
    %L, '63000000-0000-4000-8000-000000000002',
    'redeem-m63-auto-0002', %L, %L, 600
  )$$, current_setting('test.m63_claim_two'), repeat('4', 64), current_setting('test.m63_browser')),
  'a fresh browser-origin initiation carries provider consent through completion'
);
select is((select status from atum.app_claims where id = current_setting('test.m63_claim_two')::uuid),
  'redeemed', 'eligible browser automatic completion redeems the claim');
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m63_browser')::uuid), 'consumed',
  'browser automatic completion consumes the bound initiation');
select is((select consent_source from atum.app_link_initiations
  where id = current_setting('test.m63_browser')::uuid), 'provider_authorization',
  'browser automatic completion records provider authorization provenance');

select set_config('test.m63_stale', (atum.issue_app_link_initiation(
  '63000000-0000-4000-8000-000000000003', '00000000-0000-4000-8000-000000000002',
  'browser', repeat('3', 64), 120, 1800
) ->> 'initiation_id'), true);
select atum.bind_app_link_initiation(repeat('3', 64));
update atum.app_link_initiations set bound_at = clock_timestamp() - interval '11 minutes'
where id = current_setting('test.m63_stale')::uuid;
select set_config('test.m63_claim_three', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002',
  '63000000-0000-4000-8000-000000000010', repeat('C', 43),
  'm63-claim-create-0003', 600, 'https://moon.example.test/atum/linked',
  repeat('6', 64), repeat('7', 64)
) ->> 'claim_id'), true);
select throws_ok(
  format($$select atum.autocomplete_app_claim(
    %L, '63000000-0000-4000-8000-000000000003',
    'redeem-m63-auto-0003', %L, %L, 600
  )$$, current_setting('test.m63_claim_three'), repeat('8', 64), current_setting('test.m63_stale')),
  '42501', 'link_initiation_not_eligible',
  'a browser initiation outside the silent window cannot auto-connect'
);
select is((select status from atum.app_claims where id = current_setting('test.m63_claim_three')::uuid),
  'pending', 'silent-window refusal has no claim or link side effect');
select lives_ok(
  format($$select atum.redeem_app_claim(
    %L, '63000000-0000-4000-8000-000000000003',
    'redeem-m63-manual-0003', %L, %L
  )$$, current_setting('test.m63_claim_three'), repeat('9', 64), current_setting('test.m63_stale')),
  'the still-live binding remains usable after explicit confirmation'
);
select is((select consent_source from atum.app_link_initiations
  where id = current_setting('test.m63_stale')::uuid), 'user_confirmation',
  'silent-window fallback records explicit confirmation');

select set_config('test.m63_foreign', (atum.issue_app_link_initiation(
  '63000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
  'browser', repeat('4', 64), 120, 1800
) ->> 'initiation_id'), true);
select atum.bind_app_link_initiation(repeat('4', 64));
select set_config('test.m63_claim_four', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002',
  '63000000-0000-4000-8000-000000000010', repeat('D', 43),
  'm63-claim-create-0004', 600, 'https://moon.example.test/atum/linked',
  repeat('b', 64), repeat('c', 64)
) ->> 'claim_id'), true);
select throws_ok(
  format($$select atum.autocomplete_app_claim(
    %L, '63000000-0000-4000-8000-000000000003',
    'redeem-m63-foreign-0001', %L, %L, 600
  )$$, current_setting('test.m63_claim_four'), repeat('a', 64), current_setting('test.m63_foreign')),
  '42501', 'link_initiation_not_eligible',
  'a browser initiation for another Atum account cannot auto-connect'
);
select is((select count(*)::integer from atum.app_link_initiations
  where consent_source = 'desktop_initiation'), 1,
  'only the eligible desktop path records automatic consent provenance');

select set_config('test.m63_app_mismatch', (atum.issue_app_link_initiation(
  '63000000-0000-4000-8000-000000000001', '00000000-0000-4000-8000-000000000003',
  'desktop', repeat('5', 64), 120, 1800
) ->> 'initiation_id'), true);
select atum.bind_app_link_initiation(repeat('5', 64));
select set_config('test.m63_claim_five', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002',
  '63000000-0000-4000-8000-000000000010', repeat('E', 43),
  'm63-claim-create-0005', 600, 'https://moon.example.test/atum/linked',
  repeat('d', 64), repeat('e', 64)
) ->> 'claim_id'), true);
select throws_ok(
  format($$select atum.autocomplete_app_claim(
    %L, '63000000-0000-4000-8000-000000000001',
    'redeem-m63-mismatch-0001', %L, %L, 600
  )$$, current_setting('test.m63_claim_five'), repeat('f', 64), current_setting('test.m63_app_mismatch')),
  '42501', 'link_initiation_not_eligible',
  'a desktop initiation for another app cannot auto-connect the claim'
);

select set_config('test.m63_superseded', (atum.issue_app_link_initiation(
  '63000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
  'desktop', repeat('6', 64), 120, 1800
) ->> 'initiation_id'), true);
select atum.bind_app_link_initiation(repeat('6', 64));
select atum.issue_app_link_initiation(
  '63000000-0000-4000-8000-000000000002', '00000000-0000-4000-8000-000000000002',
  'desktop', repeat('7', 64), 120, 1800
);
select set_config('test.m63_claim_six', (atum.create_app_claim(
  '00000000-0000-4000-8000-000000000002',
  '63000000-0000-4000-8000-000000000010', repeat('F', 43),
  'm63-claim-create-0006', 600, 'https://moon.example.test/atum/linked',
  repeat('0', 64), repeat('1', 64)
) ->> 'claim_id'), true);
select throws_ok(
  format($$select atum.autocomplete_app_claim(
    %L, '63000000-0000-4000-8000-000000000002',
    'redeem-m63-superseded-0001', %L, %L, 600
  )$$, current_setting('test.m63_claim_six'), repeat('2', 64), current_setting('test.m63_superseded')),
  '42501', 'link_initiation_not_eligible',
  'a superseded desktop initiation cannot auto-connect'
);

select throws_ok(
  $$update atum.app_link_initiations
    set consent_source = null
    where id = current_setting('test.m63_desktop')::uuid$$,
  '23514', null,
  'a consumed initiation cannot lose its consent provenance'
);

select * from finish();
rollback;
