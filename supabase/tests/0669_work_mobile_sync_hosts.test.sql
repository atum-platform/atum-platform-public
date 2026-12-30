-- 0669: atum.work_mobile_sync_hosts(uuid, uuid) ACLs, principal gating, owner isolation,
-- company host restriction, liveness projection, host expiry/epoch guards, and p_target filtering.
\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select plan(40);

-- ── 1. Function metadata, security definer, pinned search_path, and ACLs ───────────────
select ok(
  exists (
    select 1 from pg_proc p
    join pg_language l on l.oid = p.prolang
    where p.oid = 'atum.work_mobile_sync_hosts(uuid,uuid)'::regprocedure
      and l.lanname = 'plpgsql'
      and p.prosecdef
      and p.proconfig @> array['search_path=""']
      and pg_get_function_arguments(p.oid) = 'p_owner uuid, p_target uuid DEFAULT NULL::uuid'
      and pg_get_function_result(p.oid) = 'jsonb'
  ),
  'work_mobile_sync_hosts is SECURITY DEFINER plpgsql with empty search_path and expected signature'
);

select ok(
  not has_function_privilege(r, 'atum.work_mobile_sync_hosts(uuid,uuid)', 'EXECUTE'),
  r || ' cannot execute work_mobile_sync_hosts'
)
from unnest(array['public', 'anon', 'authenticated']) r;

select ok(
  has_function_privilege('service_role', 'atum.work_mobile_sync_hosts(uuid,uuid)', 'EXECUTE'),
  'service_role can execute work_mobile_sync_hosts'
);

-- ── 2. Fixtures: two human owners, inactive human, non-human org, and Mac devices ──────
\set mac_a '06690000-0000-4000-8000-000000000001'
\set mac_b '06690000-0000-4000-8000-000000000002'
\set foreign_mac '06690000-0000-4000-8000-000000000003'
\set revoked_mac '06690000-0000-4000-8000-000000000004'
\set company '06690000-0000-4000-8000-000000000005'
\set inactive_human '06690000-0000-4000-8000-000000000006'
\set env_a '06690000-0000-4000-8000-000000000011'
\set env_b '06690000-0000-4000-8000-000000000012'
\set env_foreign '06690000-0000-4000-8000-000000000013'

select atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'MobileSyncOwnerA0669')->>'principal' as owner_a,
       atum.matrix_resolve_principal('https://auth.atumplatform.com/', 'MobileSyncOwnerB0669')->>'principal' as owner_b \gset

insert into atum.principals(id, kind, state) values
  (:'company', 'organization', 'active'),
  (:'inactive_human', 'human', 'suspended');

with macs as (
  select id, name, owner_id, st,
         extensions.gen_random_bytes(91) as identity,
         extensions.gen_random_bytes(91) as approval
  from (values
    (:'mac_a'::uuid,       'MacBook Pro', :'owner_a'::uuid, 'active'),
    (:'mac_b'::uuid,       'Mac Studio',  :'owner_a'::uuid, 'active'),
    (:'foreign_mac'::uuid, 'Foreign Mac', :'owner_b'::uuid, 'active'),
    (:'revoked_mac'::uuid, 'Revoked Mac', :'owner_a'::uuid, 'revoked')
  ) t(id, name, owner_id, st)
)
insert into atum_private.device_services (
  device_service_id, owner_principal, display_name, os_version, identity_key_spki, identity_key_id,
  approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id, matrix_fingerprint,
  enrollment_epoch, scopes, pinned_controller_keys, state, revoked_at, revoke_seq
)
select id, owner_id, name, '15.3',
       identity, atum_private.key_id(identity), approval, atum_private.key_id(approval),
       '@mac0669:atumplatform.com', 'MS' || replace(id::text, '-', ''), repeat('B', 43),
       2, array['terminal'], array[repeat('K', 43)], st,
       case when st = 'revoked' then clock_timestamp() else null end,
       case when st = 'revoked' then 1 else 0 end
from macs;

insert into atum_private.work_routes(device_service_id, enrollment_epoch, route_epoch, socket_path) values
  (:'mac_a', 2, 1, '/Users/nm/.atum/w/066900000001/g'),
  (:'mac_b', 2, 1, '/Users/nm/.atum/w/066900000002/g'),
  (:'foreign_mac', 2, 1, '/Users/nm/.atum/w/066900000003/g');

