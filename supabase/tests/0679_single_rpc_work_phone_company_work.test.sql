-- 0679: Additive single-RPC hot-path wrappers for work-phone, company-work,
-- and company-capabilities (Platform Batch 5C).
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(115);

-- ── 1. Function metadata, SECURITY DEFINER, pinned search_path, volatility, and ACLs (50) ───
create temp table rpc(signature text, expected_vol "char");
insert into rpc values
  ('atum.work_phone_hosts_admitted(text,text,text,uuid,integer,integer,boolean)', 'v'),
  ('atum.work_phone_mint_admitted(text,text,text,uuid,uuid,text,integer,integer,boolean)', 'v'),
  ('atum.work_phone_revoke_admitted(text,text,text,uuid,integer,integer,boolean)', 'v'),
  ('atum.company_work_admitted(text,text,text,uuid,text,jsonb,integer,integer,boolean)', 'v'),
  ('atum.company_work_client_identity_admitted(text,text,text,uuid,text,uuid,integer,integer,integer,boolean)', 'v'),
  ('atum.company_work_capabilities_list(uuid)', 'v');

select ok(
  (select prosecdef
     and proconfig = array['search_path=pg_catalog, pg_temp']
     and provolatile = rpc.expected_vol
   from pg_proc where oid = rpc.signature::regprocedure),
  rpc.signature || ' is SECURITY DEFINER with pinned search_path and expected volatility'
) from rpc order by rpc.signature;

select ok(
  not has_function_privilege(r, rpc.signature, 'EXECUTE'),
  r || ' cannot execute ' || rpc.signature
) from rpc, unnest(array['public', 'anon', 'authenticated', 'ledger_service', 'atum_drive_ingress', 'atum_ratelimit_preparer']) r
order by rpc.signature, r;

select ok(
  has_function_privilege('service_role', rpc.signature, 'EXECUTE'),
  'service_role can execute ' || rpc.signature
) from rpc order by rpc.signature;

select pg_has_role(session_user, 'anon', 'SET') as can_set_anon,
       pg_has_role(session_user, 'authenticated', 'SET') as can_set_authenticated \gset

\if :can_set_anon
set local role anon;
select throws_ok(
  $$select atum.company_work_capabilities_list(gen_random_uuid())$$,
  '42501', null, 'anon execution of company_work_capabilities_list is rejected'
);
reset role;
\else
select ok(not has_function_privilege('anon', 'atum.company_work_capabilities_list(uuid)', 'EXECUTE'), 'anon denied (ACL)');
\endif

\if :can_set_authenticated
set local role authenticated;
select throws_ok(
  $$select atum.work_phone_hosts_admitted('https://auth.atumplatform.com/', 'Auth0679', 'internal', gen_random_uuid())$$,
  '42501', null, 'authenticated execution of work_phone_hosts_admitted is rejected'
);
reset role;
\else
select ok(not has_function_privilege('authenticated', 'atum.work_phone_hosts_admitted(text,text,text,uuid,integer,integer,boolean)', 'EXECUTE'), 'authenticated denied (ACL)');
\endif

-- ── Fixture setup ────────────────────────────────────────────────────────────────────────────
\set issuer 'https://auth.atumplatform.com/'
\set sub_a '01J0679XSERA00000000000001'
\set sub_susp '01J0679SXSP000000000000002'
\set sub_pub '01J0679PXB0000000000000003'

select atum.matrix_resolve_principal(:'issuer', :'sub_a')->>'principal' as owner_a,
       atum.matrix_resolve_principal(:'issuer', :'sub_susp')->>'principal' as owner_susp,
       atum.matrix_resolve_principal(:'issuer', :'sub_pub')->>'principal' as owner_pub \gset

select atum.matrix_human_user_record((:'owner_a')::uuid, :'issuer', :'sub_a', '@usera0679:atumplatform.com');
select atum.matrix_human_user_record((:'owner_susp')::uuid, :'issuer', :'sub_susp', '@susp0679:atumplatform.com');
select atum.matrix_human_user_record((:'owner_pub')::uuid, :'issuer', :'sub_pub', '@pub0679:atumplatform.com');
update atum.principals set state = 'suspended' where id = (:'owner_susp')::uuid;

