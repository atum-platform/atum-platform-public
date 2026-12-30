\set ON_ERROR_STOP on

set search_path = public, extensions;
create extension if not exists pgtap with schema extensions;
select plan(24);

-- ---------------------------------------------------------------------------
-- 1. Trigger function shape: SECURITY INVOKER, pinned search_path, empty payload.
-- ---------------------------------------------------------------------------
select has_function('atum', 'notify_app_launch_signing', array[]::text[],
  'launch notify trigger function exists');
select has_function('atum', 'notify_app_lifecycle_signing', array[]::text[],
  'lifecycle notify trigger function exists');

select ok(
  exists (
    select 1 from pg_proc p
    where p.oid = 'atum.notify_app_launch_signing()'::regprocedure
      and not p.prosecdef
      and p.proconfig @> array['search_path=""']
      and p.prosrc ~ $re$pg_catalog\.pg_notify\('atum_app_launch_signing',\s*''\)$re$
  ),
  'launch notify function is SECURITY INVOKER with pinned search_path and empty zero-PII payload'
);

select ok(
  exists (
    select 1 from pg_proc p
    where p.oid = 'atum.notify_app_lifecycle_signing()'::regprocedure
      and not p.prosecdef
      and p.proconfig @> array['search_path=""']
      and p.prosrc ~ $re$pg_catalog\.pg_notify\('atum_app_lifecycle_signing',\s*''\)$re$
  ),
  'lifecycle notify function is SECURITY INVOKER with pinned search_path and empty zero-PII payload'
);

-- ---------------------------------------------------------------------------
-- 2. Client-trust invariant: zero EXECUTE grants on trigger functions.
-- ---------------------------------------------------------------------------
select ok(
  not exists (
    select 1
    from pg_proc p,
         lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    where p.oid in (
        'atum.notify_app_launch_signing()'::regprocedure,
        'atum.notify_app_lifecycle_signing()'::regprocedure
      )
      and a.grantee = 0
      and a.privilege_type = 'EXECUTE'
  ),
  'PUBLIC has no EXECUTE privilege on either notify trigger function'
);

select ok(
  bool_and(
    not has_function_privilege('anon', sig, 'EXECUTE')
    and not has_function_privilege('authenticated', sig, 'EXECUTE')
    and not has_function_privilege('service_role', sig, 'EXECUTE')
    and not has_function_privilege('atum_launch_signing_authority', sig, 'EXECUTE')
    and not has_function_privilege('atum_lifecycle_signing_authority', sig, 'EXECUTE')
    and not has_function_privilege('atum_execution_request_authority', sig, 'EXECUTE')
  ),
  'no client, service, or signing authority role has EXECUTE on notify trigger functions'
)
from unnest(array[
  'atum.notify_app_launch_signing()',
  'atum.notify_app_lifecycle_signing()'
]) sig;

-- ---------------------------------------------------------------------------
-- 3. Trigger presence, enabled state, and WHEN-clause precision.
-- ---------------------------------------------------------------------------
select has_trigger('atum', 'app_launch_codes', 'app_launch_codes_notify_signing',
  'launch codes table carries AFTER INSERT signing notify trigger');
select has_trigger('atum', 'app_claim_lifecycle_outbox', 'app_claim_lifecycle_outbox_notify_insert',
  'lifecycle outbox carries AFTER INSERT signing notify trigger');
select has_trigger('atum', 'app_claim_lifecycle_outbox', 'app_claim_lifecycle_outbox_notify_requeue',
  'lifecycle outbox carries AFTER UPDATE requeue signing notify trigger');

select ok(
  exists (
    select 1 from pg_trigger t
    where t.tgrelid = 'atum.app_launch_codes'::regclass
      and t.tgname = 'app_launch_codes_notify_signing'
      and not t.tgisinternal
      and t.tgenabled = 'O'
      and t.tgfoid = 'atum.notify_app_launch_signing()'::regprocedure
      and pg_get_triggerdef(t.oid) ~ 'AFTER INSERT ON atum\.app_launch_codes FOR EACH ROW WHEN .*new\.state = ''prepared'''
  ),
  'launch notify trigger fires AFTER INSERT only when state = prepared'
);

