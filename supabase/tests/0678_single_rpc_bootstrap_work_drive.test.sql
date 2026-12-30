-- 0678: Additive single-RPC hot-path wrappers for /me, owner location status,
-- Work Mobile Sync hosts/mint admission, and Drive Shares subject delegation.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(123);

-- ── 1. Function metadata, SECURITY DEFINER, pinned search_path, volatility, and ACLs (72) ───
create temp table rpc(signature text, expected_vol "char");
insert into rpc values
  ('atum.matrix_me_read(text,text)', 's'),
  ('atum.owner_location_report_status(uuid,text,text,text,text,text)', 'v'),
  ('atum.work_mobile_sync_hosts_admitted(text,text,text,integer,integer,boolean)', 'v'),
  ('atum.work_mobile_sync_mint_admitted(text,text,text,integer,integer)', 'v'),
  ('atum.drive_share_list_for_subject(text,text,text,integer,uuid)', 'v'),
  ('atum.drive_share_read_for_subject(text,text,uuid)', 'v'),
  ('atum.drive_share_prepare_for_subject(text,text,jsonb,jsonb)', 'v'),
  ('atum.drive_share_confirm_for_subject(text,text,uuid,jsonb,jsonb)', 'v'),
  ('atum.drive_share_revoke_for_subject(text,text,uuid,uuid)', 'v'),
  ('atum.drive_share_open_for_subject(text,text,uuid,text,text,jsonb)', 'v');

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
) from rpc, unnest(array['public', 'anon', 'authenticated', 'ledger_service', 'atum_drive_ingress']) r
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
  $$select atum.matrix_me_read('https://auth.atumplatform.com/', 'Anon0678')$$,
  '42501', null, 'anon execution of matrix_me_read is rejected'
);
reset role;
\else
select ok(not has_function_privilege('anon', 'atum.matrix_me_read(text,text)', 'EXECUTE'), 'anon denied (ACL)');
\endif

\if :can_set_authenticated
set local role authenticated;
select throws_ok(
  $$select atum.matrix_me_read('https://auth.atumplatform.com/', 'Auth0678')$$,
  '42501', null, 'authenticated execution of matrix_me_read is rejected'
);
reset role;
\else
select ok(not has_function_privilege('authenticated', 'atum.matrix_me_read(text,text)', 'EXECUTE'), 'authenticated denied (ACL)');
\endif

-- ── 2. atum.matrix_me_read(text, text) (9) ──────────────────────────────────────────────────
\set issuer 'https://auth.atumplatform.com/'
\set sub_a '01J0678XSERA00000000000001'
\set sub_b '01J0678USERB00000000000002'
\set sub_unseen '01J0678UNSEEN0000000000003'
\set sub_org '01J0678ORG0000000000000004'
\set sub_agent '01J0678AGENT00000000000005'
\set org_id '06780000-0000-4000-8000-000000000010'
\set agent_id '06780000-0000-4000-8000-000000000011'

select atum.matrix_resolve_principal(:'issuer', :'sub_a')->>'principal' as owner_a,
       atum.matrix_resolve_principal(:'issuer', :'sub_b')->>'principal' as owner_b \gset

insert into atum.principals(id, kind, state) values
  (:'org_id', 'organization', 'active'),
  (:'agent_id', 'agent', 'active');
insert into atum.principal_identities(issuer, subject, principal)
  values (:'issuer', :'sub_org', :'org_id');
insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
  values ((:'owner_a')::uuid, (:'agent_id')::uuid, :'issuer', :'sub_agent', '@agent0678:atumplatform.com');

select throws_ok(
  format('select atum.matrix_me_read(null, %L)', :'sub_a'),
  'P0001', 'matrix_invalid', 'matrix_me_read rejects null issuer'
);
select throws_ok(
  format('select atum.matrix_me_read(%L, %L)', :'issuer', ''),
  'P0001', 'matrix_invalid', 'matrix_me_read rejects empty subject'
);
select is(
  atum.matrix_me_read(:'issuer', :'sub_unseen'),
  null::jsonb,
  'matrix_me_read returns null for unseen subject (first sign-in fallback)'
);
select is(
  atum.matrix_me_read(:'issuer', :'sub_a'),
  null::jsonb,
  'matrix_me_read returns null when active human has no assigned alias yet'
);