insert into atum_private.roster_audience_assignments(principal, audience, assigned_by, reason)
  values ((:'owner_a')::uuid, 'internal', 'pgtap_0679', 'internal audience for 0679');

create function pg_temp.p256_b64u_0679(p_seed text) returns text
language sql immutable as $$
  select atum_private.b64u(
    '\x3059301306072a8648ce3d020106082a8648ce3d03010703420004'::bytea
    || extensions.digest(p_seed || ':x', 'sha256')
    || extensions.digest(p_seed || ':y', 'sha256')
  )
$$;

create function pg_temp.make_mac_0679(p_owner uuid, p_device uuid, p_seed text, p_epoch integer default 1)
returns void language plpgsql as $$
declare
  v_id_spki bytea := atum_private.p256_spki(pg_temp.p256_b64u_0679(p_seed || ':id'));
  v_ap_spki bytea := atum_private.p256_spki(pg_temp.p256_b64u_0679(p_seed || ':ap'));
begin
  insert into atum_private.device_services(
    device_service_id, owner_principal, display_name, platform, os_version,
    identity_key_spki, identity_key_id, approval_key_spki, approval_key_id,
    matrix_user_id, matrix_device_id, matrix_fingerprint, enrollment_epoch,
    scopes, pinned_controller_keys, state
  ) values (
    p_device, p_owner, 'Mac ' || p_seed, 'macos', '15.3',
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

select
  E'-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEAXxX475IFLp4urzUhoqxoPhIdJ5pqAdwxupcABZfPCfE=\n-----END PUBLIC KEY-----' as env_pem,
  repeat('A', 86) as fake_p256_sig,
  repeat('B', 86) as fake_ed_sig,
  '06790000-0000-4000-8000-000000000001'::uuid as phone_1,
  '06790000-0000-4000-8000-000000000002'::uuid as phone_2,
  '06790000-0000-4000-8000-000000000099'::uuid as phone_missing,
  '06790000-0000-4000-8000-000000000101'::uuid as mac_a,
  '06790000-0000-4000-8000-000000000102'::uuid as mac_cw_host,
  '06790000-0000-4000-8000-000000000103'::uuid as mac_cw_client,
  '06790000-0000-4000-8000-000000000199'::uuid as mac_missing,
  '06790000-0000-4000-8000-00000000e001'::uuid as env_1,
  '06790000-0000-4000-8000-00000000e002'::uuid as env_cw,
  '06790000-0000-4000-8000-00000000f001'::uuid as home_cw
\gset

select pg_temp.make_mac_0679((:'owner_a')::uuid, (:'mac_a')::uuid, 'wp0679a', 2);
select pg_temp.make_mac_0679((:'owner_a')::uuid, (:'mac_cw_host')::uuid, 'cw0679h', 1);
select pg_temp.make_mac_0679((:'owner_a')::uuid, (:'mac_cw_client')::uuid, 'cw0679c', 3);

-- Register two active phones for owner_a: phone_1 (for hosts/mint/revoke) and phone_2 (for company-work iOS client lookup).
select atum.work_phone_register(
  (:'owner_a')::uuid,
  jsonb_build_object(
    'phoneId', :'phone_1', 'displayName', 'Phone One 0679',
    'identityKey', pg_temp.p256_b64u_0679('p1-0679-id'),
    'approvalKey', pg_temp.p256_b64u_0679('p1-0679-ap'),
    'epoch', 1, 'issuedAt', 1797140000000
  ),
  false
) as _reg_p1 \gset

select atum.work_phone_register(
  (:'owner_a')::uuid,
  jsonb_build_object(
    'phoneId', :'phone_2', 'displayName', 'Phone Two 0679',
    'identityKey', pg_temp.p256_b64u_0679('p2-0679-id'),
    'approvalKey', pg_temp.p256_b64u_0679('p2-0679-ap'),
    'epoch', 1, 'issuedAt', 1797140000000
  ),
  false
) as _reg_p2 \gset

-- Store a valid work-phone host statement on mac_a granting phone_1 'read'.
select atum.work_phone_host_set(
  (:'owner_a')::uuid,
  (:'mac_a')::uuid,
  jsonb_build_object(
    'deviceServiceId', :'mac_a',
    'enrollmentEpoch', 2,
    'routeEpoch', 1,
    'owner', :'owner_a',
    'environmentId', :'env_1',
    'environmentKeyPem', :'env_pem',
    'endpoint', 'https://mac0679.atumplatform.com',
    'doorContract', 'atum.work-phone/1',
    'managed', false,
    'grants', jsonb_build_array(
      jsonb_build_object('phoneId', :'phone_1', 'phoneEpoch', 1, 'purpose', 'read', 'generation', 4)
    ),
    'classGen', 12,
    'issuedAt', floor(extract(epoch from clock_timestamp()) * 1000)::bigint,
    'expiresAt', floor(extract(epoch from clock_timestamp()) * 1000)::bigint + 600000
  ),
  :'fake_p256_sig',
  :'fake_ed_sig',
  null
) as _host_set \gset

-- ── 2. work_phone_{hosts,mint,revoke}_admitted(...) (28) ─────────────────────────────────────
select throws_ok(
  format('select atum.work_phone_hosts_admitted(%L, %L, %L, %L::uuid)', :'issuer', :'sub_a', 'bogus', :'phone_1'),
  'P0001', 'matrix_invalid', 'work_phone_hosts_admitted rejects invalid target audience'
);
select throws_ok(
  format('select atum.work_phone_mint_admitted(%L, %L, %L, %L::uuid, %L::uuid, %L, 0, 3600)', :'issuer', :'sub_a', 'internal', :'phone_1', :'mac_a', 'read'),
  'P0001', 'matrix_invalid', 'work_phone_mint_admitted rejects invalid limit'
);
select throws_ok(
  format('select atum.work_phone_revoke_admitted(%L, %L, %L, %L::uuid, 30, 0)', :'issuer', :'sub_a', 'internal', :'phone_1'),
  'P0001', 'matrix_invalid', 'work_phone_revoke_admitted rejects invalid window'
);

select is(
  atum.work_phone_hosts_admitted(:'issuer', :'sub_susp', 'internal', (:'phone_1')::uuid),
  jsonb_build_object('status', 'capability_off'),
  'work_phone_hosts_admitted maps suspended principal to capability_off'
);
select is(
  atum.work_phone_mint_admitted(:'issuer', :'sub_susp', 'internal', (:'phone_1')::uuid, (:'mac_a')::uuid, 'read'),
  jsonb_build_object('status', 'capability_off'),
  'work_phone_mint_admitted maps suspended principal to capability_off'
);
select is(
  atum.work_phone_revoke_admitted(:'issuer', :'sub_susp', 'internal', (:'phone_1')::uuid),
  jsonb_build_object('status', 'capability_off'),
  'work_phone_revoke_admitted maps suspended principal to capability_off'
);

select is(
  atum.work_phone_hosts_admitted(:'issuer', :'sub_pub', 'internal', (:'phone_1')::uuid),
  jsonb_build_object('status', 'capability_off'),
  'work_phone_hosts_admitted denies public owner on internal target audience'
);
select is(
  atum.work_phone_mint_admitted(:'issuer', :'sub_pub', 'internal', (:'phone_1')::uuid, (:'mac_a')::uuid, 'read'),
  jsonb_build_object('status', 'capability_off'),
  'work_phone_mint_admitted denies public owner on internal target audience'
);
select is(
  atum.work_phone_revoke_admitted(:'issuer', :'sub_pub', 'internal', (:'phone_1')::uuid),
  jsonb_build_object('status', 'capability_off'),
  'work_phone_revoke_admitted denies public owner on internal target audience'
);

select is(
  atum.work_phone_hosts_admitted(:'issuer', :'sub_a', 'internal', null, 4, 3600, false),
  jsonb_build_object('status', 'refusal', 'error', 'phone_unknown'),
  'work_phone_hosts_admitted maps null phoneId to refusal/phone_unknown after rate-limit check'
);
select is(
  atum.work_phone_hosts_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, 4, 3600, false),
  jsonb_build_object('status', 'refusal', 'error', 'bad_signature'),
  'work_phone_hosts_admitted maps p_execute=false to refusal/bad_signature after rate-limit check'
);
select is(
  atum.work_phone_hosts_admitted(:'issuer', :'sub_a', 'internal', (:'phone_missing')::uuid, 4, 3600, true),
  jsonb_build_object('status', 'refusal', 'error', 'phone_unknown'),
  'work_phone_hosts_admitted catches downstream matrix_not_found without rolling back rate limit'
);
select is(
  (select sum(count)::integer from atum.rate_limits where bucket = 'work-phone:' || :'owner_a' || ':hosts'),
  3,
  'all 3 failed hosts attempts remain committed in work-phone:<owner>:hosts bucket'
);

