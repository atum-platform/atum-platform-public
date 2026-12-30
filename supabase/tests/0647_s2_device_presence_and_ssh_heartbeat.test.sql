\set ON_ERROR_STOP on
begin;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();

-- REQ-MAC-CONNECTIVITY-RELIABILITY-01 Wave 1:
-- Server-owned S2 SSH liveness ledger (atum_private.ssh_device_liveness),
-- authenticated owner heartbeat RPC (atum.device_service_ssh_heartbeat), and
-- live S2 Work + SSH presence synthesis in atum_private.device_service_json.

\ir fixtures/0536_work_relay.inline-seed.sql

create function pg_temp.ssh_host_key() returns text language sql immutable as $$
  select 'ssh-ed25519 ' || encode('\x0000000b7373682d6564323535313900000020'::bytea || decode(repeat('47', 32), 'hex'), 'base64')
$$;

create function pg_temp.ssh_enroll_dev(p_dev uuid, p_owner uuid default current_setting('w.owner')::uuid, p_epoch int default 1) returns text language plpgsql as $$
declare
  v_label text := replace(gen_random_uuid()::text, '-', '');
  v_host text;
begin
  insert into atum_private.mac_routes (device, owner, label, tunnel_id, dns_id, state)
  values (p_dev, p_owner, v_label, gen_random_uuid()::text, replace(gen_random_uuid()::text, '-', ''), 'prepared')
  on conflict (device) do update set
    owner = excluded.owner,
    label = excluded.label,
    tunnel_id = excluded.tunnel_id,
    dns_id = excluded.dns_id,
    state = 'prepared';
  v_host := atum_private.mac_route_host(v_label);
  perform atum.device_ssh_enroll(
    p_owner,
    jsonb_build_object(
      'operation', 'ssh_enroll',
      'deviceServiceId', p_dev::text,
      'enrollmentEpoch', p_epoch,
      'host', v_host,
      'user', 'nm',
      'hostKey', pg_temp.ssh_host_key()
    )
  );
  return v_host;
end $$;

create function pg_temp.ssh_hb(
  p_dev text,
  p_state text default 'online',
  p_epoch int default 1,
  p_owner uuid default current_setting('w.owner')::uuid,
  p_extra jsonb default '{}'::jsonb
) returns jsonb language sql as $$
  select atum.device_service_ssh_heartbeat(
    p_owner,
    jsonb_build_object(
      'operation', 'ssh_heartbeat',
      'deviceServiceId', p_dev,
      'enrollmentEpoch', p_epoch,
      'tunnelState', p_state
    ) || p_extra
  )
$$;

create function pg_temp.work_hb(
  p_dev text,
  p_state text default 'online',
  p_owner uuid default current_setting('w.owner')::uuid,
  p_epoch int default 1
) returns jsonb language sql as $$
  select atum.device_service_work_heartbeat(
    p_owner,
    jsonb_build_object(
      'operation', 'work_heartbeat',
      'deviceServiceId', p_dev,
      'accountId', p_owner::text,
      'routeEpoch', p_epoch,
      'tunnelState', p_state
    )
  )
$$;

create function pg_temp.dev_record(p_dev text, p_owner uuid default current_setting('w.owner')::uuid) returns jsonb language sql as $$
  select elem
  from jsonb_array_elements(atum.device_services_list(p_owner)->'deviceServices') elem
  where elem->>'deviceServiceId' = p_dev
$$;

-- ── 1. Standing Rule #1: RLS, ACLs, and SECURITY DEFINER fences ──────────────────────────────────────────────────────
select ok(
  (select relrowsecurity from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'atum_private' and c.relname = 'ssh_device_liveness'),
  'ssh_device_liveness has RLS enabled');

