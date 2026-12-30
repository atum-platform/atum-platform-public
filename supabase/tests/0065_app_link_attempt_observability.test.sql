begin;

create extension if not exists pgtap with schema extensions;
select plan(43);

select has_column('atum', 'app_link_initiations', 'provider_attempt_hash',
  'the provider attempt is retained only as a digest');
select has_column('atum', 'app_link_initiations', 'expired_at',
  'expiry observation has a server timestamp');
select has_column('atum', 'app_link_initiations', 'expiry_reason',
  'expiry observation has a typed reason');
select has_function('atum', 'issue_app_link_initiation_v2',
  array['uuid','uuid','text','text','text','integer','integer'],
  'v2 issuance accepts a distinct provider-attempt digest');
select has_function('atum', 'bind_app_link_initiation_v2', array['text','text'],
  'v2 binding requires both ticket and attempt digests');
select has_function('atum', 'expire_app_link_initiations_v2', array['integer'],
  'the scheduled expiry sweep returns typed aggregate evidence');
select has_function('atum', 'app_link_initiation_status', array['uuid','uuid'],
  'the desktop can read sanitized browser-step state');
select ok(has_function_privilege('service_role',
  'atum.issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer)', 'EXECUTE'),
  'service runtime may issue correlated attempts');
select ok(has_function_privilege('service_role',
  'atum.bind_app_link_initiation_v2(text,text)', 'EXECUTE'),
  'service runtime may bind correlated attempts');
select ok(has_function_privilege('service_role',
  'atum.expire_app_link_initiations_v2(integer)', 'EXECUTE'),
  'service runtime may run bounded expiry maintenance');
select ok(has_function_privilege('service_role',
  'atum.app_link_initiation_status(uuid,uuid)', 'EXECUTE'),
  'service runtime may read sanitized attempt state');
select ok(not has_function_privilege('authenticated',
  'atum.issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer)', 'EXECUTE'),
  'browser users cannot mint attempts directly');
select ok(not has_function_privilege('authenticated',
  'atum.bind_app_link_initiation_v2(text,text)', 'EXECUTE'),
  'browser users cannot bind attempts directly');
select ok(not has_function_privilege('authenticated',
  'atum.expire_app_link_initiations_v2(integer)', 'EXECUTE'),
  'browser users cannot invoke maintenance');
select ok(not has_function_privilege('authenticated',
  'atum.app_link_initiation_status(uuid,uuid)', 'EXECUTE'),
  'browser users cannot query another account attempt');
select ok(not has_function_privilege('anon',
  'atum.issue_app_link_initiation_v2(uuid,uuid,text,text,text,integer,integer)', 'EXECUTE'),
  'anonymous callers cannot mint attempts');
select ok(not has_function_privilege('anon',
  'atum.bind_app_link_initiation_v2(text,text)', 'EXECUTE'),
  'anonymous callers cannot bind attempts');
select ok(not has_function_privilege('anon',
  'atum.expire_app_link_initiations_v2(integer)', 'EXECUTE'),
  'anonymous callers cannot invoke maintenance');
select ok(not has_function_privilege('anon',
  'atum.app_link_initiation_status(uuid,uuid)', 'EXECUTE'),
  'anonymous callers cannot query attempt state');
select ok(not has_table_privilege('service_role', 'atum.app_link_initiations', 'SELECT'),
  'the runtime still has no raw-ledger read privilege');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '65000000-0000-4000-8000-000000000001',
  '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'm65-member@example.test', '', now(), '{}', '{}', now(), now()
);
select atum.ensure_account_membership(
  '65000000-0000-4000-8000-000000000001', decode(repeat('65', 32), 'hex'), null, 1
);
select throws_ok(
  $$select atum.issue_app_link_initiation_v2(
    '65000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000002',
    'desktop', repeat('7', 64), repeat('7', 64), 120, 1800
  )$$,
  '22023', 'link_initiation_invalid_request',
  'the database requires independent ticket and attempt digests'
);
select throws_ok(
  $$select atum.issue_app_link_initiation_v2(
    '65000000-0000-4000-8000-000000000001',
    '00000000-0000-4000-8000-000000000002',
    'desktop', repeat('8', 64), 'not-a-digest', 120, 1800
  )$$,
  '22023', 'link_initiation_invalid_request',
  'the database rejects a malformed attempt digest'
);
select throws_ok(
  $$select atum.app_link_initiation_status(
    '65000000-0000-4000-8000-000000000099',
    '00000000-0000-4000-8000-000000000002'
  )$$,
  '42501', 'account_membership_inactive',
  'attempt status rejects an inactive account without disclosure'
);