-- Assign alias via matrix_resolve_principal_named and verify single-RPC read.
select atum.matrix_resolve_principal_named(:'issuer', :'sub_a', 'Alice 0678') as named_a \gset

select is(
  atum.matrix_me_read(:'issuer', :'sub_a'),
  jsonb_build_object(
    'issuer', :'issuer',
    'subject', :'sub_a',
    'principal', (:'owner_a')::uuid,
    'handle', atum.alias_of((:'owner_a')::uuid),
    'audience', 'public'
  ),
  'matrix_me_read returns exact identity, handle, and public audience in 1 RPC'
);

insert into atum_private.roster_audience_assignments(principal, audience, assigned_by, reason)
  values ((:'owner_a')::uuid, 'internal', 'pgtap_0678', 'verify internal audience');

select is(
  atum.matrix_me_read(:'issuer', :'sub_a')->>'audience',
  'internal',
  'matrix_me_read reflects internal roster audience immediately'
);

update atum.principals set state = 'suspended' where id = (:'owner_b')::uuid;
select throws_ok(
  format('select atum.matrix_me_read(%L, %L)', :'issuer', :'sub_b'),
  'P0001', 'matrix_denied', 'matrix_me_read refuses suspended human immediately'
);
select throws_ok(
  format('select atum.matrix_me_read(%L, %L)', :'issuer', :'sub_org'),
  'P0001', 'matrix_denied', 'matrix_me_read refuses non-human principal'
);
select throws_ok(
  format('select atum.matrix_me_read(%L, %L)', :'issuer', :'sub_agent'),
  'P0001', 'matrix_denied', 'matrix_me_read refuses matrix agent subject'
);

-- ── 3. atum.owner_location_report_status(...) (12) ──────────────────────────────────────────
\set missing_owner '06780000-0000-4000-8000-000000000099'

select throws_ok(
  $$select atum.owner_location_report_status(null, 'Hanoi', null, 'VN', null, 'edge')$$,
  'P0001', 'matrix_invalid', 'owner_location_report_status rejects null owner'
);
select throws_ok(
  format('select atum.owner_location_report_status(%L::uuid, %L, null, %L, null, %L)', :'missing_owner', 'Hanoi', 'VN', 'edge'),
  'P0001', 'matrix_denied', 'owner_location_report_status rejects unknown principal'
);
select is(
  atum.owner_location_report_status((:'owner_a')::uuid, 'Ho Chi Minh City', 'SG', 'vn', 'Asia/Ho_Chi_Minh', 'edge'),
  'accepted',
  'owner_location_report_status accepts valid edge report'
);
select is(
  atum.owner_location_read((:'owner_a')::uuid),
  jsonb_build_object('enabled', true, 'city', 'Ho Chi Minh City', 'region', 'SG', 'country', 'VN'),
  'owner_location_report_status persists normalized coarse location'
);
select is(
  atum.owner_location_report_status((:'owner_a')::uuid, 'Ho Chi Minh City', 'SG', 'VN', 'Asia/Ho_Chi_Minh', 'edge'),
  'accepted',
  'owner_location_report_status accepts identical repeat report'
);
select is(
  atum.owner_location_report_status((:'owner_a')::uuid, 'Hanoi', null, 'VNM', null, 'edge'),
  'invalid',
  'owner_location_report_status returns invalid for malformed country'
);
select is(
  atum.owner_location_report_status((:'owner_a')::uuid, 'Hanoi', null, 'VN', null, 'bogus'),
  'invalid',
  'owner_location_report_status returns invalid for unknown source'
);
select is(
  atum.owner_location_report_status((:'owner_a')::uuid, null, null, null, 'Not/A_Real_Zone', 'zone'),
  'invalid',
  'owner_location_report_status returns invalid for unknown timezone'
);
select is(
  atum.owner_location_report_status((:'owner_a')::uuid, null, null, null, 'Asia/Ho_Chi_Minh', 'zone'),
  'accepted',
  'owner_location_report_status accepts valid zone-only report'
);

