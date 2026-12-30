begin;

create extension if not exists pgtap with schema extensions;
select plan(36);

select has_function('atum', 'member_disconnect_app_account', array['uuid','uuid'],
  'member disconnect has one narrow service entrypoint');
select ok((select prosecdef from pg_proc where oid =
  'atum.member_disconnect_app_account(uuid,uuid)'::regprocedure),
  'member disconnect uses definer authority');
select ok((select proconfig @> array['search_path=""'] from pg_proc where oid =
  'atum.member_disconnect_app_account(uuid,uuid)'::regprocedure),
  'member disconnect pins an empty search path');
select ok(has_function_privilege('service_role',
  'atum.member_disconnect_app_account(uuid,uuid)', 'EXECUTE'),
  'service runtime may invoke the member-scoped wrapper');
select ok(not has_function_privilege('authenticated',
  'atum.member_disconnect_app_account(uuid,uuid)', 'EXECUTE'),
  'browser clients cannot invoke the wrapper directly');
select ok(not has_function_privilege('anon',
  'atum.member_disconnect_app_account(uuid,uuid)', 'EXECUTE'),
  'anonymous clients cannot invoke the wrapper');
select ok(not has_function_privilege('service_role',
  'atum.unlink_app_account(uuid,uuid,text,text)', 'EXECUTE'),
  'the generic unlink authority remains private');
select is(
  atum.member_disconnect_app_account(
    null,
    '64000000-0000-4000-8000-000000000010'
  ),
  jsonb_build_object('state', 'unavailable', 'reason', 'invalid_target'),
  'a null actor is rejected before any identity lookup'
);

insert into atum.apps (id, slug, display_name, verification_tier)
values ('64000000-0000-4000-8000-000000000010', 'm64-probe', 'M64 Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, protocol_version, config_digest,
  status, conformance_status, conformance_evidence_digest
) values (
  '64000000-0000-4000-8000-000000000011',
  '64000000-0000-4000-8000-000000000010',
  '6.4.0', 'internal', 2, repeat('6', 64),
  'approved', 'passed', repeat('4', 64)
);
update atum.apps
set active_version_id = '64000000-0000-4000-8000-000000000011', status = 'active'
where id = '64000000-0000-4000-8000-000000000010';
insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
values (
  '64000000-0000-4000-8000-000000000010',
  '64000000-0000-4000-8000-000000000011',
  'https://moon.example/linked'
);

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '64000000-0000-4000-8000-000000000001',
  '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'm64-member@example.test', '', now(), '{}', '{}', now(), now()
);

select is(
  atum.member_disconnect_app_account(
    '64000000-0000-4000-8000-000000000099',
    '64000000-0000-4000-8000-000000000010'
  ),
  jsonb_build_object('state', 'unavailable', 'reason', 'membership_inactive'),
  'an inactive membership is refused without mutation'
);
select is((select count(*)::integer from atum.app_identity_events
  where app_id = '64000000-0000-4000-8000-000000000010'), 0,
  'membership refusal writes no identity event');

select set_config('test.m64_membership', (select membership_id::text
  from atum.ensure_account_membership(
    '64000000-0000-4000-8000-000000000001', decode(repeat('64', 32), 'hex'), null, 1
  )), true);
select is(
  atum.member_disconnect_app_account(
    '64000000-0000-4000-8000-000000000001',
    '64000000-0000-4000-8000-000000000010'
  ) ->> 'state',
  'never_linked',
  'a never-linked member receives current state without mutation'
);
select is((select count(*)::integer from atum.app_identity_events
  where app_id = '64000000-0000-4000-8000-000000000010'), 0,
  'never-linked disconnect writes no identity event');