select atum.work_phone_hosts_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, 4, 3600, true) as wp_hosts_ok \gset
select is(
  (:'wp_hosts_ok'::jsonb)->>'status',
  'ok',
  'work_phone_hosts_admitted admits 4th request within limit'
);
select is(
  (:'wp_hosts_ok'::jsonb)->'result',
  atum.work_phone_hosts((:'owner_a')::uuid, (:'phone_1')::uuid),
  'work_phone_hosts_admitted result matches work_phone_hosts verbatim'
);

select atum.work_phone_hosts_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, 4, 3600, true) as wp_hosts_rl \gset
select is(
  (:'wp_hosts_rl'::jsonb)->>'status',
  'rate_limited',
  'work_phone_hosts_admitted enforces hosts rate limit on 5th call'
);
select ok(
  coalesce(((:'wp_hosts_rl'::jsonb)->>'retryAfterSeconds')::integer, 0) >= 1,
  'work_phone_hosts_admitted rate_limited carries positive retryAfterSeconds'
);

select is(
  atum.work_phone_mint_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, null, null, 3, 3600, false),
  jsonb_build_object('status', 'refusal', 'error', 'bad_signature'),
  'work_phone_mint_admitted charges mint bucket even when p_execute=false'
);
select is(
  atum.work_phone_mint_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, (:'mac_a')::uuid, 'read', 3, 3600, true)->'result',
  atum.work_phone_mint_check((:'owner_a')::uuid, (:'phone_1')::uuid, (:'mac_a')::uuid, 'read'),
  'work_phone_mint_admitted matches work_phone_mint_check verbatim for valid paired host'
);
select is(
  atum.work_phone_mint_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, (:'mac_missing')::uuid, 'read', 3, 3600, true)->'result',
  atum.work_phone_mint_check((:'owner_a')::uuid, (:'phone_1')::uuid, (:'mac_missing')::uuid, 'read'),
  'work_phone_mint_admitted matches work_phone_mint_check verbatim for host_unknown (with phoneIdentityKey)'
);
select is(
  atum.work_phone_mint_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, (:'mac_a')::uuid, 'read', 3, 3600, true)->>'status',
  'rate_limited',
  'work_phone_mint_admitted enforces mint bucket after 3 attempts'
);