select ok(
  not has_table_privilege('anon', 'atum_private.ssh_device_liveness', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.ssh_device_liveness', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.ssh_device_liveness', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.ssh_device_liveness', 'INSERT')
  and not has_table_privilege('service_role', 'atum_private.ssh_device_liveness', 'UPDATE')
  and not has_table_privilege('service_role', 'atum_private.ssh_device_liveness', 'DELETE')
  and not has_table_privilege('ledger_service', 'atum_private.ssh_device_liveness', 'SELECT')
  and not has_table_privilege('atum_drive_ingress', 'atum_private.ssh_device_liveness', 'SELECT'),
  'ssh_device_liveness is revoked from all direct roles');

select ok(
  has_function_privilege('service_role', 'atum.device_service_ssh_heartbeat(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.device_service_ssh_heartbeat(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_ssh_heartbeat(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum.device_service_ssh_heartbeat(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', 'atum.device_service_ssh_heartbeat(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.ssh_device_liveness_device_revoked()', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.device_service_json(atum_private.device_services)', 'EXECUTE'),
  'only service_role executes device_service_ssh_heartbeat; private helpers stay private');

select is((
  select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum'
    and p.proname = 'device_service_ssh_heartbeat'
    and p.prosecdef
    and p.proconfig @> array['search_path=pg_catalog, pg_temp']
), 1, 'device_service_ssh_heartbeat is SECURITY DEFINER with fixed search_path');

-- ── 2. Baseline: unheartbeated S2 Mac omits presence, sourceProtocol, sources ────────────────────────────────────────
select ok(
  not (pg_temp.dev_record(current_setting('w.dev')) ? 'presence')
  and not (pg_temp.dev_record(current_setting('w.dev')) ? 'sourceProtocol')
  and not (pg_temp.dev_record(current_setting('w.dev')) ? 'sources'),
  'unheartbeated S2 Mac omits presence, sourceProtocol, and sources');

-- ── 3. Standing Rule #1 input validation & forged-timestamp rejection ────────────────────────────────────────────────
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1, current_setting('w.owner')::uuid, '{"lastHeartbeatAt":123}'::jsonb)$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat refuses client-supplied lastHeartbeatAt');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1, current_setting('w.owner')::uuid, '{"recordedAt":123}'::jsonb)$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat refuses client-supplied recordedAt');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1, current_setting('w.owner')::uuid, '{"lastSeenAt":123}'::jsonb)$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat refuses client-supplied lastSeenAt');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1, current_setting('w.owner')::uuid, '{"owner":"x"}'::jsonb)$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat refuses extra owner field');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'degraded', 1)$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat rejects unsupported tunnelState degraded');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 0)$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat rejects zero enrollmentEpoch');
select is(pg_temp.err($q$select atum.device_service_ssh_heartbeat(current_setting('w.owner')::uuid, jsonb_build_object('operation', 'ssh_heartbeat', 'deviceServiceId', current_setting('w.dev'), 'enrollmentEpoch', '1', 'tunnelState', 'online'))$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat rejects string enrollmentEpoch');
select is(pg_temp.err($q$select atum.device_service_ssh_heartbeat(current_setting('w.owner')::uuid, jsonb_build_object('operation', 'ssh_heartbeat', 'deviceServiceId', 'not-a-uuid', 'enrollmentEpoch', 1, 'tunnelState', 'online'))$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat rejects malformed deviceServiceId');
select is(pg_temp.err($q$select atum.device_service_ssh_heartbeat(current_setting('w.owner')::uuid, jsonb_build_object('operation', 'ssh_heartbeat', 'enrollmentEpoch', 1, 'tunnelState', 'online'))$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat rejects missing deviceServiceId');
select is(pg_temp.err($q$select atum.device_service_ssh_heartbeat(current_setting('w.owner')::uuid, null)$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat rejects null input');
select is(pg_temp.err($q$select atum.device_service_ssh_heartbeat(current_setting('w.owner')::uuid, '{"operation":"other","deviceServiceId":"e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d","enrollmentEpoch":1,"tunnelState":"online"}'::jsonb)$q$),
  'P0001:matrix_invalid:invalid', 'ssh_heartbeat rejects wrong operation');

-- ── 4. Active SSH enrollment guard & owner isolation ─────────────────────────────────────────────────────────────────
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1)$q$),
  'P0001:matrix_denied:not_eligible', 'ssh_heartbeat refuses device without active SSH enrollment');

-- Enroll w.dev for native SSH (mac_routes prepared + device_ssh_enroll active)
select ok(pg_temp.ssh_enroll_dev(current_setting('w.dev')::uuid) is not null, 'w.dev enrolled for native SSH');

select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1, current_setting('w.other')::uuid)$q$),
  'P0001:matrix_denied', 'ssh_heartbeat refuses foreign owner');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1, current_setting('w.a1')::uuid)$q$),
  'P0001:matrix_denied', 'ssh_heartbeat refuses agent principal');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1, null)$q$),
  'P0001:matrix_denied', 'ssh_heartbeat refuses null owner');