select set_config('test.m64_claim_1', (select atum.create_app_claim(
  '64000000-0000-4000-8000-000000000010',
  '64000000-0000-4000-8000-000000000011',
  repeat('M', 43), 'm64-create-0001', 600,
  'https://moon.example/linked', repeat('1', 64), repeat('2', 64)
) ->> 'claim_id'), true);
select set_config('test.m64_pairwise', (select atum.redeem_app_claim(
  current_setting('test.m64_claim_1')::uuid,
  '64000000-0000-4000-8000-000000000001',
  'm64-redeem-0001', repeat('3', 64)
) ->> 'pairwise_subject'), true);
select set_config('test.m64_installation', (select id::text from atum.app_installations
  where app_id = '64000000-0000-4000-8000-000000000010'
    and user_id = '64000000-0000-4000-8000-000000000001'), true);

select is(atum.app_link_state(
  '64000000-0000-4000-8000-000000000001',
  '64000000-0000-4000-8000-000000000010') ->> 'state', 'linked',
  'the fixture starts with provider-authorized linked state');

update atum.account_memberships
set status = 'suspended', suspended_at = now(), suspension_reason = 'm64-test'
where id = current_setting('test.m64_membership')::uuid;
select is(
  atum.member_disconnect_app_account(
    '64000000-0000-4000-8000-000000000001',
    '64000000-0000-4000-8000-000000000010'
  ),
  jsonb_build_object('state', 'unavailable', 'reason', 'membership_inactive'),
  'a suspended member cannot use the public disconnect authority'
);
select is((select authority_state from atum.app_account_links
  where installation_id = current_setting('test.m64_installation')::uuid
    and authority_state in ('provisional', 'active')), 'active',
  'membership refusal preserves the live link');