select ok(
  exists (
    select 1 from pg_trigger t
    where t.tgrelid = 'atum.app_claim_lifecycle_outbox'::regclass
      and t.tgname = 'app_claim_lifecycle_outbox_notify_insert'
      and not t.tgisinternal
      and t.tgenabled = 'O'
      and t.tgfoid = 'atum.notify_app_lifecycle_signing()'::regprocedure
      and pg_get_triggerdef(t.oid) ~ 'AFTER INSERT ON atum\.app_claim_lifecycle_outbox FOR EACH ROW WHEN'
  ),
  'lifecycle insert notify trigger fires AFTER INSERT on unsigned non-terminal rows'
);

select ok(
  exists (
    select 1 from pg_trigger t
    where t.tgrelid = 'atum.app_claim_lifecycle_outbox'::regclass
      and t.tgname = 'app_claim_lifecycle_outbox_notify_requeue'
      and not t.tgisinternal
      and t.tgenabled = 'O'
      and t.tgfoid = 'atum.notify_app_lifecycle_signing()'::regprocedure
      and pg_get_triggerdef(t.oid) ~ 'AFTER UPDATE ON atum\.app_claim_lifecycle_outbox FOR EACH ROW WHEN'
      and pg_get_triggerdef(t.oid) ~ 'old\.signature IS NOT NULL'
      and pg_get_triggerdef(t.oid) ~ 'old\.dead_lettered_at IS NOT NULL'
  ),
  'lifecycle requeue notify trigger fires AFTER UPDATE only when transitioning back from signed or dead-lettered'
);

-- ---------------------------------------------------------------------------
-- 4. Least-privilege roles can LISTEN without any extra table/function grants.
--    PostgreSQL applies LISTEN/UNLISTEN to pg_listening_channels() only on
--    transaction commit, so run these session-only channel assertions in
--    committed blocks before opening the rollback block for fixture writes.
-- ---------------------------------------------------------------------------
select ok(
  not has_table_privilege('atum_launch_signing_authority', 'atum.app_launch_codes', 'SELECT'),
  'launch authority role remains denied direct SELECT on app_launch_codes'
);
select ok(
  not has_table_privilege('atum_lifecycle_signing_authority', 'atum.app_claim_lifecycle_outbox', 'SELECT'),
  'lifecycle authority role remains denied direct SELECT on app_claim_lifecycle_outbox'
);

unlisten *;

begin;
set local role authenticated;
listen atum_app_launch_signing;
commit;

select ok(
  'atum_app_launch_signing' in (select pg_catalog.pg_listening_channels()),
  'least-privilege role can LISTEN on atum_app_launch_signing without extra grants'
);

begin;
set local role authenticated;
unlisten atum_app_launch_signing;
commit;

select ok(
  not ('atum_app_launch_signing' in (select pg_catalog.pg_listening_channels())),
  'least-privilege role can UNLISTEN atum_app_launch_signing cleanly'
);

begin;
set local role authenticated;
listen atum_app_lifecycle_signing;
commit;

select ok(
  'atum_app_lifecycle_signing' in (select pg_catalog.pg_listening_channels()),
  'least-privilege role can LISTEN on atum_app_lifecycle_signing without extra grants'
);

begin;
set local role authenticated;
unlisten atum_app_lifecycle_signing;
commit;

select ok(
  not ('atum_app_lifecycle_signing' in (select pg_catalog.pg_listening_channels())),
  'least-privilege role can UNLISTEN atum_app_lifecycle_signing cleanly'
);

unlisten *;