select is(
  atum.work_phone_revoke_admitted(:'issuer', :'sub_a', 'internal', (:'phone_missing')::uuid, 2, 3600, true),
  jsonb_build_object('status', 'refusal', 'error', 'phone_unknown'),
  'work_phone_revoke_admitted catches unknown phone without rolling back reg bucket'
);
select is(
  atum.work_phone_revoke_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, 2, 3600, true),
  jsonb_build_object(
    'status', 'ok',
    'ownerPrincipal', (:'owner_a')::uuid,
    'result', jsonb_build_object('phoneId', (:'phone_1')::uuid, 'state', 'revoked')
  ),
  'work_phone_revoke_admitted revokes active phone with exact parity'
);
select is(
  atum.work_phone_hosts_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, 100, 3600, true),
  jsonb_build_object('status', 'refusal', 'error', 'phone_revoked'),
  'work_phone_hosts_admitted maps revoked phone to refusal/phone_revoked'
);
select is(
  atum.work_phone_revoke_admitted(:'issuer', :'sub_a', 'internal', (:'phone_1')::uuid, 2, 3600, true)->>'status',
  'rate_limited',
  'work_phone_revoke_admitted enforces reg bucket after 2 attempts'
);

-- Inject a downstream cancellation after writing the phone. The subtransaction must
-- unwind the write, keep the fourth reg charge (including the prior 429), and signal 503.
create function pg_temp.cancel_revoke_0679() returns trigger language plpgsql as $$
begin
  raise exception 'test cancellation' using errcode = '57014';