select atum.owner_location_set_enabled((:'owner_a')::uuid, false) as _loc_off \gset
select is(
  atum.owner_location_report_status((:'owner_a')::uuid, 'Hanoi', null, 'VN', null, 'edge'),
  'disabled',
  'owner_location_report_status returns disabled directly when owner turned location off'
);
select is(
  atum.owner_location_read((:'owner_a')::uuid),
  jsonb_build_object('enabled', false),
  'disabled owner location stores nothing'
);

select atum.owner_location_set_enabled((:'owner_a')::uuid, true) as _loc_on \gset
select is(
  atum.owner_location_report_status((:'owner_a')::uuid, 'Hanoi', null, 'VN', null, 'edge'),
  'accepted',
  'owner_location_report_status accepts report again after re-enabling'
);

-- ── 4. atum.work_mobile_sync_{hosts,mint}_admitted(...) (19) ────────────────────────────────
\set sub_pub '01J0678PUB0000000000000006'
\set mac_a '06780000-0000-4000-8000-000000000021'
\set env_a '06780000-0000-4000-8000-000000000022'
\set caller_1 '06780000-0000-4000-8000-000000000031'
\set assertion_1 '06780000-0000-4000-8000-000000000041'
\set assertion_2 '06780000-0000-4000-8000-000000000042'
\set assertion_pub '06780000-0000-4000-8000-000000000043'
\set valid_session '{"masUser":"01J0678XSERA00000000000001","clientId":"01M4AFFPZJKYKMRFVGWZ1GP3FJ","sessionIds":["01J0678SESS000000000000001"]}'

select atum.matrix_resolve_principal(:'issuer', :'sub_pub')->>'principal' as owner_pub \gset

with key_bytes as (
  select extensions.gen_random_bytes(91) as identity, extensions.gen_random_bytes(91) as approval
)
insert into atum_private.device_services (
  device_service_id, owner_principal, display_name, os_version, identity_key_spki, identity_key_id,
  approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id, matrix_fingerprint,
  enrollment_epoch, scopes, pinned_controller_keys, state, revoked_at, revoke_seq
)
select (:'mac_a')::uuid, (:'owner_a')::uuid, 'MacBook 0678', '15.3',
       identity, atum_private.key_id(identity), approval, atum_private.key_id(approval),
       '@mac0678:atumplatform.com', 'MS0678MAC1', repeat('B', 43),
       2, array['terminal'], array[repeat('K', 43)], 'active', null, 0
from key_bytes;

insert into atum_private.work_routes(device_service_id, enrollment_epoch, route_epoch, socket_path)
  values ((:'mac_a')::uuid, 2, 1, '/Users/nm/.atum/w/067800000021/g');
insert into atum_private.work_device_liveness(device_service_id, enrollment_epoch, route_epoch, tunnel_state)
  values ((:'mac_a')::uuid, 2, 1, 'online');
insert into atum_private.work_desktop_peer_hosts(
  device_service_id, owner_principal, enrollment_epoch, route_epoch, environment_id, endpoint, expires_at
) values (
  (:'mac_a')::uuid, (:'owner_a')::uuid, 2, 3, (:'env_a')::uuid,
  'https://mac0678.atumplatform.com', clock_timestamp() + interval '10 minutes'
);

select throws_ok(
  format('select atum.work_mobile_sync_hosts_admitted(%L, %L, %L, 60, 60)', :'issuer', :'sub_a', 'bogus'),
  'P0001', 'matrix_invalid', 'work_mobile_sync_hosts_admitted rejects invalid target audience'
);
select throws_ok(
  format('select atum.work_mobile_sync_mint_admitted(%L, %L, %L, 0, 60)', :'issuer', :'sub_a', 'internal'),
  'P0001', 'matrix_invalid', 'work_mobile_sync_mint_admitted rejects invalid limit'
);

select is(
  atum.work_mobile_sync_hosts_admitted(:'issuer', :'sub_b', 'internal', 60, 60),
  jsonb_build_object('status', 'capability_off'),
  'work_mobile_sync_hosts_admitted maps suspended principal to capability_off'
);
select is(
  atum.work_mobile_sync_mint_admitted(:'issuer', :'sub_b', 'internal', 30, 60),
  jsonb_build_object('status', 'capability_off'),
  'work_mobile_sync_mint_admitted maps suspended principal to capability_off'
);