insert into atum_private.work_device_liveness(device_service_id, enrollment_epoch, route_epoch, tunnel_state) values
  (:'mac_a', 2, 1, 'online'),
  (:'mac_b', 2, 1, 'sleeping'),
  (:'foreign_mac', 2, 1, 'online');

insert into atum_private.work_desktop_peer_hosts (
  device_service_id, owner_principal, enrollment_epoch, route_epoch, environment_id, endpoint, expires_at
) values
  (:'mac_a', :'owner_a', 2, 3, :'env_a', 'https://maca.atumplatform.com', clock_timestamp() + interval '10 minutes'),
  (:'mac_b', :'owner_a', 2, 4, :'env_b', 'https://macb.atumplatform.com', clock_timestamp() + interval '10 minutes'),
  (:'foreign_mac', :'owner_b', 2, 5, :'env_foreign', 'https://foreign.atumplatform.com', clock_timestamp() + interval '10 minutes');

-- ── 3. Direct role execution checks (compatible with non-superuser CI login) ───────────
select pg_has_role(session_user, 'anon', 'SET') as can_set_anon,
       pg_has_role(session_user, 'authenticated', 'SET') as can_set_authenticated,
       pg_has_role(session_user, 'service_role', 'SET') as can_set_service_role \gset

\if :can_set_anon
set local role anon;
select throws_ok(
  format('select atum.work_mobile_sync_hosts(%L::uuid)', :'owner_a'),
  '42501', null, 'anon execution is rejected'
);
reset role;
\else
select ok(not has_function_privilege('anon', 'atum.work_mobile_sync_hosts(uuid,uuid)', 'EXECUTE'), 'anon execution denied (ACL)');
\endif

\if :can_set_authenticated
set local role authenticated;
select throws_ok(
  format('select atum.work_mobile_sync_hosts(%L::uuid)', :'owner_a'),
  '42501', null, 'authenticated execution is rejected'
);
reset role;
\else
select ok(not has_function_privilege('authenticated', 'atum.work_mobile_sync_hosts(uuid,uuid)', 'EXECUTE'), 'authenticated execution denied (ACL)');
\endif

-- ── 4. Principal validation: unknown, NULL, inactive human, non-human org denied ───────
\if :can_set_service_role
set local role service_role;
\endif

select is(atum.work_mobile_sync_hosts(gen_random_uuid()), '{"error":"caller_denied"}'::jsonb, 'unknown principal denied');
select is(atum.work_mobile_sync_hosts(null::uuid), '{"error":"caller_denied"}'::jsonb, 'null principal denied');
select is(atum.work_mobile_sync_hosts(:'inactive_human'), '{"error":"caller_denied"}'::jsonb, 'inactive human principal denied');
select is(atum.work_mobile_sync_hosts(:'company'), '{"error":"caller_denied"}'::jsonb, 'non-human organization principal denied');