end $$;
create trigger cancel_revoke_0679 after update on atum_private.work_phones
  for each row execute function pg_temp.cancel_revoke_0679();
select is(
  atum.work_phone_revoke_admitted(:'issuer', :'sub_a', 'internal', (:'phone_2')::uuid),
  jsonb_build_object('status', 'unavailable'),
  'downstream cancellation surfaces as unavailable'
);
drop trigger cancel_revoke_0679 on atum_private.work_phones;
select is(
  atum.work_phone_registration((:'owner_a')::uuid, (:'phone_2')::uuid)->>'state',
  'active', 'cancelled revoke leaves the phone active'
);
select is(
  (select sum(count)::integer from atum.rate_limits where bucket = 'work-phone:' || :'owner_a' || ':reg'),
  4, 'cancelled revoke retains its rate-limit charge'
);

-- ── Company Work fixture setup ───────────────────────────────────────────────────────────────
with orgs as (insert into atum.principals(kind) values ('organization'), ('organization') returning id),
numbered as (select id, row_number() over (order by id) rn from orgs)
select max(case when rn = 1 then id::text end) as co_1,
       max(case when rn = 2 then id::text end) as co_2 from numbered \gset

insert into atum_private.company_workspaces(principal, issuer, display_name, owner, created_by) values
  ((:'co_1')::uuid, :'issuer', 'Co One 0679', (:'owner_a')::uuid, (:'owner_a')::uuid),
  ((:'co_2')::uuid, :'issuer', 'Co Two 0679', (:'owner_a')::uuid, (:'owner_a')::uuid);

insert into atum_private.company_memberships(company, member, role, state, invited_by, accepted_at) values
  ((:'co_1')::uuid, (:'owner_a')::uuid, 'admin', 'active', (:'owner_a')::uuid, now()),
  ((:'co_2')::uuid, (:'owner_a')::uuid, 'admin', 'active', (:'owner_a')::uuid, now());

select '06790000-0000-4000-8000-00000000a001'::uuid as proj_1 \gset
insert into atum_private.company_projects(id, company, display_name, created_by)
  values ((:'proj_1')::uuid, (:'co_1')::uuid, 'Proj One 0679', (:'owner_a')::uuid);
insert into atum_private.company_project_members(company, project, member)
  values ((:'co_1')::uuid, (:'proj_1')::uuid, (:'owner_a')::uuid);

