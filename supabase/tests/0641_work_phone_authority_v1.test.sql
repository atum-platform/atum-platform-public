-- RD-7 Mobile Work v1 — Platform Waves P-0 + P-1 (Migration 0641).
-- Verifies client-trust invariant, RLS/ACL boundaries, 8-phone cap, key-id checks,
-- rotation, revoke, host statement lifecycle, active Macs without statements listed,
-- C1-C4 classification precedence and overrides, environment-key/epoch/revoke triggers,
-- work_phone_mint_check refusals, and real S10 shutdown + erasure + idempotency + isolation.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- ── 1. Schema, RLS, SECURITY DEFINER, search_path & least-privilege ACLs ────

select ok(
  c.relrowsecurity
  and not has_table_privilege('public', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('anon', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('authenticated', c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE')
  and not has_table_privilege('service_role', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('ledger_service', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_drive_ingress', c.oid, 'SELECT,INSERT,UPDATE,DELETE')
  and not has_table_privilege('atum_ratelimit_preparer', c.oid, 'SELECT,INSERT,UPDATE,DELETE'),
  'atum_private.' || c.relname || ' has RLS enabled and empty non-owner table grants'
)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'atum_private'
  and c.relkind = 'r'
  and c.relname in (
    'work_phones',
    'work_phone_hosts',
    'work_phone_classification_generations',
    'work_phone_company_hosts',
    'work_phone_company_claims',
    'work_project_classifications'
  )
order by c.relname;

select ok(
  p.prosecdef
  and p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum.' || p.proname || ' has pinned SECURITY DEFINER service_role-only boundary'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum'
  and p.proname in (
    'work_phone_registration',
    'work_phone_device_identity',
    'work_phone_register',
    'work_phone_revoke',
    'work_phone_directory',
    'work_phone_host_set',
    'work_phone_host_clear',
    'work_phone_hosts',
    'work_project_classify',
    'work_project_classification_clear',
    'work_project_classifications_read',
    'work_phone_mint_check'
  )
order by p.proname;

select ok(
  p.proconfig @> array['search_path=pg_catalog, pg_temp']
  and not has_function_privilege('public', p.oid, 'EXECUTE')
  and not has_function_privilege('anon', p.oid, 'EXECUTE')
  and not has_function_privilege('authenticated', p.oid, 'EXECUTE')
  and not has_function_privilege('service_role', p.oid, 'EXECUTE')
  and not has_function_privilege('ledger_service', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', p.oid, 'EXECUTE')
  and not has_function_privilege('atum_ratelimit_preparer', p.oid, 'EXECUTE'),
  'atum_private.' || p.proname || ' has pinned search_path and empty execute grants'
)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'atum_private'
  and p.proname in (
    'work_phone_iso_utc',
    'work_phone_uuid_ok',
    'work_phone_env_key_id',
    'work_phone_lock_device',
    'work_phone_bump_classification_gen',
    'work_project_classification_json',
    'work_phone_device_cleanup',
    'work_phone_host_env_key_changed',
    'work_phone_company_host_override',
    'work_phone_company_claim_override',
    'work_phone_erase_principal'
  )
order by p.proname;

-- Verify S10 wiring preserves 0617/0635/0636 markers and registers both 0641 hooks.
select ok(
  position(
    'perform atum_private.company_descriptions_erase_principal(p);' || E'\n perform atum_private.work_phone_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0641 registers work_phone_erase_principal right after 0636 marker'
);
select ok(
  position(
    'perform atum_private.contacts_erase_principal(p);' || E'\n perform atum_private.company_descriptions_erase_principal(p);'
    in pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)
  ) > 0,
  '0641 preserves 0635 -> 0636 contiguous marker'
);
select ok(
  position(
    'update atum_private.work_phones set state=''revoked'',revoked_at=clock_timestamp(),revoke_seq=revoke_seq+1'
    in pg_get_functiondef('atum_private.account_deletion_operator_prepare(uuid,text)'::regprocedure)
  ) > 0,
  '0641 registers work_phones shutdown revocation in account_deletion_operator_prepare'
);

-- ── 2. Synthetic principals, test keys & helper functions ────────────────────

select set_config('wp.issuer', 'https://auth.atumplatform.com/', true);
select
  (atum.matrix_resolve_principal(current_setting('wp.issuer'), 'WpOwnerA0641')->>'principal') as owner_a,
  (atum.matrix_resolve_principal(current_setting('wp.issuer'), 'WpOwnerB0641')->>'principal') as owner_b,
  (atum.matrix_resolve_principal(current_setting('wp.issuer'), 'WpSusp0641')->>'principal') as owner_susp,
  (atum.matrix_resolve_principal(current_setting('wp.issuer'), 'WpErase0641')->>'principal') as owner_erase
\gset

select atum.matrix_human_user_record(:'owner_a', current_setting('wp.issuer'), 'WpOwnerA0641', '@wpownera0641:atumplatform.com');
select atum.matrix_human_user_record(:'owner_b', current_setting('wp.issuer'), 'WpOwnerB0641', '@wpownerb0641:atumplatform.com');
select atum.matrix_human_user_record(:'owner_susp', current_setting('wp.issuer'), 'WpSusp0641', '@wpsusp0641:atumplatform.com');
select atum.matrix_human_user_record(:'owner_erase', current_setting('wp.issuer'), 'WpErase0641', '@wperase0641:atumplatform.com');
update atum.principals set state = 'suspended' where id = :'owner_susp';

-- Synthetic organization principal for C1/C3 tests.
insert into atum.principals(id, kind, state)
values ('06410000-0000-4000-8000-00000000c001', 'organization', 'active');

-- Helper: deterministic 91-byte P-256 SPKI DER encoded as base64url (122 chars).
create function pg_temp.p256_b64u(p_seed text) returns text
language sql immutable as $$
  select atum_private.b64u(
    '\x3059301306072a8648ce3d020106082a8648ce3d03010703420004'::bytea
    || extensions.digest(p_seed || ':x', 'sha256')
    || extensions.digest(p_seed || ':y', 'sha256')
  )
$$;

-- Helper: enroll an active synthetic Mac in atum_private.device_services.
create function pg_temp.make_mac(p_owner uuid, p_device uuid, p_name text, p_seed text, p_epoch integer default 1)
returns void language plpgsql as $$
declare
  v_id_spki bytea := atum_private.p256_spki(pg_temp.p256_b64u(p_seed || ':id'));
  v_ap_spki bytea := atum_private.p256_spki(pg_temp.p256_b64u(p_seed || ':ap'));
begin
  insert into atum_private.device_services(
    device_service_id, owner_principal, display_name, platform, os_version,
    identity_key_spki, identity_key_id, approval_key_spki, approval_key_id,
    matrix_user_id, matrix_device_id, matrix_fingerprint, enrollment_epoch,
    scopes, pinned_controller_keys, state
  ) values (
    p_device, p_owner, p_name, 'macos', '15.2',
    v_id_spki, atum_private.key_id(v_id_spki),
    v_ap_spki, atum_private.key_id(v_ap_spki),
    '@mac_' || substr(p_seed, 1, 8) || ':atumplatform.com',
    'DEV_' || replace(p_device::text, '-', ''),
    repeat('A', 43),
    p_epoch,
    array['terminal'],
    array[repeat('K', 43)],
    'active'
  );
end $$;

-- Helper: build a valid signed HostStatement JSONB.
create function pg_temp.make_statement(
  p_owner uuid,
  p_device uuid,
  p_env uuid,
  p_enrollment_epoch integer,
  p_route_epoch integer,
  p_pem text,
  p_endpoint text,
  p_managed boolean,
  p_grants jsonb,
  p_class_gen bigint,
  p_ttl_ms bigint default 900000
) returns jsonb language plpgsql as $$
declare
  v_now_ms bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  return jsonb_build_object(
    'deviceServiceId', p_device,
    'enrollmentEpoch', p_enrollment_epoch,
    'routeEpoch', p_route_epoch,
    'owner', p_owner,
    'environmentId', p_env,
    'environmentKeyPem', p_pem,
    'endpoint', p_endpoint,
    'doorContract', 'atum.work-phone/1',
    'managed', p_managed,
    'grants', p_grants,
    'classGen', p_class_gen,
    'issuedAt', v_now_ms,
    'expiresAt', v_now_ms + p_ttl_ms
  );
end $$;

select
  E'-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAXxX475IFLp4urzUhoqxoPhIdJ5pqAdwxupcABZfPCfE=\n-----END PUBLIC KEY-----' as env_pem_1,
  E'-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAmwisxEwg7X00bnBlMXE/DiuZe+IWIzPOphFLQ8jX0Cw=\n-----END PUBLIC KEY-----' as env_pem_2,
  repeat('A', 86) as fake_p256_sig,
  repeat('B', 86) as fake_ed_sig,
  '06410000-0000-4000-8000-000000000001'::uuid as phone_1,
  '06410000-0000-4000-8000-000000000002'::uuid as phone_2,
  '06410000-0000-4000-8000-000000000101'::uuid as mac_a,
  '06410000-0000-4000-8000-000000000102'::uuid as mac_b,
  '06410000-0000-4000-8000-000000000103'::uuid as mac_c,
  '06410000-0000-4000-8000-000000000104'::uuid as mac_d,
  '06410000-0000-4000-8000-000000000201'::uuid as mac_b_owner,
  '06410000-0000-4000-8000-00000000e001'::uuid as env_1
\gset

-- ── 3. Phone registration, key-id checks, rotation, revoke & 8-phone cap ────

-- Reject identical identity & approval keys.
select throws_ok(
  format(
    'select atum.work_phone_register(%L, %L::jsonb, false)',
    :'owner_a',
    jsonb_build_object(
      'phoneId', :'phone_1', 'displayName', 'Same Key Phone',
      'identityKey', pg_temp.p256_b64u('same-k'), 'approvalKey', pg_temp.p256_b64u('same-k'),
      'epoch', 1, 'issuedAt', 1797140000000
    )::text
  ),
  'P0001', 'matrix_invalid',
  'work_phone_register rejects identical identityKey and approvalKey'
);

-- Reject control characters in displayName.
select throws_ok(
  format(
    'select atum.work_phone_register(%L, %L::jsonb, false)',
    :'owner_a',
    jsonb_build_object(
      'phoneId', :'phone_1', 'displayName', E'Bad\nPhone',
      'identityKey', pg_temp.p256_b64u('p1-id'), 'approvalKey', pg_temp.p256_b64u('p1-ap'),
      'epoch', 1, 'issuedAt', 1797140000000
    )::text
  ),
  'P0001', 'matrix_invalid',
  'work_phone_register rejects control characters in displayName'
);

-- Reject suspended principal.
select throws_ok(
  format(
    'select atum.work_phone_register(%L, %L::jsonb, false)',
    :'owner_susp',
    jsonb_build_object(
      'phoneId', :'phone_1', 'displayName', 'Susp Phone',
      'identityKey', pg_temp.p256_b64u('p1-id'), 'approvalKey', pg_temp.p256_b64u('p1-ap'),
      'epoch', 1, 'issuedAt', 1797140000000
    )::text
  ),
  'P0001', 'matrix_denied',
  'work_phone_register rejects suspended principal'
);

-- Valid registration for owner_a.
select atum.work_phone_register(
  :'owner_a',
  jsonb_build_object(
    'phoneId', :'phone_1', 'displayName', 'Minh iPhone 16 Pro',
    'identityKey', pg_temp.p256_b64u('p1-id'), 'approvalKey', pg_temp.p256_b64u('p1-ap'),
    'epoch', 1, 'issuedAt', 1797140000000
  ),
  false
) as reg1 \gset

select is(:'reg1'::jsonb->>'outcome', 'registered', 'initial phone registration returns outcome=registered');
select is((:'reg1'::jsonb#>>'{record,epoch}')::int, 1, 'initial phone registration epoch is 1');
select is(:'reg1'::jsonb#>>'{record,state}', 'active', 'initial phone registration state is active');
select is(
  :'reg1'::jsonb#>>'{record,identityKeyId}',
  atum_private.key_id(atum_private.p256_spki(pg_temp.p256_b64u('p1-id'))),
  'identityKeyId matches atum_private.key_id(identity_key_spki)'
);
select is(
  :'reg1'::jsonb#>>'{record,approvalKeyId}',
  atum_private.key_id(atum_private.p256_spki(pg_temp.p256_b64u('p1-ap'))),
  'approvalKeyId matches atum_private.key_id(approval_key_spki)'
);

-- Owner isolation: owner_b cannot see or revoke owner_a's phone.
select is(jsonb_array_length(atum.work_phone_directory(:'owner_b')->'phones'), 0, 'owner_b directory is empty');
select throws_ok(
  format('select atum.work_phone_revoke(%L, %L)', :'owner_b', :'phone_1'),
  'P0001', 'matrix_not_found',
  'owner_b cannot revoke owner_a phone'
);

-- Rotation requires previousApprovalKid matching stored approval_key_id AND p_previous_verified = true.
select throws_ok(
  format(
    'select atum.work_phone_register(%L, %L::jsonb, false)',
    :'owner_a',
    jsonb_build_object(
      'phoneId', :'phone_1', 'displayName', 'Minh iPhone 16 Pro',
      'identityKey', pg_temp.p256_b64u('p1-id-2'), 'approvalKey', pg_temp.p256_b64u('p1-ap-2'),
      'epoch', 2, 'issuedAt', 1797140060000,
      'previousApprovalKid', :'reg1'::jsonb#>>'{record,approvalKeyId}'
    )::text
  ),
  'P0001', 'matrix_invalid',
  'rotation with p_previous_verified=false is refused'
);

select atum.work_phone_register(
  :'owner_a',
  jsonb_build_object(
    'phoneId', :'phone_1', 'displayName', 'Minh iPhone 16 Pro Rotated',
    'identityKey', pg_temp.p256_b64u('p1-id-2'), 'approvalKey', pg_temp.p256_b64u('p1-ap-2'),
    'epoch', 2, 'issuedAt', 1797140060000,
    'previousApprovalKid', :'reg1'::jsonb#>>'{record,approvalKeyId}'
  ),
  true
) as rot1 \gset
select is(:'rot1'::jsonb->>'outcome', 'rotated', 'verified rotation returns outcome=rotated');
select is((:'rot1'::jsonb#>>'{record,epoch}')::int, 2, 'rotated phone epoch advances to 2');

-- Max 8 active phones per owner cap (phone_1 is #1; register #2..#8, then #9 fails with PT409).
savepoint cap_8_test;
do $$
declare
  i integer;
  v_owner uuid := current_setting('wp.owner_a_cap', true)::uuid;
begin
  null;
end $$;
do $$
declare
  i integer;
  v_owner uuid;
begin
  select id into v_owner from atum.principals
  where id in (select principal from atum_private.human_matrix_users where matrix_user = '@wpownera0641:atumplatform.com');
  for i in 2..8 loop
    perform atum.work_phone_register(
      v_owner,
      jsonb_build_object(
        'phoneId', ('06410000-0000-4000-8000-00000000001' || i::text)::uuid,
        'displayName', 'Phone ' || i::text,
        'identityKey', pg_temp.p256_b64u('cap-id-' || i::text),
        'approvalKey', pg_temp.p256_b64u('cap-ap-' || i::text),
        'epoch', 1, 'issuedAt', 1797140000000
      ),
      false
    );
  end loop;
end $$;
select is(jsonb_array_length(atum.work_phone_directory(:'owner_a')->'phones'), 8, 'owner_a can register up to 8 active phones');
select throws_ok(
  format(
    'select atum.work_phone_register(%L, %L::jsonb, false)',
    :'owner_a',
    jsonb_build_object(
      'phoneId', '06410000-0000-4000-8000-000000000099'::uuid,
      'displayName', 'Phone 9',
      'identityKey', pg_temp.p256_b64u('cap-id-9'),
      'approvalKey', pg_temp.p256_b64u('cap-ap-9'),
      'epoch', 1, 'issuedAt', 1797140000000
    )::text
  ),
  'PT409', 'matrix_conflict',
  '9th active phone for same owner is refused with PT409'
);
-- Revoking one frees a slot for a new phone, and revoke is idempotent.
select is(
  atum.work_phone_revoke(:'owner_a', '06410000-0000-4000-8000-000000000018'::uuid),
  '{"phoneId":"06410000-0000-4000-8000-000000000018","state":"revoked"}'::jsonb,
  'revoking active phone returns revoked response'
);
select is(
  atum.work_phone_revoke(:'owner_a', '06410000-0000-4000-8000-000000000018'::uuid),
  '{"phoneId":"06410000-0000-4000-8000-000000000018","state":"revoked"}'::jsonb,
  'revoking already-revoked phone is idempotent'
);
select is(
  (select revoke_seq from atum_private.work_phones where phone_id = '06410000-0000-4000-8000-000000000018'::uuid),
  1::bigint,
  'idempotent second revoke does not double-increment revoke_seq'
);
select lives_ok(
  format(
    'select atum.work_phone_register(%L, %L::jsonb, false)',
    :'owner_a',
    jsonb_build_object(
      'phoneId', '06410000-0000-4000-8000-000000000099'::uuid,
      'displayName', 'Phone 9 Replacement',
      'identityKey', pg_temp.p256_b64u('cap-id-9'),
      'approvalKey', pg_temp.p256_b64u('cap-ap-9'),
      'epoch', 1, 'issuedAt', 1797140000000
    )::text
  ),
  'revoking one phone frees capacity for registering a replacement phone'
);
rollback to savepoint cap_8_test;

-- ── 4. Host statements, work_phone_hosts (incl. Mac without statement) ──────

select pg_temp.make_mac(:'owner_a', :'mac_a', 'Mac A Ready', 'mac-a', 3);
select pg_temp.make_mac(:'owner_a', :'mac_b', 'Mac B No Statement', 'mac-b', 1);
select pg_temp.make_mac(:'owner_a', :'mac_c', 'Mac C Managed', 'mac-c', 2);
select pg_temp.make_mac(:'owner_a', :'mac_d', 'Mac D Work Route Only', 'mac-d', 1);
select pg_temp.make_mac(:'owner_b', :'mac_b_owner', 'Owner B Mac', 'mac-owner-b', 1);

-- Add a work_routes row for mac_d (no statement yet -> work: needs_update).
insert into atum_private.work_routes(device_service_id, enrollment_epoch, route_epoch, route_state)
values (:'mac_d', 1, 2, 'open');

-- Publish valid statement for mac_a granting read+reply+decide to phone_1 (epoch 2).
select atum.work_phone_host_set(
  :'owner_a',
  :'mac_a',
  pg_temp.make_statement(
    :'owner_a', :'mac_a', :'env_1', 3, 7, :'env_pem_1',
    'https://mac-a.work-tunnel.atum.test', false,
    jsonb_build_array(
      jsonb_build_object('phoneId', :'phone_1', 'phoneEpoch', 2, 'purpose', 'read', 'generation', 4),
      jsonb_build_object('phoneId', :'phone_1', 'phoneEpoch', 2, 'purpose', 'reply', 'generation', 4),
      jsonb_build_object('phoneId', :'phone_1', 'phoneEpoch', 2, 'purpose', 'decide', 'generation', 4)
    ),
    12, 900000
  ),
  :'fake_p256_sig',
  :'fake_ed_sig',
  atum_private.key_id(atum_private.p256_spki(pg_temp.p256_b64u('mac-a:id')))
) as host_set_a \gset

select is(:'host_set_a'::jsonb->>'deviceServiceId', :'mac_a', 'work_phone_host_set returns deviceServiceId');
select is((:'host_set_a'::jsonb->>'routeEpoch')::int, 7, 'work_phone_host_set returns routeEpoch');

-- Publish statement with managed=true for mac_c.
select atum.work_phone_host_set(
  :'owner_a',
  :'mac_c',
  pg_temp.make_statement(
    :'owner_a', :'mac_c', :'env_1', 2, 1, :'env_pem_1',
    'https://mac-c.work-tunnel.atum.test', true,
    jsonb_build_array(
      jsonb_build_object('phoneId', :'phone_1', 'phoneEpoch', 2, 'purpose', 'read', 'generation', 1)
    ),
    1, 900000
  ),
  :'fake_p256_sig',
  :'fake_ed_sig'
);

-- Reject overlong statement lifetime (> 900000 ms).
select throws_ok(
  format(
    'select atum.work_phone_host_set(%L, %L, %L::jsonb, %L, %L)',
    :'owner_a', :'mac_a',
    pg_temp.make_statement(
      :'owner_a', :'mac_a', :'env_1', 3, 7, :'env_pem_1',
      'https://mac-a.work-tunnel.atum.test', false, '[]'::jsonb, 12, 900001
    )::text,
    :'fake_p256_sig', :'fake_ed_sig'
  ),
  'P0001', 'matrix_invalid',
  'work_phone_host_set rejects statement lifetime > 900000 ms'
);

-- Reject mismatched enrollmentEpoch.
select throws_ok(
  format(
    'select atum.work_phone_host_set(%L, %L, %L::jsonb, %L, %L)',
    :'owner_a', :'mac_a',
    pg_temp.make_statement(
      :'owner_a', :'mac_a', :'env_1', 2, 7, :'env_pem_1',
      'https://mac-a.work-tunnel.atum.test', false, '[]'::jsonb, 12, 900000
    )::text,
    :'fake_p256_sig', :'fake_ed_sig'
  ),
  'PT409', 'matrix_conflict',
  'work_phone_host_set rejects stale enrollmentEpoch'
);

-- work_phone_hosts MUST list ALL 4 active Macs of owner_a (never dropping Macs without statements)
-- and MUST NOT include owner_b's Mac.
select atum.work_phone_hosts(:'owner_a', :'phone_1') as hosts_view \gset
select is(jsonb_array_length(:'hosts_view'::jsonb->'hosts'), 4, 'work_phone_hosts lists all 4 active Macs including Macs without statements');
select is(
  (select h->>'access' from jsonb_array_elements(:'hosts_view'::jsonb->'hosts') h where h->>'deviceServiceId' = :'mac_a'),
  'ready', 'mac_a with valid paired statement reports access=ready'
);
select is(
  (select h->'purposes' from jsonb_array_elements(:'hosts_view'::jsonb->'hosts') h where h->>'deviceServiceId' = :'mac_a'),
  '["read","reply","decide"]'::jsonb, 'mac_a reports granted purposes in canonical order'
);
select is(
  (select h->>'work' from jsonb_array_elements(:'hosts_view'::jsonb->'hosts') h where h->>'deviceServiceId' = :'mac_b'),
  'not_set_up', 'mac_b without statement or work_route is still listed with work=not_set_up'
);
select is(
  (select h->>'access' from jsonb_array_elements(:'hosts_view'::jsonb->'hosts') h where h->>'deviceServiceId' = :'mac_b'),
  'needs_setup_on_mac', 'mac_b without statement reports access=needs_setup_on_mac'
);
select is(
  (select h->>'access' from jsonb_array_elements(:'hosts_view'::jsonb->'hosts') h where h->>'deviceServiceId' = :'mac_c'),
  'restricted', 'mac_c with managed=true reports access=restricted'
);
select is(
  (select h->'purposes' from jsonb_array_elements(:'hosts_view'::jsonb->'hosts') h where h->>'deviceServiceId' = :'mac_c'),
  '[]'::jsonb, 'restricted mac_c reports empty purposes'
);
select is(
  (select h->>'work' from jsonb_array_elements(:'hosts_view'::jsonb->'hosts') h where h->>'deviceServiceId' = :'mac_d'),
  'needs_update', 'mac_d with work_routes but no statement reports work=needs_update'
);

-- ── 5. work_phone_mint_check acceptance & closed refusal codes ──────────────

select atum.work_phone_mint_check(:'owner_a', :'phone_1', :'mac_a', 'read') as mint_ok \gset
select is((:'mint_ok'::jsonb->>'ok')::boolean, true, 'work_phone_mint_check succeeds for active paired Mac+phone');
select is((:'mint_ok'::jsonb#>>'{facts,grantGen}')::bigint, 4::bigint, 'mint_check returns grantGen from statement');
select is((:'mint_ok'::jsonb#>>'{facts,clsGen}')::bigint, 12::bigint, 'mint_check returns clsGen from statement');
select is(:'mint_ok'::jsonb#>>'{facts,endpoint}', 'https://mac-a.work-tunnel.atum.test', 'mint_check returns endpoint');

select is(
  atum.work_phone_mint_check(:'owner_a', '06410000-0000-4000-8000-00000000ffff'::uuid, :'mac_a', 'read')->>'error',
  'phone_unknown', 'mint_check refuses unknown phone with phone_unknown'
);
select is(
  atum.work_phone_mint_check(:'owner_a', :'phone_1', :'mac_b_owner', 'read')->>'error',
  'host_unknown', 'mint_check refuses other owner Mac with host_unknown'
);
select ok(
  atum.work_phone_mint_check(:'owner_a', :'phone_1', :'mac_b_owner', 'read') ? 'phoneIdentityKey',
  'mint_check includes phoneIdentityKey on host-level refusal for signature verification first'
);
select is(
  atum.work_phone_mint_check(:'owner_a', :'phone_1', :'mac_b', 'read')->>'error',
  'host_unavailable', 'mint_check refuses Mac with no statement with host_unavailable'
);
select is(
  atum.work_phone_mint_check(:'owner_a', :'phone_1', :'mac_c', 'read')->>'error',
  'host_restricted', 'mint_check refuses managed=true Mac with host_restricted'
);

-- Register phone_2 (not in mac_a grants) -> not_paired.
select atum.work_phone_register(
  :'owner_a',
  jsonb_build_object(
    'phoneId', :'phone_2', 'displayName', 'Unpaired iPhone',
    'identityKey', pg_temp.p256_b64u('p2-id'), 'approvalKey', pg_temp.p256_b64u('p2-ap'),
    'epoch', 1, 'issuedAt', 1797140000000
  ),
  false
);
select is(
  atum.work_phone_mint_check(:'owner_a', :'phone_2', :'mac_a', 'read')->>'error',
  'not_paired', 'mint_check refuses unpaired phone with not_paired'
);

-- ── 6. C1-C4 Project Classification Precedence, Clear & Triggers ────────────

-- C4: owner_attested -> personal.
select atum.work_project_classify(
  :'owner_a',
  jsonb_build_object(
    'deviceServiceId', :'mac_a', 'enrollmentEpoch', 3, 'owner', :'owner_a',
    'environmentId', :'env_1', 'projectId', 'proj_01',
    'workspaceDigest', repeat('a', 64), 'managed', false,
    'attestation', 'owner_personal', 'attestedAt', 1797140000000
  )
) as cls_c4 \gset
select is(:'cls_c4'::jsonb#>>'{record,classification}', 'personal', 'C4 owner attestation yields classification=personal');
select is(:'cls_c4'::jsonb#>>'{record,basis}', 'owner_attested', 'C4 owner attestation yields basis=owner_attested');
select is((:'cls_c4'::jsonb#>>'{record,generation}')::bigint, 1::bigint, 'first classification sets generation=1');
select ok(:'cls_c4'::jsonb#>>'{record,attestedAt}' is not null, 'C4 sets server-owned attestedAt');

-- C3: company_claim overrides existing personal row immediately and raises generation.
insert into atum_private.work_phone_company_claims(device_service_id, environment_id, project_id, company_principal)
values (:'mac_a', :'env_1', 'proj_01', '06410000-0000-4000-8000-00000000c001'::uuid);

select atum.work_project_classifications_read(:'owner_a', :'mac_a', :'env_1') as read_after_c3 \gset
select is(:'read_after_c3'::jsonb#>>'{records,0,classification}', 'company', 'C3 trigger overrides personal -> company');
select is(:'read_after_c3'::jsonb#>>'{records,0,basis}', 'company_claim', 'C3 trigger sets basis=company_claim');
select is((:'read_after_c3'::jsonb->>'generation')::bigint, 2::bigint, 'C3 override raises generation to 2');

-- Re-attesting personal while C3 claim exists MUST stay company / company_claim (C3 beats C4).
select atum.work_project_classify(
  :'owner_a',
  jsonb_build_object(
    'deviceServiceId', :'mac_a', 'enrollmentEpoch', 3, 'owner', :'owner_a',
    'environmentId', :'env_1', 'projectId', 'proj_01',
    'workspaceDigest', repeat('a', 64), 'managed', false,
    'attestation', 'owner_personal', 'attestedAt', 1797140005000
  )
) as cls_c3_holds \gset
select is(:'cls_c3_holds'::jsonb#>>'{record,classification}', 'company', 'C3 company_claim beats C4 owner_attested on re-classify');
select is((:'cls_c3_holds'::jsonb#>>'{record,generation}')::bigint, 3::bigint, 're-classify raises generation to 3');

-- C2: managed=true beats C3 and C4.
select atum.work_project_classify(
  :'owner_a',
  jsonb_build_object(
    'deviceServiceId', :'mac_a', 'enrollmentEpoch', 3, 'owner', :'owner_a',
    'environmentId', :'env_1', 'projectId', 'proj_01',
    'workspaceDigest', repeat('a', 64), 'managed', true,
    'attestation', 'owner_personal', 'attestedAt', 1797140006000
  )
) as cls_c2 \gset
select is(:'cls_c2'::jsonb#>>'{record,classification}', 'restricted', 'C2 managed_mac yields classification=restricted');
select is(:'cls_c2'::jsonb#>>'{record,basis}', 'managed_mac', 'C2 managed_mac beats C3 company_claim');

-- C1: company_host beats C2, C3, C4 and blocks mint_check with host_restricted.
savepoint c1_test;
insert into atum_private.work_phone_company_hosts(device_service_id, company_principal)
values (:'mac_a', '06410000-0000-4000-8000-00000000c001'::uuid);
select is(
  atum.work_project_classifications_read(:'owner_a', :'mac_a')#>>'{records,0,basis}',
  'company_host', 'C1 company_host trigger overrides existing rows to company_host'
);
select is(
  atum.work_phone_mint_check(:'owner_a', :'phone_1', :'mac_a', 'read')->>'error',
  'host_restricted', 'C1 company_host refuses mint_check with host_restricted'
);
rollback to savepoint c1_test;

-- Clear deletes row and raises generation.
select atum.work_project_classification_clear(:'owner_a', :'mac_a', :'env_1', 'proj_01') as clr1 \gset
select is((:'clr1'::jsonb->>'cleared')::boolean, true, 'work_project_classification_clear returns cleared=true');
select is((:'clr1'::jsonb->>'generation')::bigint, 5::bigint, 'clear raises generation monotonically');
select is(jsonb_array_length(atum.work_project_classifications_read(:'owner_a', :'mac_a')->'records'), 0, 'cleared project is absent on read');

-- Re-create a personal project on mac_a, then test environment-key change, epoch change & revoke triggers.
delete from atum_private.work_phone_company_claims where device_service_id = :'mac_a';
select atum.work_project_classify(
  :'owner_a',
  jsonb_build_object(
    'deviceServiceId', :'mac_a', 'enrollmentEpoch', 3, 'owner', :'owner_a',
    'environmentId', :'env_1', 'projectId', 'proj_env_wipe',
    'workspaceDigest', repeat('b', 64), 'managed', false,
    'attestation', 'owner_personal', 'attestedAt', 1797140010000
  )
);

-- Environment key change on work_phone_hosts deletes project classifications by trigger (§4).
select atum.work_phone_host_set(
  :'owner_a', :'mac_a',
  pg_temp.make_statement(
    :'owner_a', :'mac_a', :'env_1', 3, 7, :'env_pem_2',
    'https://mac-a.work-tunnel.atum.test', false, '[]'::jsonb, 12, 900000
  ),
  :'fake_p256_sig', :'fake_ed_sig'
);
select is(
  jsonb_array_length(atum.work_project_classifications_read(:'owner_a', :'mac_a')->'records'),
  0, 'environment_key_pem change deletes project classifications by trigger'
);

-- Sol R1 P1-2 regression: work_phone_host_clear followed by work_phone_host_set with
-- same key preserves personal classifications, while rotating to a NEW key wipes them.
savepoint sol_r1_p1_2_test;
select atum.work_project_classify(
  :'owner_a',
  jsonb_build_object(
    'deviceServiceId', :'mac_a', 'enrollmentEpoch', 3, 'owner', :'owner_a',
    'environmentId', :'env_1', 'projectId', 'proj_clear_rotate',
    'workspaceDigest', repeat('f', 64), 'managed', false,
    'attestation', 'owner_personal', 'attestedAt', 1797140011000
  )
) as p1_2_cls \gset
select is(:'p1_2_cls'::jsonb#>>'{record,classification}', 'personal', 'P1-2 setup: project classified personal under env_pem_2');
select (:'p1_2_cls'::jsonb#>>'{record,generation}')::bigint as p1_2_gen \gset

-- Clear + re-set with SAME env_pem_2 preserves personal classification.
select atum.work_phone_host_clear(:'owner_a', :'mac_a');
select atum.work_phone_host_set(
  :'owner_a', :'mac_a',
  pg_temp.make_statement(
    :'owner_a', :'mac_a', :'env_1', 3, 7, :'env_pem_2',
    'https://mac-a.work-tunnel.atum.test', false, '[]'::jsonb, 12, 900000
  ),
  :'fake_p256_sig', :'fake_ed_sig'
);
select is(
  jsonb_array_length(atum.work_project_classifications_read(:'owner_a', :'mac_a')->'records'),
  1, 'P1-2: host_clear + host_set with same environment key preserves personal classification'
);

-- Clear + re-set with NEW env_pem_1 MUST purge stale personal classification and raise generation.
select atum.work_phone_host_clear(:'owner_a', :'mac_a');
select atum.work_phone_host_set(
  :'owner_a', :'mac_a',
  pg_temp.make_statement(
    :'owner_a', :'mac_a', :'env_1', 3, 7, :'env_pem_1',
    'https://mac-a.work-tunnel.atum.test', false, '[]'::jsonb, 12, 900000
  ),
  :'fake_p256_sig', :'fake_ed_sig'
);
select is(
  jsonb_array_length(atum.work_project_classifications_read(:'owner_a', :'mac_a')->'records'),
  0, 'P1-2: host_clear + host_set with rotated environment key deletes stale personal classification'
);
select is(
  (atum.work_project_classifications_read(:'owner_a', :'mac_a')->>'generation')::bigint,
  (:'p1_2_gen')::bigint + 1,
  'P1-2: host_clear + rotated environment key raises classification generation'
);
rollback to savepoint sol_r1_p1_2_test;

-- Sol R1 P1-3 regression: host reporting managed=true via work_phone_host_set immediately
-- overrides existing personal classifications to restricted/managed_mac (+1 generation),
-- while preserving C1 company_host precedence.
savepoint sol_r1_p1_3_test;
select atum.work_project_classify(
  :'owner_a',
  jsonb_build_object(
    'deviceServiceId', :'mac_a', 'enrollmentEpoch', 3, 'owner', :'owner_a',
    'environmentId', :'env_1', 'projectId', 'proj_managed_flip',
    'workspaceDigest', repeat('1', 64), 'managed', false,
    'attestation', 'owner_personal', 'attestedAt', 1797140012000
  )
) as p1_3_cls \gset
select (:'p1_3_cls'::jsonb#>>'{record,generation}')::bigint as p1_3_gen \gset
select is(:'p1_3_cls'::jsonb#>>'{record,classification}', 'personal', 'P1-3 setup: project starts personal');

select atum.work_phone_host_set(
  :'owner_a', :'mac_a',
  pg_temp.make_statement(
    :'owner_a', :'mac_a', :'env_1', 3, 7, :'env_pem_2',
    'https://mac-a.work-tunnel.atum.test', true, '[]'::jsonb, 12, 900000
  ),
  :'fake_p256_sig', :'fake_ed_sig'
);
select atum.work_project_classifications_read(:'owner_a', :'mac_a', :'env_1') as p1_3_after \gset
select is(:'p1_3_after'::jsonb#>>'{records,0,classification}', 'restricted', 'P1-3: managed=true host_set overrides personal -> restricted');
select is(:'p1_3_after'::jsonb#>>'{records,0,basis}', 'managed_mac', 'P1-3: managed=true host_set sets basis=managed_mac');
select is(:'p1_3_after'::jsonb#>>'{records,0,attestedAt}', null, 'P1-3: managed=true host_set clears attestedAt');
select is((:'p1_3_after'::jsonb->>'generation')::bigint, (:'p1_3_gen')::bigint + 1, 'P1-3: managed=true host_set increments generation by 1');
select is((:'p1_3_after'::jsonb#>>'{records,0,generation}')::bigint, (:'p1_3_gen')::bigint + 1, 'P1-3: overridden row carries incremented generation');

-- C1 company_host must NOT be downgraded to C2 managed_mac when host reports managed=true.
insert into atum_private.work_phone_company_hosts(device_service_id, company_principal)
values (:'mac_a', '06410000-0000-4000-8000-00000000c001'::uuid);
select atum.work_phone_host_set(
  :'owner_a', :'mac_a',
  pg_temp.make_statement(
    :'owner_a', :'mac_a', :'env_1', 3, 7, :'env_pem_2',
    'https://mac-a.work-tunnel.atum.test', true, '[]'::jsonb, 12, 900000
  ),
  :'fake_p256_sig', :'fake_ed_sig'
);
select is(
  atum.work_project_classifications_read(:'owner_a', :'mac_a', :'env_1')#>>'{records,0,basis}',
  'company_host', 'P1-3: C1 company_host retains precedence over C2 managed_mac on managed=true host_set'
);
rollback to savepoint sol_r1_p1_3_test;

-- Re-create classification, then bump enrollment_epoch on device_services -> deletes host + classifications.
savepoint epoch_trigger_test;
select atum.work_project_classify(
  :'owner_a',
  jsonb_build_object(
    'deviceServiceId', :'mac_a', 'enrollmentEpoch', 3, 'owner', :'owner_a',
    'environmentId', :'env_1', 'projectId', 'proj_epoch_wipe',
    'workspaceDigest', repeat('c', 64), 'managed', false,
    'attestation', 'owner_personal', 'attestedAt', 1797140015000
  )
);
update atum_private.device_services set enrollment_epoch = 4 where device_service_id = :'mac_a';
select is((select count(*) from atum_private.work_phone_hosts where device_service_id = :'mac_a'), 0::bigint, 'enrollment_epoch change deletes work_phone_hosts row');
select is((select count(*) from atum_private.work_project_classifications where device_service_id = :'mac_a'), 0::bigint, 'enrollment_epoch change deletes work_project_classifications rows');
rollback to savepoint epoch_trigger_test;

-- Revoking device_services deletes host + classifications and mint_check returns host_revoked.
savepoint revoke_trigger_test;
select atum.work_project_classify(
  :'owner_a',
  jsonb_build_object(
    'deviceServiceId', :'mac_a', 'enrollmentEpoch', 3, 'owner', :'owner_a',
    'environmentId', :'env_1', 'projectId', 'proj_revoke_wipe',
    'workspaceDigest', repeat('d', 64), 'managed', false,
    'attestation', 'owner_personal', 'attestedAt', 1797140016000
  )
);
update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp(), revoke_seq = revoke_seq + 1 where device_service_id = :'mac_a';
select is((select count(*) from atum_private.work_phone_hosts where device_service_id = :'mac_a'), 0::bigint, 'device revoke deletes work_phone_hosts row');
select is((select count(*) from atum_private.work_project_classifications where device_service_id = :'mac_a'), 0::bigint, 'device revoke deletes work_project_classifications rows');
select is(atum.work_phone_mint_check(:'owner_a', :'phone_1', :'mac_a', 'read')->>'error', 'host_revoked', 'mint_check returns host_revoked for revoked Mac');
rollback to savepoint revoke_trigger_test;

-- ── 7. Real S10 Account-Deletion Shutdown, Erasure, Idempotency & Isolation ─

select
  '06410000-0000-4000-8000-00000000e101'::uuid as erase_phone_active,
  '06410000-0000-4000-8000-00000000e102'::uuid as erase_phone_revoked,
  '06410000-0000-4000-8000-00000000e201'::uuid as erase_mac
\gset

select pg_temp.make_mac(:'owner_erase', :'erase_mac', 'Erase Mac', 'mac-erase', 1);
select atum.work_phone_register(
  :'owner_erase',
  jsonb_build_object(
    'phoneId', :'erase_phone_active', 'displayName', 'Erase Active Phone',
    'identityKey', pg_temp.p256_b64u('erase-p1-id'), 'approvalKey', pg_temp.p256_b64u('erase-p1-ap'),
    'epoch', 1, 'issuedAt', 1797140000000
  ),
  false
);
select atum.work_phone_register(
  :'owner_erase',
  jsonb_build_object(
    'phoneId', :'erase_phone_revoked', 'displayName', 'Erase Revoked Phone',
    'identityKey', pg_temp.p256_b64u('erase-p2-id'), 'approvalKey', pg_temp.p256_b64u('erase-p2-ap'),
    'epoch', 1, 'issuedAt', 1797140000000
  ),
  false
);
select atum.work_phone_revoke(:'owner_erase', :'erase_phone_revoked');
select atum.work_phone_host_set(
  :'owner_erase', :'erase_mac',
  pg_temp.make_statement(
    :'owner_erase', :'erase_mac', :'env_1', 1, 1, :'env_pem_1',
    'https://erase-mac.work-tunnel.atum.test', false, '[]'::jsonb, 1, 900000
  ),
  :'fake_p256_sig', :'fake_ed_sig'
);
select atum.work_project_classify(
  :'owner_erase',
  jsonb_build_object(
    'deviceServiceId', :'erase_mac', 'enrollmentEpoch', 1, 'owner', :'owner_erase',
    'environmentId', :'env_1', 'projectId', 'proj_erase',
    'workspaceDigest', repeat('e', 64), 'managed', false,
    'attestation', 'owner_personal', 'attestedAt', 1797140000000
  )
);
-- Add work-phone rate-limit buckets for both owner_erase and owner_a.
select atum.check_rate_limit('work-phone:' || :'owner_erase' || ':mint', 60, 3600);
select atum.check_rate_limit('work-phone:' || :'owner_a' || ':mint', 60, 3600);

create function pg_temp.prepare_erasure_0641(p_id uuid, p_subject text, p_token text) returns uuid
language plpgsql as $$
declare req uuid := gen_random_uuid(); prep jsonb;
begin
  insert into atum_private.account_deletion_requests(
    id, principal, idempotency_key, body_digest, recovery_bearer_hash,
    status_token_hash, mas_subject, completes_by, apple_code_presented
  ) values (
    req, p_id, gen_random_uuid()::text, repeat('1', 64), md5(req::text) || md5(p_id::text),
    p_token, p_subject, clock_timestamp() + interval '29 days', false
  );
  update atum.principals set state = 'deleting' where id = p_id;
  perform atum.account_deletion_confirm_lock(req, p_token);
  insert into atum_private.account_deletion_steps(request, system, ordinal, state)
    select req, s, o, case when s = 'principal' then 'running' else 'done' end
    from unnest(array[
      'turns_and_cloud','apps_and_agents','drive','knowledge','storage',
      'commerce','apple_and_google','matrix','telemetry','principal'
    ]) with ordinality t(s, o);
  prep := atum_private.account_deletion_operator_prepare(req, 'ops.workphone.test');
  perform atum_private.account_deletion_operator_shutdown(
    req, 'ops.workphone.test', prep,
    '{"drained":true,"stopped":true,"credentialsRevoked":true,"storageFenced":true,"workspaceReconciled":true}'
  );
  return req;
end $$;

select pg_temp.prepare_erasure_0641(:'owner_erase', 'WpErase0641', repeat('8', 64)) as erase_req \gset

-- Verify S10 shutdown immediately revoked active work_phones and trigger cleared hosts + classifications.
select is(
  (select state from atum_private.work_phones where phone_id = :'erase_phone_active'),
  'revoked', 'S10 operator_prepare revokes active work_phones'
);
select is(
  (select count(*) from atum_private.work_phone_hosts where owner_principal = :'owner_erase'),
  0::bigint, 'S10 operator_prepare device revoke trigger clears work_phone_hosts'
);
select is(
  (select count(*) from atum_private.work_project_classifications where owner_principal = :'owner_erase'),
  0::bigint, 'S10 operator_prepare device revoke trigger clears work_project_classifications'
);

set local session authorization account_deletion_verifier;
select atum_private.account_deletion_attest_legacy(:'erase_req', :'owner_erase', null, null, repeat('d', 64));
reset session authorization;
set local session authorization account_deletion_operator;
select atum_private.account_deletion_operator_legacy(:'erase_req', 'ops.workphone.test', null, null);
reset session authorization;

-- Simulated transient failure before commit + retry succeeds cleanly.
savepoint s10_retry_test;
select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'erase_req', :'owner_erase', 'ops.workphone.test'),
  'first attempt executes cleanly before simulated rollback'
);
rollback to savepoint s10_retry_test;

select lives_ok(
  format('select atum_private.account_deletion_erase_principal(%L,%L,%L)', :'erase_req', :'owner_erase', 'ops.workphone.test'),
  'S10 account_deletion_erase_principal runs deployed 0641 work_phone_erase_principal cleanly on retry'
);

select is((select count(*) from atum_private.work_phones where owner_principal = :'owner_erase'), 0::bigint, 'S10 erase deletes both active and revoked work_phones');
select is((select count(*) from atum_private.work_phone_hosts where owner_principal = :'owner_erase'), 0::bigint, 'S10 erase leaves zero work_phone_hosts');
select is((select count(*) from atum_private.work_project_classifications where owner_principal = :'owner_erase'), 0::bigint, 'S10 erase leaves zero work_project_classifications');
select is((select count(*) from atum_private.work_phone_classification_generations where owner_principal = :'owner_erase'), 0::bigint, 'S10 erase leaves zero classification generations');
select is((select count(*) from atum.rate_limits where bucket like 'work-phone:' || :'owner_erase' || ':%'), 0::bigint, 'S10 erase deletes work-phone rate-limit buckets');

-- Second run of work_phone_erase_principal is an idempotent no-op.
select lives_ok(
  format('select atum_private.work_phone_erase_principal(%L)', :'owner_erase'),
  'second run of work_phone_erase_principal is an idempotent no-op'
);

-- Owner isolation: owner_a's rows and rate-limit buckets are completely untouched.
select is((select count(*) from atum_private.work_phones where owner_principal = :'owner_a'), 2::bigint, 'other owner work_phones untouched by S10 erasure');
select is((select count(*) from atum_private.work_phone_hosts where owner_principal = :'owner_a'), 2::bigint, 'other owner work_phone_hosts untouched by S10 erasure');
select ok(exists(select 1 from atum.rate_limits where bucket like 'work-phone:' || :'owner_a' || ':%'), 'other owner work-phone rate-limit buckets untouched');

select * from finish();
rollback;