-- ── 5. Directory snapshot: owner isolation, revoked excluded, exact keys, ordering ─────
select is(
  atum.work_mobile_sync_hosts(:'owner_a')->>'ownerPrincipal',
  :'owner_a',
  'returns requested ownerPrincipal'
);
select is(
  jsonb_array_length(atum.work_mobile_sync_hosts(:'owner_a')->'hosts'),
  2,
  'lists only owner_a active macOS hosts (excludes foreign and revoked)'
);
select is(
  (select array_agg(k order by k collate "C")
   from jsonb_object_keys(atum.work_mobile_sync_hosts(:'owner_a')->'hosts'->0) k),
  array['companyRestricted','deviceServiceId','displayName','enrollmentEpoch','host','lastSeenAt','livenessState'],
  'host entry has exact required keys'
);
select is(
  (select array_agg(k order by k collate "C")
   from jsonb_object_keys(atum.work_mobile_sync_hosts(:'owner_a')->'hosts'->0->'host') k),
  array['endpoint','enrollmentEpoch','environmentId','expiresAtMs','routeEpoch'],
  'nested host object has exact required keys'
);
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,deviceServiceId}', :'mac_a', 'first host sorted by deviceServiceId');
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,displayName}', 'MacBook Pro', 'first host displayName');
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,enrollmentEpoch}', '2', 'first host enrollmentEpoch');
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,livenessState}', 'online', 'online liveness projected');
select ok(
  (atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,lastSeenAt}') ~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$',
  'lastSeenAt formatted as ISO-8601 UTC'
);
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,companyRestricted}', 'false', 'non-company host has companyRestricted=false');
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,host,endpoint}', 'https://maca.atumplatform.com', 'live endpoint projected');
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,host,environmentId}', :'env_a', 'environmentId projected');
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,host,routeEpoch}', '3', 'routeEpoch projected');
select ok(
  ((atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,0,host,expiresAtMs}')::bigint) > 0,
  'expiresAtMs projected as positive epoch ms'
);
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,1,deviceServiceId}', :'mac_b', 'second host sorted by deviceServiceId');
select is(atum.work_mobile_sync_hosts(:'owner_a')#>>'{hosts,1,livenessState}', 'sleeping', 'sleeping liveness projected');

-- Owner isolation: owner_b only sees foreign_mac and never owner_a's hosts.
select is(jsonb_array_length(atum.work_mobile_sync_hosts(:'owner_b')->'hosts'), 1, 'owner_b sees only its own Mac');
select is(atum.work_mobile_sync_hosts(:'owner_b')#>>'{hosts,0,deviceServiceId}', :'foreign_mac', 'owner_b sees foreign_mac');

-- ── 6. Single-target p_target filter ───────────────────────────────────────────────────
select is(jsonb_array_length(atum.work_mobile_sync_hosts(:'owner_a', :'mac_b')->'hosts'), 1, 'p_target returns single matching row');
select is(atum.work_mobile_sync_hosts(:'owner_a', :'mac_b')#>>'{hosts,0,deviceServiceId}', :'mac_b', 'p_target matches mac_b');
select is(atum.work_mobile_sync_hosts(:'owner_a', :'foreign_mac')->'hosts', '[]'::jsonb, 'foreign p_target returns empty array');
select is(atum.work_mobile_sync_hosts(:'owner_a', :'revoked_mac')->'hosts', '[]'::jsonb, 'revoked p_target returns empty array');
select is(atum.work_mobile_sync_hosts(:'owner_a', gen_random_uuid())->'hosts', '[]'::jsonb, 'unknown p_target returns empty array');

reset role;

-- ── 7. Company restriction, stale epoch, expired host, and degraded/offline liveness ───
insert into atum_private.work_phone_company_hosts(device_service_id, company_principal)
values (:'mac_a', :'company');

\if :can_set_service_role
set local role service_role;
\endif
select is(atum.work_mobile_sync_hosts(:'owner_a', :'mac_a')#>>'{hosts,0,companyRestricted}', 'true', 'company host sets companyRestricted=true');
select is(atum.work_mobile_sync_hosts(:'owner_a', :'mac_a')#>'{hosts,0,host}', 'null'::jsonb, 'company host hides host advertisement');
reset role;

delete from atum_private.work_phone_company_hosts where device_service_id = :'mac_a';

-- Epoch mismatch in work_desktop_peer_hosts hides host.
update atum_private.work_desktop_peer_hosts set enrollment_epoch = 1 where device_service_id = :'mac_a';
\if :can_set_service_role
set local role service_role;
\endif
select is(atum.work_mobile_sync_hosts(:'owner_a', :'mac_a')#>'{hosts,0,host}', 'null'::jsonb, 'epoch-mismatched host is hidden');
reset role;

-- Expired work_desktop_peer_hosts hides host.
update atum_private.work_desktop_peer_hosts
   set enrollment_epoch = 2, expires_at = clock_timestamp() - interval '1 second'
 where device_service_id = :'mac_a';
\if :can_set_service_role
set local role service_role;
\endif
select is(atum.work_mobile_sync_hosts(:'owner_a', :'mac_a')#>'{hosts,0,host}', 'null'::jsonb, 'expired host is hidden');
reset role;

-- Degraded liveness projects as online; stale heartbeat (>5m) projects as offline.
update atum_private.work_device_liveness
   set tunnel_state = 'degraded', last_heartbeat_at = clock_timestamp() - interval '2 minutes'
 where device_service_id = :'mac_a';
\if :can_set_service_role
set local role service_role;
\endif
select is(atum.work_mobile_sync_hosts(:'owner_a', :'mac_a')#>>'{hosts,0,livenessState}', 'online', 'degraded liveness projects as online');
reset role;

update atum_private.work_device_liveness
   set tunnel_state = 'online', last_heartbeat_at = clock_timestamp() - interval '6 minutes'
 where device_service_id = :'mac_a';
\if :can_set_service_role
set local role service_role;
\endif
select is(atum.work_mobile_sync_hosts(:'owner_a', :'mac_a')#>>'{hosts,0,livenessState}', 'offline', 'stale heartbeat projects as offline');
reset role;

select * from finish();
rollback;