-- ── 3. atum.company_work_admitted(...) (17) ──────────────────────────────────────────────────
select throws_ok(
  format('select atum.company_work_admitted(%L, %L, %L, %L::uuid, %L)', :'issuer', :'sub_a', 'internal', :'co_1', 'bogus'),
  'P0001', 'matrix_invalid', 'company_work_admitted rejects unknown action'
);
select throws_ok(
  format('select atum.company_work_admitted(%L, %L, %L, %L::uuid, %L)', :'issuer', :'sub_a', 'bogus', :'co_1', 'summary'),
  'P0001', 'matrix_invalid', 'company_work_admitted rejects invalid target audience'
);
select is(
  atum.company_work_admitted(:'issuer', :'sub_susp', 'internal', (:'co_1')::uuid, 'summary'),
  jsonb_build_object('status', 'refusal', 'error', 'authority_denied'),
  'company_work_admitted maps suspended principal to refusal/authority_denied'
);
select is(
  atum.company_work_admitted(:'issuer', :'sub_pub', 'internal', (:'co_1')::uuid, 'summary'),
  jsonb_build_object('status', 'capability_off'),
  'company_work_admitted denies public owner on internal target audience'
);
select is(
  atum.company_work_admitted(:'issuer', :'sub_a', 'internal', null, 'summary'),
  jsonb_build_object('status', 'refusal', 'error', 'not_member'),
  'company_work_admitted returns not_member for null companyId before rate limit'
);
select is(
  coalesce((select sum(count)::integer from atum.rate_limits where bucket = 'company-work:' || :'owner_a' || ':read'), 0),
  0,
  'null companyId does not consume company-work read bucket'
);

select is(
  atum.company_work_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'summary', '{}'::jsonb, 3, 3600, false),
  jsonb_build_object('status', 'refusal', 'error', 'bad_signature'),
  'company_work_admitted consumes read bucket on p_execute=false and returns bad_signature'
);
select is(
  atum.company_work_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'summary', '{}'::jsonb, 3, 3600, true)->'result',
  atum.company_work_read((:'owner_a')::uuid, (:'co_1')::uuid),
  'company_work_admitted summary matches company_work_read verbatim'
);

select atum.company_work_admitted(
  :'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'settings', '{"enabled": true}'::jsonb, 5, 3600, true
) as cw_settings_ok \gset
select is(
  ((:'cw_settings_ok'::jsonb)#>>'{result,enabled}')::boolean,
  true,
  'company_work_admitted settings enables Company Work on co_1'
);

-- Designate mac_cw_host on co_1 so we can exercise host-authority, actions, host-release, host-erase, host-abandon.
select atum.company_work_host_designate(
  (:'owner_a')::uuid,
  jsonb_build_object(
    'requestId', gen_random_uuid(),
    'company', :'co_1',
    'companyProject', :'proj_1',
    'deviceServiceId', :'mac_cw_host',
    'enrollmentEpoch', 1,
    'environmentId', :'env_cw',
    'environmentKeySha256', encode(extensions.digest(convert_to(:'env_pem', 'UTF8'), 'sha256'), 'hex'),
    'workProjectId', 'proj_cw_0679',
    'workspaceDigest', repeat('a', 64),
    'rootDigest', repeat('b', 64),
    'homeId', :'home_cw',
    'resume', null,
    'custodyAttestation', 'dedicated_account_single_project',
    'nonce', md5(gen_random_uuid()::text),
    'iat', floor(extract(epoch from clock_timestamp()))::bigint
  ),
  (select identity_key_id from atum_private.device_services where device_service_id = (:'mac_cw_host')::uuid)
)#>>'{designation,id}' as cw_des_id \gset

select is(
  atum.company_work_admitted(
    :'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'host-authority', '{"memberAuthority":"approve"}'::jsonb, 5, 3600, true
  )#>>'{result,memberAuthority}',
  'approve',
  'company_work_admitted host-authority updates memberAuthority to approve'
);
select is(
  atum.company_work_admitted(
    :'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'actions', '{"thread":"thr_0679"}'::jsonb, 3, 3600, true
  )->'result',
  atum.company_work_directory((:'owner_a')::uuid, (:'co_1')::uuid, 'thr_0679'),
  'company_work_admitted actions matches company_work_directory verbatim'
);
select is(
  atum.company_work_admitted(
    :'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'host-release', '{}'::jsonb, 5, 3600, true
  )#>>'{result,state}',
  'released',
  'company_work_admitted host-release transitions designation to released'
);
select is(
  (atum.company_work_admitted(
    :'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'host-erase',
    jsonb_build_object('designationId', :'cw_des_id'), 5, 3600, true
  )#>>'{result,eraseAuthorized}')::boolean,
  true,
  'company_work_admitted host-erase authorizes erase on released designation'
);
select is(
  atum.company_work_admitted(
    :'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'host-abandon',
    jsonb_build_object('designationId', :'cw_des_id'), 5, 3600, true
  )#>>'{result,state}',
  'abandoned',
  'company_work_admitted host-abandon transitions designation to abandoned'
);

-- Read bucket already has 3 calls (p_execute=false, summary, actions); 4th hits limit 3.
select is(
  atum.company_work_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'summary', '{}'::jsonb, 3, 3600, true)->>'status',
  'rate_limited',
  'company_work_admitted enforces read bucket rate limit'
);
-- Manage bucket already has 5 calls (settings, host-authority, host-release, host-erase, host-abandon); 6th hits limit 5.
select atum.company_work_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'settings', '{"enabled":true}'::jsonb, 5, 3600, true) as cw_mgr_rl \gset
select is(
  (:'cw_mgr_rl'::jsonb)->>'status',
  'rate_limited',
  'company_work_admitted enforces manage bucket rate limit'
);
select ok(
  coalesce(((:'cw_mgr_rl'::jsonb)->>'retryAfterSeconds')::integer, 0) >= 1,
  'company_work_admitted rate_limited carries positive retryAfterSeconds'
);