select is(
  atum.work_mobile_sync_hosts_admitted(:'issuer', :'sub_pub', 'internal', 60, 60),
  jsonb_build_object('status', 'capability_off'),
  'public owner denied on internal hosts_admitted'
);
select is(
  atum.work_mobile_sync_mint_admitted(:'issuer', :'sub_pub', 'internal', 30, 60),
  jsonb_build_object('status', 'capability_off'),
  'public owner denied on internal mint_admitted'
);
select is(
  (select count(*) from atum_private.work_desktop_peer_bindings where assertion_id = (:'assertion_pub')::uuid),
  0::bigint,
  'denied mint_admitted creates no peer binding'
);
select is(
  atum.work_mobile_sync_hosts_admitted(:'issuer', :'sub_pub', 'public', 60, 60)->>'status',
  'ok',
  'public owner admitted when target audience is public'
);

select is(
  atum.work_mobile_sync_hosts_admitted(:'issuer', :'sub_pub', 'public', 60, 60, false)->>'status',
  'invalid', 'invalid host framing is rejected after admission'
);
select is(
  (select sum(count)::integer from atum.rate_limits where bucket = 'work-mobile-sync:' || :'owner_pub' || ':hosts'),
  2, 'both directory and malformed GET requests count in the original hosts bucket'
);

select atum.work_mobile_sync_hosts_admitted(:'issuer', :'sub_a', 'internal', 1, 60) as hosts_ok \gset
select is(
  (:'hosts_ok'::jsonb)->>'status',
  'ok',
  'internal owner admitted on hosts_admitted'
);
select is(
  (:'hosts_ok'::jsonb)->'snapshot',
  atum.work_mobile_sync_hosts((:'owner_a')::uuid, null),
  'hosts_admitted snapshot matches work_mobile_sync_hosts verbatim'
);

select atum.work_mobile_sync_hosts_admitted(:'issuer', :'sub_a', 'internal', 1, 60) as hosts_rl \gset
select is(
  (:'hosts_rl'::jsonb)->>'status',
  'rate_limited',
  'hosts_admitted enforces rate limit inside same transaction'
);
select ok(
  coalesce(((:'hosts_rl'::jsonb)->>'retryAfterSeconds')::integer, 0) >= 1,
  'hosts_admitted rate_limited carries positive retryAfterSeconds'
);

select atum.work_mobile_sync_mint_admitted(:'issuer', :'sub_a', 'internal', 1, 60) as mint_ok \gset
select is(
  :'mint_ok'::jsonb,
  jsonb_build_object('status', 'admitted', 'ownerPrincipal', (:'owner_a')::uuid),
  'internal owner passes admission before MAS session lookup'
);
select atum.work_mobile_sync_mint((:'mint_ok'::jsonb->>'ownerPrincipal')::uuid,
  (:'mac_a')::uuid, (:'caller_1')::uuid, (:'assertion_1')::uuid, (:'valid_session')::jsonb) as minted \gset
select is(
  (select count(*) from atum_private.work_desktop_peer_bindings where assertion_id = (:'assertion_1')::uuid),
  1::bigint,
  '0675 mint persists the peer binding after admission'
);

select is(
  (select sum(count)::integer from atum.rate_limits where bucket = 'work-mobile-sync:' || :'owner_a' || ':mint'),
  1, 'admission and canonical mint charge exactly once in the original mint bucket'
);
select atum.work_mobile_sync_mint_admitted(:'issuer', :'sub_a', 'internal', 1, 60) as mint_rl \gset
select is(
  (:'mint_rl'::jsonb)->>'status',
  'rate_limited',
  'mint_admitted enforces the shared mint bucket'
);
select is(
  (select count(*) from atum_private.work_desktop_peer_bindings where assertion_id = (:'assertion_2')::uuid),
  0::bigint,
  'rate-limited mint_admitted creates no peer binding'
);