select is(pg_temp.err($q$select pg_temp.ssh_hb(gen_random_uuid()::text, 'online', 1)$q$),
  'P0001:matrix_denied', 'ssh_heartbeat refuses unknown deviceServiceId');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 2)$q$),
  'P0001:matrix_denied:stale_enrollment', 'ssh_heartbeat refuses mismatched enrollmentEpoch');

-- ── 5. Valid SSH heartbeat, server-stamped timestamp, and presence synthesis ─────────────────────────────────────────
select set_config('t.before_ms', pg_temp.now_ms()::text, true);
set local role service_role;
select set_config('t.ssh_reply', pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1)::text, true);
reset role;
select set_config('t.after_ms', pg_temp.now_ms()::text, true);

select is(current_setting('t.ssh_reply')::jsonb->>'ok', 'true', 'ssh_heartbeat returns ok=true');
select ok(
  (current_setting('t.ssh_reply')::jsonb->>'recordedAt')::bigint
    between current_setting('t.before_ms')::bigint and current_setting('t.after_ms')::bigint,
  'ssh_heartbeat stamps recordedAt exclusively from server clock_timestamp()');
select is(
  (select array_agg(k order by k) from jsonb_object_keys(current_setting('t.ssh_reply')::jsonb) k),
  array['ok', 'recordedAt'],
  'ssh_heartbeat reply has exact keys ok and recordedAt');

select is(
  pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,connected}',
  'true',
  'device_service_json synthesizes presence.connected=true from fresh ssh_heartbeat');
select is(
  (pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,lastSeenAt}')::bigint,
  (current_setting('t.ssh_reply')::jsonb->>'recordedAt')::bigint,
  'device_service_json synthesizes presence.lastSeenAt from server-stamped ssh_heartbeat');
select ok(
  not (pg_temp.dev_record(current_setting('w.dev')) ? 'sourceProtocol')
  and not (pg_temp.dev_record(current_setting('w.dev')) ? 'sources'),
  'S2 ssh_heartbeat never forges sourceProtocol or sources');
select is(
  (select array_agg(k order by k collate "C") from jsonb_object_keys(pg_temp.dev_record(current_setting('w.dev'))) k),
  array[
    'approvalKeyId', 'createdAt', 'deviceServiceId', 'displayName', 'enrollmentEpoch',
    'identityKeyId', 'matrix', 'pinnedControllerKeys', 'platform', 'presence',
    'revokeSeq', 'revokedAt', 'rotatedAt', 'scopes', 'state'
  ],
  'device_service_json adds zero new top-level keys (strict 0.20.77 / v1.0.12 schema freeze)');

-- Transition to sleeping -> connected=false while preserving lastSeenAt
set local role service_role;
select set_config('t.sleep_reply', pg_temp.ssh_hb(current_setting('w.dev'), 'sleeping', 1)::text, true);
reset role;
select is(pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,connected}', 'false',
  'ssh_heartbeat sleeping flips presence.connected=false');