-- ── 4. atum.company_work_client_identity_admitted(...) (14) ──────────────────────────────────
select throws_ok(
  format('select atum.company_work_client_identity_admitted(%L, %L, %L, %L::uuid, %L, %L::uuid, 1)',
    :'issuer', :'sub_a', 'internal', :'co_1', 'bogus', :'mac_cw_client'),
  'P0001', 'matrix_invalid', 'company_work_client_identity_admitted rejects invalid limit_kind'
);
select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_susp', 'internal', (:'co_1')::uuid, 'mint', (:'mac_cw_client')::uuid, 3),
  jsonb_build_object('status', 'refusal', 'error', 'authority_denied'),
  'company_work_client_identity_admitted maps suspended principal to refusal/authority_denied'
);
select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_pub', 'internal', (:'co_1')::uuid, 'mint', (:'mac_cw_client')::uuid, 3),
  jsonb_build_object('status', 'capability_off'),
  'company_work_client_identity_admitted denies public owner on internal target audience'
);
select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', null, 'mint', (:'mac_cw_client')::uuid, 3),
  jsonb_build_object('status', 'refusal', 'error', 'not_member'),
  'company_work_client_identity_admitted returns not_member for null companyId before rate limit'
);

select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'ticket', null, null, 1, 3600, false),
  jsonb_build_object('status', 'admitted', 'actorPrincipal', (:'owner_a')::uuid, 'client', null),
  'company_work_client_identity_admitted returns admitted and commits ticket bucket when p_lookup=false'
);

select atum.work_phone_device_identity((:'owner_a')::uuid, (:'mac_cw_client')::uuid) as legacy_desktop \gset
select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'mint', (:'mac_cw_client')::uuid, 3, 5, 3600, true),
  jsonb_build_object(
    'status', 'ok',
    'actorPrincipal', (:'owner_a')::uuid,
    'client', jsonb_build_object(
      'kind', 'desktop',
      'spkiB64u', (:'legacy_desktop'::jsonb)->>'identityKey',
      'keyId', (:'legacy_desktop'::jsonb)->>'identityKeyId'
    )
  ),
  'company_work_client_identity_admitted resolves active desktop client with exact key parity'
);

select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'mint', (:'mac_cw_client')::uuid, 99, 5, 3600, true),
  jsonb_build_object('status', 'ok', 'actorPrincipal', (:'owner_a')::uuid, 'client', null),
  'company_work_client_identity_admitted returns null client on mismatched desktop epoch'
);