-- ── 5. atum.drive_share_*_for_subject(...) (10) ──────────────────────────────────────────────
\set grant_missing '06780000-0000-4000-8000-000000000051'
\set req_id '06780000-0000-4000-8000-000000000052'
\set prepare_input '{"requestId":"06780000-0000-4000-8000-000000000052","roomId":"!room:atumplatform.com","recipientMatrixUser":"@bob:atumplatform.com","itemId":"not-a-valid-item"}'
\set confirm_input '{"grantId":"06780000-0000-4000-8000-000000000051","roomId":"!room:atumplatform.com","matrixTransactionId":"atum-ds-0678","eventId":"$evt0678"}'

select throws_ok(
  format('select atum.drive_share_list_for_subject(%L, %L, %L, 50, null)', :'issuer', :'sub_b', 'grantor'),
  'P0001', 'matrix_denied', 'drive_share_list_for_subject refuses suspended subject'
);
select throws_ok(
  format('select atum.drive_share_read_for_subject(%L, %L, %L::uuid)', :'issuer', :'sub_b', :'grant_missing'),
  'P0001', 'matrix_denied', 'drive_share_read_for_subject refuses suspended subject'
);

select atum.drive_share_prepare_for_subject(:'issuer', :'sub_a', (:'prepare_input')::jsonb, null) as prep_needs \gset
select is(
  ((:'prep_needs'::jsonb)->>'needsHumanRecord')::boolean,
  true,
  'drive_share_prepare_for_subject signals needsHumanRecord when human_matrix_users row is absent'
);
select is(
  (:'prep_needs'::jsonb)->>'actorPrincipal',
  :'owner_a',
  'drive_share_prepare_for_subject returns resolved actorPrincipal for recording'
);

insert into atum_private.human_matrix_users(principal, issuer, mas_user, matrix_user)
  values ((:'owner_a')::uuid, :'issuer', :'sub_a', '@alice0678:atumplatform.com');

select is(
  atum.drive_share_prepare_for_subject(:'issuer', :'sub_a', (:'prepare_input')::jsonb, null)->>'reason',
  'item_not_owned',
  'drive_share_prepare_for_subject delegates to drive_share_prepare once human_matrix_users exists'
);
select is(
  atum.drive_share_list_for_subject(:'issuer', :'sub_a', 'grantor', 50, null),
  atum.drive_share_list((:'owner_a')::uuid, 'grantor', 50, null),
  'drive_share_list_for_subject matches drive_share_list verbatim'
);
select is(
  atum.drive_share_read_for_subject(:'issuer', :'sub_a', (:'grant_missing')::uuid),
  atum.drive_share_read((:'owner_a')::uuid, (:'grant_missing')::uuid),
  'drive_share_read_for_subject matches drive_share_read verbatim'
);
select is(
  atum.drive_share_confirm_for_subject(:'issuer', :'sub_a', (:'grant_missing')::uuid, (:'confirm_input')::jsonb, null),
  atum.drive_share_confirm((:'owner_a')::uuid, (:'grant_missing')::uuid, (:'confirm_input')::jsonb, null),
  'drive_share_confirm_for_subject matches drive_share_confirm verbatim'
);
select is(
  atum.drive_share_revoke_for_subject(:'issuer', :'sub_a', (:'grant_missing')::uuid, (:'req_id')::uuid),
  atum.drive_share_revoke((:'owner_a')::uuid, (:'grant_missing')::uuid, (:'req_id')::uuid),
  'drive_share_revoke_for_subject matches drive_share_revoke verbatim'
);
select is(
  atum.drive_share_open_for_subject(:'issuer', :'sub_a', (:'grant_missing')::uuid, null, null, null),
  atum.drive_share_open((:'owner_a')::uuid, (:'grant_missing')::uuid, null, null, null),
  'drive_share_open_for_subject matches drive_share_open verbatim'
);

-- An audience outage can never turn on beta access or hide a verified identity.
create or replace function atum_private.roster_audience(p_principal uuid)
returns text language plpgsql stable set search_path = pg_catalog, pg_temp as $$
begin
  raise exception 'test audience outage';
end $$;
select is(
  atum.matrix_me_read(:'issuer', :'sub_a'),
  atum.matrix_identity_handle(:'issuer', :'sub_a') || jsonb_build_object('audience', null),
  'me retains the verified identity with no audience when the optional lookup fails'
);

select * from finish();
rollback;