select is((pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,lastSeenAt}')::bigint,
  (current_setting('t.sleep_reply')::jsonb->>'recordedAt')::bigint,
  'ssh_heartbeat sleeping preserves server-stamped lastSeenAt');

-- Transition to offline -> connected=false
set local role service_role;
select set_config('t.off_reply', pg_temp.ssh_hb(current_setting('w.dev'), 'offline', 1)::text, true);
reset role;
select is(pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,connected}', 'false',
  'ssh_heartbeat offline keeps presence.connected=false');

-- Transition back to online, then age past 90s -> expires to connected=false
set local role service_role;
select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1);
reset role;
update atum_private.ssh_device_liveness
set last_heartbeat_at = clock_timestamp() - interval '91 seconds'
where device_service_id = current_setting('w.dev')::uuid;
select is(pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,connected}', 'false',
  'ssh_heartbeat expires to presence.connected=false after 90 seconds');
select ok((pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,lastSeenAt}')::bigint > 0,
  'expired ssh_heartbeat still reports lastSeenAt');

-- ── 6. 0606 Work heartbeat synthesis + combined Work/SSH liveness ────────────────────────────────────────────────────
set local role service_role;
select set_config('t.work_reply', pg_temp.work_hb(current_setting('w.dev2'), 'online')::text, true);
reset role;
select is(pg_temp.dev_record(current_setting('w.dev2'))#>>'{presence,connected}', 'true',
  'device_service_json synthesizes presence.connected=true from 0606 work_device_liveness alone');
select is((pg_temp.dev_record(current_setting('w.dev2'))#>>'{presence,lastSeenAt}')::bigint,
  (current_setting('t.work_reply')::jsonb->>'lastHeartbeatAt')::bigint,
  'device_service_json synthesizes presence.lastSeenAt from 0606 work_device_liveness');
select ok(
  not (pg_temp.dev_record(current_setting('w.dev2')) ? 'sourceProtocol')
  and not (pg_temp.dev_record(current_setting('w.dev2')) ? 'sources'),
  '0606 work_device_liveness never forges sourceProtocol or sources');

-- Combined: w.dev has expired SSH (91s ago) + fresh Work online -> connected=true, lastSeenAt=work_ms
set local role service_role;
select set_config('t.w1_reply', pg_temp.work_hb(current_setting('w.dev'), 'online')::text, true);
reset role;
select is(pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,connected}', 'true',
  'fresh Work heartbeat keeps combined Mac connected even when SSH heartbeat is expired');
select is((pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,lastSeenAt}')::bigint,
  (current_setting('t.w1_reply')::jsonb->>'lastHeartbeatAt')::bigint,
  'combined Mac lastSeenAt takes max(work_ms, ssh_ms)');

-- Combined: Work sleeping 60s ago + fresh SSH online -> connected=true, lastSeenAt=ssh_ms
update atum_private.work_device_liveness
set tunnel_state = 'sleeping', last_heartbeat_at = clock_timestamp() - interval '60 seconds'
where device_service_id = current_setting('w.dev')::uuid;
set local role service_role;
select set_config('t.s1_reply', pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1)::text, true);
reset role;
select is(pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,connected}', 'true',
  'fresh SSH heartbeat keeps combined Mac connected even when Work tunnel is sleeping');
select is((pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,lastSeenAt}')::bigint,
  (current_setting('t.s1_reply')::jsonb->>'recordedAt')::bigint,
  'combined Mac lastSeenAt updates to fresher SSH heartbeat');

-- Work 90s expiry on w.dev2
update atum_private.work_device_liveness
set last_heartbeat_at = clock_timestamp() - interval '91 seconds'
where device_service_id = current_setting('w.dev2')::uuid;
select is(pg_temp.dev_record(current_setting('w.dev2'))#>>'{presence,connected}', 'false',
  '0606 work_device_liveness expires to presence.connected=false after 90 seconds');