select atum.work_phone_registration((:'owner_a')::uuid, (:'phone_2')::uuid) as legacy_phone \gset
select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'mint', (:'phone_2')::uuid, 1, 5, 3600, true),
  jsonb_build_object(
    'status', 'ok',
    'actorPrincipal', (:'owner_a')::uuid,
    'client', jsonb_build_object(
      'kind', 'ios',
      'spkiB64u', (:'legacy_phone'::jsonb)->>'identityKey',
      'keyId', (:'legacy_phone'::jsonb)->>'identityKeyId'
    )
  ),
  'company_work_client_identity_admitted resolves active iOS phone client with exact key parity'
);

select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'mint', (:'phone_1')::uuid, 1, 5, 3600, true),
  jsonb_build_object('status', 'ok', 'actorPrincipal', (:'owner_a')::uuid, 'client', null),
  'company_work_client_identity_admitted returns null client for revoked phone'
);

select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'mint', (:'phone_missing')::uuid, 1, 5, 3600, true),
  jsonb_build_object('status', 'ok', 'actorPrincipal', (:'owner_a')::uuid, 'client', null),
  'company_work_client_identity_admitted returns null client for unknown client UUID'
);

select is(
  (select sum(count)::integer from atum.rate_limits where bucket = 'company-work:' || :'owner_a' || ':mint'),
  5,
  'company-work mint bucket records all 5 admitted lookups'
);
select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'mint', (:'mac_cw_client')::uuid, 3, 5, 3600, true)->>'status',
  'rate_limited',
  'company_work_client_identity_admitted enforces mint bucket rate limit'
);
select is(
  (select sum(count)::integer from atum.rate_limits where bucket = 'company-work:' || :'owner_a' || ':ticket'),
  1,
  'company-work ticket bucket records the p_lookup=false admission'
);
select is(
  atum.company_work_client_identity_admitted(:'issuer', :'sub_a', 'internal', (:'co_1')::uuid, 'ticket', (:'mac_cw_client')::uuid, 3, 1, 3600, true)->>'status',
  'rate_limited',
  'company_work_client_identity_admitted enforces ticket bucket rate limit'
);

-- ── 5. atum.company_work_capabilities_list(p_actor) (6) ──────────────────────────────────────
select throws_ok(
  $$select atum.company_work_capabilities_list(null)$$,
  'P0001', 'matrix_invalid', 'company_work_capabilities_list rejects null actor'
);
select throws_ok(
  format('select atum.company_work_capabilities_list(%L::uuid)', :'owner_susp'),
  'P0001', 'matrix_denied', 'company_work_capabilities_list rejects suspended actor'
);
select is(
  atum.company_work_capabilities_list((:'owner_pub')::uuid),
  jsonb_build_object('audience', 'public', 'companies', '[]'::jsonb),
  'company_work_capabilities_list returns public audience and empty list for user without companies'
);

select atum.company_work_capabilities_list((:'owner_a')::uuid) as cap_list \gset
select is(
  (:'cap_list'::jsonb)->>'audience',
  'internal',
  'company_work_capabilities_list returns internal audience for internal owner'
);
select is(
  (select jsonb_object_agg(e->>'companyId', e->'workEnabled')
   from jsonb_array_elements((:'cap_list'::jsonb)->'companies') e),
  jsonb_build_object(:'co_1', true, :'co_2', false),
  'company_work_capabilities_list returns exact mixed workEnabled flags across companies'
);
select is(
  (select jsonb_object_agg(e->>'companyId', e->'workEnabled')
   from jsonb_array_elements((:'cap_list'::jsonb)->'companies') e),
  (select jsonb_object_agg(c->>'id', atum.company_work_read((:'owner_a')::uuid, (c->>'id')::uuid)->'workEnabled')
   from jsonb_array_elements(atum.company_workspace_command((:'owner_a')::uuid, 'list', null, '{}'::jsonb)->'companies') c),
  'company_work_capabilities_list matches company_workspace_command(list) + company_work_read verbatim'
);

select * from finish();
rollback;