-- ---------------------------------------------------------------------------
-- 5. Live enqueue & requeue execution under the triggers (rolled back cleanly).
-- ---------------------------------------------------------------------------
begin;
set local search_path = public, extensions;
insert into auth.users (
  id, instance_id, aud, role, email, encrypted_password,
  email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
) values (
  '62100000-0000-4000-8000-000000000001', '00000000-0000-0000-0000-000000000000',
  'authenticated', 'authenticated', 'notify-621@example.test', '', now(), '{}', '{}', now(), now()
);
select atum.ensure_account_membership(
  '62100000-0000-4000-8000-000000000001', decode(repeat('62', 32), 'hex'), null, 1
);

-- 5a. Launch code enqueue fires app_launch_codes_notify_signing cleanly.
insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values (
  '62100000-0000-4000-8000-000000000011', '00000000-0000-4000-8000-000000000002',
  '9.621.0-notify', 'remote', 'https://moon.example', 0,
  repeat('a', 64), repeat('b', 64), 'approved', 'passed', repeat('c', 64)
);
update atum.apps
set active_version_id = '62100000-0000-4000-8000-000000000011', status = 'active'
where id = '00000000-0000-4000-8000-000000000002';

select atum.set_app_launch_endpoint_enabled(
  atum.register_app_launch_endpoint(
    '00000000-0000-4000-8000-000000000002',
    '62100000-0000-4000-8000-000000000011',
    '/atum/launch',
    array['readings'],
    atum.app_launch_declaration_digest(
      '00000000-0000-4000-8000-000000000002',
      '62100000-0000-4000-8000-000000000011',
      '/atum/launch',
      array['readings']
    )
  ),
  true
);
select atum.configure_app_launch_policy('00000000-0000-4000-8000-000000000002', 'linked_only');
select set_config('t621.launch_pub',
  rtrim(translate(replace(encode(decode(repeat('61', 32), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select atum.register_app_launch_signing_key('launch-621-key', current_setting('t621.launch_pub'));

insert into atum.app_subjects (id, app_id, user_id, subject_token)
values ('62100000-0000-4000-8000-000000000021', '00000000-0000-4000-8000-000000000002',
  '62100000-0000-4000-8000-000000000001', 'ps_' || repeat('L', 43));
insert into atum.app_installations (id, app_id, user_id, subject_id, link_epoch)
values ('62100000-0000-4000-8000-000000000022', '00000000-0000-4000-8000-000000000002',
  '62100000-0000-4000-8000-000000000001', '62100000-0000-4000-8000-000000000021', 1);
insert into atum.app_account_links (
  id, app_id, installation_id, subject_id, established_app_version_id,
  external_account_ref, link_origin, authority_state, linked_at
) values (
  '62100000-0000-4000-8000-000000000023', '00000000-0000-4000-8000-000000000002',
  '62100000-0000-4000-8000-000000000022', '62100000-0000-4000-8000-000000000021',
  '62100000-0000-4000-8000-000000000011', repeat('M', 43), 'explicit', 'active', now()
);

select set_config('t621.launch', atum.issue_app_launch_code(
  '62100000-0000-4000-8000-000000000001',
  '00000000-0000-4000-8000-000000000002',
  'readings',
  1,
  repeat('d', 64),
  'https://atum.example',
  'https://moon.example'
)::text, true);

select is(
  (select state from atum.app_launch_codes
    where id = (current_setting('t621.launch')::jsonb ->> 'launch_id')::uuid),
  'prepared',
  'enqueuing a launch code succeeds with app_launch_codes_notify_signing active'
);

-- 5b. Lifecycle outbox enqueue and requeue fire insert + update triggers cleanly.
insert into atum.apps (id, slug, display_name, verification_tier)
values ('62100000-0000-4000-8000-000000000030', 'notify-lifecycle-probe', 'Notify Lifecycle Probe', 'unverified');
insert into atum.app_versions (
  id, app_id, version, runtime_kind, runtime_base_url, protocol_version,
  manifest_digest, config_digest, status, conformance_status, conformance_evidence_digest
) values (
  '62100000-0000-4000-8000-000000000031', '62100000-0000-4000-8000-000000000030',
  '1.0.0', 'remote', 'https://notify-probe.example', 0,
  repeat('1', 64), repeat('2', 64), 'approved', 'passed', repeat('3', 64)
);
update atum.apps
set active_version_id = '62100000-0000-4000-8000-000000000031', status = 'active'
where id = '62100000-0000-4000-8000-000000000030';

insert into atum.app_service_credentials (id, app_id, direction, secret_hash, scopes)
values ('62100000-0000-4000-8000-000000000032', '62100000-0000-4000-8000-000000000030',
  'platform_to_app', repeat('4', 64), array['lifecycle.deliver']);
insert into atum.app_lifecycle_endpoints (
  app_id, app_version_id, issuer, audience, delivery_url, credential_id, enabled
) values (
  '62100000-0000-4000-8000-000000000030',
  '62100000-0000-4000-8000-000000000031',
  'https://atum.example',
  'https://notify-probe.example',
  'https://notify-probe.example/api/atum/lifecycle',
  '62100000-0000-4000-8000-000000000032',
  true
);
select atum.configure_app_lifecycle_profiles(
  '62100000-0000-4000-8000-000000000031',
  array['atum.app-lifecycle/1', 'atum.app-lifecycle/2']::text[]
);
insert into atum.app_claim_return_uris (app_id, app_version_id, return_uri)
values ('62100000-0000-4000-8000-000000000030',
  '62100000-0000-4000-8000-000000000031', 'https://notify-probe.example/linked');

select set_config('t621.lifecycle_pub',
  rtrim(translate(replace(encode(decode(repeat('62', 32), 'hex'), 'base64'), E'\n', ''), '+/', '-_'), '='), true);
select atum.register_app_lifecycle_signing_key('lifecycle-621-key', current_setting('t621.lifecycle_pub'));

select set_config('t621.claim_id', (select atum.create_app_claim(
  '62100000-0000-4000-8000-000000000030',
  '62100000-0000-4000-8000-000000000031',
  repeat('Q', 43),
  'notify-621-create',
  600,
  'https://notify-probe.example/linked',
  repeat('5', 64),
  repeat('6', 64)
) ->> 'claim_id'), true);

select lives_ok(
  format($$select atum.redeem_app_claim(%L::uuid, '62100000-0000-4000-8000-000000000001',
    'notify-621-redeem', repeat('7', 64))$$, current_setting('t621.claim_id')),
  'redeeming an app claim enqueues into app_claim_lifecycle_outbox with insert notify trigger active'
);

select pg_catalog.set_config(
  't621.prepared',
  (select atum.prepare_next_app_lifecycle_envelope('lifecycle-621-key')::text),
  true
);
select pg_catalog.set_config(
  't621.quarantined',
  atum.quarantine_app_lifecycle_envelope(
    (pg_catalog.current_setting('t621.prepared')::jsonb ->> 'outbox_id')::uuid,
    'lifecycle-621-key',
    'payload_schema_invalid'
  )::text,
  true
);

select ok(
  (current_setting('t621.prepared')::jsonb ->> 'outbox_id')::uuid is not null,
  'lifecycle signing authority prepares the enqueued envelope'
);
select is(current_setting('t621.quarantined'), 'true',
  'lifecycle signing authority can quarantine envelope for requeue test');

set local role service_role;
select pg_catalog.set_config(
  't621.requeued',
  atum.requeue_app_lifecycle_envelope(
    (pg_catalog.current_setting('t621.prepared')::jsonb ->> 'outbox_id')::uuid
  )::text,
  true
);
reset role;

select is(current_setting('t621.requeued'), 'true',
  'requeuing a dead-lettered lifecycle envelope succeeds with requeue notify trigger active');

select pg_catalog.set_config(
  't621.reprepared_id',
  (atum.prepare_next_app_lifecycle_envelope('lifecycle-621-key') ->> 'outbox_id'),
  true
);

select is(
  current_setting('t621.reprepared_id'),
  (current_setting('t621.prepared')::jsonb ->> 'outbox_id'),
  'requeued lifecycle envelope is immediately re-selectable by signing authority'
);

select * from finish();
rollback;

unlisten *;