select set_config('test.m65_first', (atum.issue_app_link_initiation_v2(
  '65000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002',
  'desktop', repeat('a', 64), repeat('b', 64), 120, 1800
) ->> 'initiation_id'), true);
select ok(current_setting('test.m65_first')::uuid is not null,
  'v2 issuance returns an opaque initiation id');
select is((select provider_attempt_hash from atum.app_link_initiations
  where id = current_setting('test.m65_first')::uuid), repeat('b', 64),
  'only the provider-attempt digest is persisted');
select is(atum.app_link_initiation_status(
  '65000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002'),
  jsonb_build_object('browser_step', 'in_progress'),
  'an issued attempt is honestly in progress');
select is(atum.bind_app_link_initiation_v2(repeat('a', 64), repeat('c', 64)), null::jsonb,
  'a ticket cannot bind with a different attempt digest');
select is((select state from atum.app_link_initiations
  where id = current_setting('test.m65_first')::uuid), 'issued',
  'a mismatched attempt leaves the ticket unconsumed');
select is((atum.bind_app_link_initiation_v2(repeat('a', 64), repeat('b', 64))
  ->> 'initiation_id')::uuid, current_setting('test.m65_first')::uuid,
  'the exact ticket-attempt pair binds once');
select is((select provider_attempt_hash from atum.app_link_initiations
  where id = current_setting('test.m65_first')::uuid), repeat('b', 64),
  'binding preserves the digest needed for attempt-scoped correlation evidence');
select is(atum.app_link_initiation_status(
  '65000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002'),
  jsonb_build_object('browser_step', 'in_progress'),
  'a bound but unconsumed browser step remains in progress');

update atum.app_link_initiations
set issued_at = clock_timestamp() - interval '31 minutes',
    ticket_expires_at = clock_timestamp() - interval '29 minutes',
    bound_at = clock_timestamp() - interval '30 minutes',
    binding_expires_at = clock_timestamp() - interval '1 second'
where id = current_setting('test.m65_first')::uuid;
select set_config('test.m65_bound_sweep',
  atum.expire_app_link_initiations_v2(200)::text, true);
select is((current_setting('test.m65_bound_sweep')::jsonb ->> 'expired_total')::integer, 1,
  'the bounded sweep expires one due initiation');
select is((current_setting('test.m65_bound_sweep')::jsonb
  ->> 'browser_incomplete_desktop')::integer, 1,
  'telemetry classifies a desktop browser that did not finish');
select is((select expiry_reason from atum.app_link_initiations
  where id = current_setting('test.m65_first')::uuid), 'browser_incomplete',
  'the ledger records the typed incomplete-browser reason');
select ok((select expired_at is not null from atum.app_link_initiations
  where id = current_setting('test.m65_first')::uuid),
  'the ledger records when expiry was observed');
select is(atum.app_link_initiation_status(
  '65000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002'),
  jsonb_build_object('browser_step', 'incomplete'),
  'the desktop receives honest incomplete state without identity material');

select set_config('test.m65_second', (atum.issue_app_link_initiation_v2(
  '65000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002',
  'browser', repeat('d', 64), repeat('e', 64), 120, 1800
) ->> 'initiation_id'), true);
select ok(current_setting('test.m65_second')::uuid is not null,
  'a later browser attempt can be issued after terminal expiry');
update atum.app_link_initiations
set issued_at = clock_timestamp() - interval '3 minutes',
    ticket_expires_at = clock_timestamp() - interval '1 second'
where id = current_setting('test.m65_second')::uuid;
select set_config('test.m65_ticket_sweep',
  atum.expire_app_link_initiations_v2(200)::text, true);
select is((current_setting('test.m65_ticket_sweep')::jsonb ->> 'expired_total')::integer, 1,
  'the next sweep expires an unopened ticket');
select is((current_setting('test.m65_ticket_sweep')::jsonb
  ->> 'ticket_unopened_browser')::integer, 1,
  'telemetry distinguishes an unopened browser-origin ticket');
select is((select expiry_reason from atum.app_link_initiations
  where id = current_setting('test.m65_second')::uuid), 'ticket_unopened',
  'the ledger distinguishes unopened from browser-incomplete expiry');
select is(atum.app_link_initiation_status(
  '65000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002'),
  jsonb_build_object('browser_step', 'incomplete'),
  'the latest unopened attempt also reports an incomplete browser step');
select is(atum.expire_app_link_initiations(200), 0,
  'the legacy integer maintenance wrapper remains compatible');
select set_config('test.m65_legacy', (atum.issue_app_link_initiation(
  '65000000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002',
  'desktop', repeat('f', 64), 120, 1800
) ->> 'initiation_id'), true);
select is((atum.bind_app_link_initiation(repeat('f', 64)) ->> 'initiation_id')::uuid,
  current_setting('test.m65_legacy')::uuid,
  'the bounded migration-first window preserves the v1 shell path');

select * from finish();
rollback;