-- ── 7. Superseding 28-day-stale S1 fleet_observed_at + Legacy S1 fallback ────────────────────────────────────────────
-- Keep assertions in the outer transaction. Rolling back a savepoint also
-- rolls back pgTAP bookkeeping, leaving finish() short of the emitted count.
insert into atum_private.cloud_controllers(id) values ('06470000-0000-4000-8000-0000000000c1');
insert into atum.matrix_executors(id, owner, agent, device, operation_id, state)
values (
  '06470000-0000-4000-8000-0000000000e1',
  current_setting('w.owner')::uuid,
  current_setting('w.a1')::uuid,
  'EXEC_0647',
  gen_random_uuid(),
  'active'
);
insert into atum_private.cloud_enrollments(executor, controller, owner, agent, kind, request_id, request_hash, disclosure_version, state, trust)
values (
  '06470000-0000-4000-8000-0000000000e1',
  '06470000-0000-4000-8000-0000000000c1',
  current_setting('w.owner')::uuid,
  current_setting('w.a1')::uuid,
  'cloud',
  gen_random_uuid(),
  repeat('a', 64),
  1,
  'active',
  'trusted'
);

-- Stale 28-day S1 row on w.dev is superseded by fresh S2 ssh_heartbeat
update atum_private.device_services set
  fleet_controller = '06470000-0000-4000-8000-0000000000c1',
  fleet_executor = '06470000-0000-4000-8000-0000000000e1',
  fleet_connection = '06470000-0000-4000-8000-00000000c001',
  fleet_started_at = pg_temp.now_ms() - 28::bigint * 86400 * 1000,
  fleet_observed_at = pg_temp.now_ms() - 28::bigint * 86400 * 1000,
  fleet_connected = false,
  fleet_sources = null
where device_service_id = current_setting('w.dev')::uuid;

select is(pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,connected}', 'true',
  'fresh S2 ssh_heartbeat supersedes 28-day-stale S1 disconnected fleet row');
select is((pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,lastSeenAt}')::bigint,
  (current_setting('t.s1_reply')::jsonb->>'recordedAt')::bigint,
  'fresh S2 ssh_heartbeat timestamp supersedes 28-day-stale S1 fleet_observed_at');
select ok(
  not (pg_temp.dev_record(current_setting('w.dev')) ? 'sourceProtocol')
  and not (pg_temp.dev_record(current_setting('w.dev')) ? 'sources'),
  'superseded stale S1 row without fleet_sources still omits sourceProtocol and sources');

-- Pure legacy S1 Mac (delete w.dev2 work_device_liveness and populate fresh S1 fleet + sources)
delete from atum_private.work_device_liveness where device_service_id = current_setting('w.dev2')::uuid;
select set_config('t.s1_obs', (pg_temp.now_ms() - 5000)::text, true);
update atum_private.device_services set
  fleet_controller = '06470000-0000-4000-8000-0000000000c1',
  fleet_executor = '06470000-0000-4000-8000-0000000000e1',
  fleet_connection = '06470000-0000-4000-8000-00000000c002',
  fleet_started_at = current_setting('t.s1_obs')::bigint,
  fleet_observed_at = current_setting('t.s1_obs')::bigint,
  fleet_connected = true,
  fleet_sources = '{"messages":"ready","browser":"needs_permission","location":"off","folders":"ready"}'::jsonb
where device_service_id = current_setting('w.dev2')::uuid;

select is(pg_temp.dev_record(current_setting('w.dev2'))#>>'{presence,connected}', 'true',
  'legacy S1 fleet fallback still reports presence.connected=true');