select is((select count(*)::integer from atum.app_identity_events
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link_unlinked'), 0,
  'suspended membership refusal emits no unlink event');
update atum.account_memberships
set status = 'active', suspended_at = null, suspension_reason = null
where id = current_setting('test.m64_membership')::uuid;

update atum.apps
set status = 'disabled', disabled_reason = 'm64-withdrawal-proof'
where id = '64000000-0000-4000-8000-000000000010';
select is(
  atum.member_disconnect_app_account(
    '64000000-0000-4000-8000-000000000001',
    '64000000-0000-4000-8000-000000000010'
  ) ->> 'state',
  'unlinked',
  'member disconnect commits unlinked authority even while the app is disabled'
);
select is((select status from atum.apps
  where id = '64000000-0000-4000-8000-000000000010'), 'disabled',
  'disconnect does not bypass or alter the app kill switch');
update atum.apps
set status = 'active', disabled_reason = null
where id = '64000000-0000-4000-8000-000000000010';
select is((select count(*)::integer from atum.app_identity_events
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link_unlinked'), 1,
  'disconnect appends exactly one unlink identity event');
select is((select idempotency_key from atum.app_identity_events
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link_unlinked'),
  'member-disconnect:' || current_setting('test.m64_installation') || ':1',
  'the server derives idempotency from installation and prior epoch');
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link.unlinked'), 1,
  'disconnect appends exactly one provider lifecycle event');
select is((select wire_profile from atum.app_claim_lifecycle_outbox
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link.unlinked'), 'atum.app-lifecycle/2',
  'disconnect uses the frozen lifecycle v2 profile');
select is((select link_epoch from atum.app_claim_lifecycle_outbox
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link.unlinked'), 2,
  'disconnect advances the authority epoch once');
select is((select payload ->> 'reason' from atum.app_claim_lifecycle_outbox
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link.unlinked'), 'member_disconnected',
  'the server fixes the public disconnect reason');

select is(
  atum.member_disconnect_app_account(
    '64000000-0000-4000-8000-000000000001',
    '64000000-0000-4000-8000-000000000010'
  ) ->> 'state',
  'unlinked',
  'immediate replay returns the settled state'
);
select is((select count(*)::integer from atum.app_identity_events
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link_unlinked'), 1,
  'replay appends no duplicate identity event');
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link.unlinked'), 1,
  'replay appends no duplicate lifecycle event');

select set_config('test.m64_claim_2', (select atum.create_app_claim(
  '64000000-0000-4000-8000-000000000010',
  '64000000-0000-4000-8000-000000000011',
  repeat('N', 43), 'm64-create-0002', 600,
  'https://moon.example/linked', repeat('5', 64), repeat('6', 64)
) ->> 'claim_id'), true);
select atum.redeem_app_claim(
  current_setting('test.m64_claim_2')::uuid,
  '64000000-0000-4000-8000-000000000001',
  'm64-redeem-0002', repeat('7', 64)
);
select is(atum.app_link_state(
  '64000000-0000-4000-8000-000000000001',
  '64000000-0000-4000-8000-000000000010') ->> 'state', 'linked',
  'the existing claim path relinks the member');
select is((select id::text from atum.app_installations
  where app_id = '64000000-0000-4000-8000-000000000010'
    and user_id = '64000000-0000-4000-8000-000000000001'),
  current_setting('test.m64_installation'),
  'relink preserves the stable installation');
select is((select subject_token from atum.app_subjects
  where app_id = '64000000-0000-4000-8000-000000000010'
    and user_id = '64000000-0000-4000-8000-000000000001'),
  current_setting('test.m64_pairwise'),
  'relink preserves the pairwise subject');
select is((select link_epoch from atum.app_installations
  where id = current_setting('test.m64_installation')::uuid), 3,
  'relink advances to the next authority epoch');

insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '64000000-0000-4000-8000-000000000002',
  '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'm64-provisional@example.test', '', now(), '{}', '{}', now(), now()
);
select set_config('test.m64_membership_2', (select membership_id::text
  from atum.ensure_account_membership(
    '64000000-0000-4000-8000-000000000002', decode(repeat('65', 32), 'hex'), null, 1
  )), true);
select set_config('test.m64_installation_2', (select installation_id::text
  from atum.resolve_or_create_app_installation(
    '64000000-0000-4000-8000-000000000010',
    '64000000-0000-4000-8000-000000000002'
  )), true);
select set_config('test.m64_bridge_closes_at', (now() + interval '7 days')::text, true);
select set_config('test.m64_bridge', atum.open_app_identity_bridge_window(
  '64000000-0000-4000-8000-000000000010',
  current_setting('test.m64_bridge_closes_at')::timestamptz,
  'm64-bridge-open'
)::text, true);
select set_config('test.m64_provisional_link', (atum.grandfather_app_account_link(
  '64000000-0000-4000-8000-000000000010',
  '64000000-0000-4000-8000-000000000002',
  repeat('P', 43),
  'm64-grandfather-0001'
) ->> 'link_id'), true);
select is((select authority_state from atum.app_account_links
  where id = current_setting('test.m64_provisional_link')::uuid), 'provisional',
  'the legacy fixture starts with live provisional authority');
select is(
  atum.member_disconnect_app_account(
    '64000000-0000-4000-8000-000000000002',
    '64000000-0000-4000-8000-000000000010'
  ) ->> 'state',
  'unlinked',
  'member disconnect withdraws provisional authority without reporting never-linked'
);
select is((select authority_state from atum.app_account_links
  where id = current_setting('test.m64_provisional_link')::uuid), 'unlinked',
  'provisional withdrawal settles the link as unlinked');
select is((select count(*)::integer from atum.app_claim_lifecycle_outbox
  where app_id = '64000000-0000-4000-8000-000000000010'
    and event_type = 'link.unlinked'), 1,
  'provisional withdrawal emits no provider lifecycle event');
select is((select idempotency_key from atum.app_identity_events
  where link_id = current_setting('test.m64_provisional_link')::uuid
    and event_type = 'link_unlinked'),
  'member-disconnect:' || current_setting('test.m64_installation_2')
    || ':0:provisional:' || current_setting('test.m64_provisional_link'),
  'provisional withdrawal uses a server-derived per-link replay key');

select * from finish();
rollback;