select is((pg_temp.dev_record(current_setting('w.dev2'))#>>'{presence,lastSeenAt}')::bigint,
  current_setting('t.s1_obs')::bigint,
  'legacy S1 fleet fallback preserves exact fleet_observed_at');
select is(pg_temp.dev_record(current_setting('w.dev2'))->>'sourceProtocol', '1',
  'legacy S1 fleet fallback preserves sourceProtocol=1 when fleet_sources is present');
select is(pg_temp.dev_record(current_setting('w.dev2'))#>>'{sources,messages}', 'ready',
  'legacy S1 fleet fallback preserves sources payload verbatim');
update atum_private.device_services set
  fleet_controller = null, fleet_executor = null, fleet_connection = null,
  fleet_started_at = null, fleet_observed_at = null, fleet_connected = null
where device_service_id = current_setting('w.dev')::uuid;

-- ── 8. Lifecycle triggers: mac_routes teardown, epoch rotation, SSH revoke, scope strip, device revoke ──────────────
update atum_private.mac_routes set state = 'teardown_pending' where device = current_setting('w.dev')::uuid;
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1)$q$),
  'P0001:matrix_denied:not_eligible', 'ssh_heartbeat refuses device whose mac_routes is teardown_pending');
select is(pg_temp.dev_record(current_setting('w.dev'))#>>'{presence,connected}', 'false',
  'device_service_json stops reporting ssh_online once mac_routes leaves prepared');
update atum_private.mac_routes set state = 'prepared' where device = current_setting('w.dev')::uuid;

update atum_private.device_services
set enrollment_epoch = 2, rotated_at = clock_timestamp()
where device_service_id = current_setting('w.dev')::uuid;
select is((select count(*)::int from atum_private.ssh_device_liveness where device_service_id = current_setting('w.dev')::uuid),
  0, 'enrollment_epoch rotation trigger deletes ssh_device_liveness row');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 1)$q$),
  'P0001:matrix_denied:stale_enrollment', 'old epoch heartbeat denied after rotation');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 2)$q$),
  'P0001:matrix_denied:not_eligible', 'new epoch heartbeat denied until ssh_enroll refreshes ssh_epoch');

-- Re-establish a real heartbeat before each destructive transition.
select pg_temp.ssh_enroll_dev(current_setting('w.dev')::uuid, p_epoch => 2);
select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 2);
select atum.device_ssh_revoke(
  current_setting('w.owner')::uuid,
  jsonb_build_object('operation', 'ssh_revoke', 'deviceServiceId', current_setting('w.dev'))
);
select is((select count(*)::int from atum_private.ssh_device_liveness where device_service_id = current_setting('w.dev')::uuid),
  0, 'device_ssh_revoke trigger deletes ssh_device_liveness row');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 2)$q$),
  'P0001:matrix_denied:not_eligible', 'ssh_heartbeat denied after device_ssh_revoke');

select pg_temp.ssh_enroll_dev(current_setting('w.dev')::uuid, p_epoch => 2);
select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 2);
update atum_private.device_services set scopes = array['files'] where device_service_id = current_setting('w.dev')::uuid;
select is((select count(*)::int from atum_private.ssh_device_liveness where device_service_id = current_setting('w.dev')::uuid),
  0, 'stripping terminal scope deletes ssh_device_liveness row');

update atum_private.device_services set scopes = array['terminal'] where device_service_id = current_setting('w.dev')::uuid;
select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 2);
select atum.device_service_revoke(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid);
select is((select count(*)::int from atum_private.ssh_device_liveness where device_service_id = current_setting('w.dev')::uuid),
  0, 'device_service_revoke trigger deletes ssh_device_liveness row');
select is(pg_temp.err($q$select pg_temp.ssh_hb(current_setting('w.dev'), 'online', 2)$q$),
  'P0001:matrix_denied:revoked', 'ssh_heartbeat denied on revoked device');
select ok(not (pg_temp.dev_record(current_setting('w.dev')) ? 'presence'),
  'revoked S2 device without S1 fleet omits presence after liveness cleanup');

select * from finish();
rollback;
