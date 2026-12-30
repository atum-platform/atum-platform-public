\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
select no_plan();

-- REQ-SUBSCRIPTION-RELAY-10X-01 Slice 1:
-- Server-owned Mac heartbeat liveness, live-ranked work_mac_order,
-- merged single-RPC work_plan_eligibility_with_machines_read,
-- single-RPC work_account_snapshot, and consolidated matrix_agents_model_bootstrap.

\ir fixtures/0536_work_relay.inline-seed.sql

create function pg_temp.hb(
  p_dev text,
  p_state text default 'online',
  p_rtt integer default null,
  p_owner uuid default current_setting('w.owner')::uuid,
  p_extra jsonb default '{}',
  p_epoch integer default 1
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
      || case when p_rtt is null then '{}'::jsonb else jsonb_build_object('avgRttMs', p_rtt) end
      || p_extra
  )
$$;

create function pg_temp.plan_report(
  p_dev text,
  p_provider text,
  p_models jsonb,
  p_state text default 'connected',
  p_observed bigint default null
) returns jsonb language sql as $$
  select atum.device_service_work_subscription_report(
    current_setting('w.owner')::uuid,
    jsonb_build_object(
      'operation', 'work_subscription_report',
      'deviceServiceId', p_dev,
      'accountId', current_setting('w.owner'),
      'routeEpoch', 1,
      'provider', p_provider,
      'state', p_state,
      'observedAt', coalesce(p_observed, pg_temp.now_ms() + 1000),
      'models', p_models
    )
  )
$$;

create function pg_temp.t3_publish(p_dev text) returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_set(
    current_setting('w.owner')::uuid,
    p_dev::uuid,
    'https://mac.work.test/mcp',
    'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.cc',
    1,
    pg_temp.now_ms() + 600000
  )
$$;

create function pg_temp.order_ids() returns jsonb language sql as $$
  select coalesce(jsonb_agg(device_service_id order by ord), '[]'::jsonb)
  from atum_private.work_mac_order(current_setting('w.owner')::uuid)
$$;

-- ── 1. Standing Rule #1: server-owned table RLS, ACLs, and SECURITY DEFINER fences ───────────────────────────────────
select ok(
  (select relrowsecurity from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'atum_private' and c.relname = 'work_device_liveness'),
  'work_device_liveness has RLS enabled');

select ok(
  not has_table_privilege('anon', 'atum_private.work_device_liveness', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.work_device_liveness', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.work_device_liveness', 'SELECT')
  and not has_table_privilege('anon', 'atum_private.work_device_liveness', 'INSERT')
  and not has_table_privilege('authenticated', 'atum_private.work_device_liveness', 'UPDATE'),
  'work_device_liveness is revoked from all direct roles');

select ok(
  has_function_privilege('service_role', 'atum.device_service_work_heartbeat(uuid,jsonb)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.device_service_work_plan_eligibility_with_machines_read(uuid,uuid,text[])', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.device_service_work_account_snapshot(uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.matrix_agents_model_bootstrap(uuid,uuid[],boolean)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.device_service_work_heartbeat(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_work_heartbeat(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_work_plan_eligibility_with_machines_read(uuid,uuid,text[])', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_work_account_snapshot(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.matrix_agents_model_bootstrap(uuid,uuid[],boolean)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.work_device_liveness_view(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.work_plan_eligibility_with_machines_json(uuid,uuid,text[])', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.work_snapshot_revision(uuid,uuid[])', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.work_account_snapshot_json(uuid)', 'EXECUTE'),
  'only service_role executes the 4 new public RPCs; all private helpers stay private');

select is((
  select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum'
    and p.proname in (
      'device_service_work_heartbeat',
      'device_service_work_plan_eligibility_with_machines_read',
      'device_service_work_account_snapshot',
      'matrix_agents_model_bootstrap'
    )
    and not (p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp'])
), 0, 'all 4 public RPCs are SECURITY DEFINER with fixed search_path');

-- ── 2. Heartbeat input validation, ownership, and server-stamped timestamps ──────────────────────────────────────────
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', null, current_setting('w.owner')::uuid, '{"lastHeartbeatAt":123}'::jsonb)$q$),
  'P0001:matrix_invalid:invalid', 'heartbeat refuses client-supplied lastHeartbeatAt');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', null, current_setting('w.owner')::uuid, '{"recordedAt":123}'::jsonb)$q$),
  'P0001:matrix_invalid:invalid', 'heartbeat refuses client-supplied recordedAt');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', null, current_setting('w.owner')::uuid, '{"owner":"x"}'::jsonb)$q$),
  'P0001:matrix_invalid:invalid', 'heartbeat refuses caller-supplied owner');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'bogus')$q$),
  'P0001:matrix_invalid:invalid', 'heartbeat refuses unknown tunnelState');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', 600001)$q$),
  'P0001:matrix_invalid:invalid', 'heartbeat refuses out-of-range avgRttMs');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', -1)$q$),
  'P0001:matrix_invalid:invalid', 'heartbeat refuses negative avgRttMs');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', null, current_setting('w.owner')::uuid, jsonb_build_object('accountId', current_setting('w.other')))$q$),
  'P0001:matrix_invalid:invalid', 'heartbeat refuses mismatched accountId');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', null, current_setting('w.owner')::uuid, '{}'::jsonb, 0)$q$),
  'P0001:matrix_invalid:invalid', 'heartbeat refuses non-positive routeEpoch');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', 15, current_setting('w.other')::uuid)$q$),
  'P0001:matrix_not_found', 'foreign owner cannot stamp heartbeat on another owner Mac');

-- Unenrolled active Mac cannot stamp heartbeat (must have active work_routes enrollment).
select set_config('w.unenrolled', 'e9b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
insert into atum_private.device_services(
  device_service_id, owner_principal, display_name, os_version, identity_key_spki, identity_key_id,
  approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id, matrix_fingerprint,
  enrollment_epoch, scopes, pinned_controller_keys, state
)
select current_setting('w.unenrolled')::uuid, current_setting('w.owner')::uuid, 'Unenrolled Mac', '26.6.2', k, atum_private.key_id(k),
  k, atum_private.key_id(k), '@w:work.test', 'WUNENROLL1', repeat('a', 43), 1, array['terminal'], array['fixture'], 'active'
from (select repeat('e', 89)::bytea || int2send(91::smallint) as k) v;

select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.unenrolled'), 'online')$q$),
  'P0001:matrix_not_found:not_enrolled', 'unenrolled Mac is refused heartbeat');
delete from atum_private.agent_home_mac_executor_keys where device_service_id = current_setting('w.unenrolled')::uuid;
delete from atum_private.device_services where device_service_id = current_setting('w.unenrolled')::uuid;

select set_config('t.before_hb', pg_temp.now_ms()::text, true);
select set_config('t.hb_reply', pg_temp.hb(current_setting('w.dev'), 'online', 37)::text, true);
select set_config('t.after_hb', pg_temp.now_ms()::text, true);

select is((current_setting('t.hb_reply')::jsonb)->>'deviceServiceId', current_setting('w.dev'), 'heartbeat returns deviceServiceId');
select is((current_setting('t.hb_reply')::jsonb)->>'routeEpoch', '1', 'heartbeat returns routeEpoch');
select is((current_setting('t.hb_reply')::jsonb)->>'tunnelState', 'online', 'heartbeat returns tunnelState');
select is((current_setting('t.hb_reply')::jsonb)->>'liveness', 'online', 'heartbeat returns server-computed liveness');
select is((current_setting('t.hb_reply')::jsonb)->>'livenessSource', 'heartbeat', 'heartbeat returns livenessSource=heartbeat');
select is((current_setting('t.hb_reply')::jsonb)->>'avgRttMs', '37', 'heartbeat stores optional avgRttMs');
select ok(
  ((current_setting('t.hb_reply')::jsonb)->>'lastHeartbeatAt')::bigint between current_setting('t.before_hb')::bigint and current_setting('t.after_hb')::bigint
  and ((current_setting('t.hb_reply')::jsonb)->>'recordedAt')::bigint = ((current_setting('t.hb_reply')::jsonb)->>'lastHeartbeatAt')::bigint,
  'lastHeartbeatAt and recordedAt are stamped by server clock_timestamp()');

-- Stale routeEpoch is rejected with PT409:matrix_conflict:stale_epoch.
update atum_private.work_routes set route_epoch = 3 where device_service_id = current_setting('w.dev')::uuid;
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online', null, current_setting('w.owner')::uuid, '{}'::jsonb, 2)$q$),
  'PT409:matrix_conflict:stale_epoch', 'heartbeat refuses stale routeEpoch');
update atum_private.work_routes set route_epoch = 1 where device_service_id = current_setting('w.dev')::uuid;

-- Key rotation (enrollment_epoch bump) clears liveness row and refuses heartbeat until re-enrolled.
update atum_private.device_services set enrollment_epoch = 2, rotated_at = clock_timestamp() where device_service_id = current_setting('w.dev')::uuid;
select is((select count(*)::int from atum_private.work_device_liveness where device_service_id = current_setting('w.dev')::uuid), 0,
  'key rotation deletes stale liveness row');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online')$q$),
  'PT409:matrix_conflict:stale_enrollment', 'rotated Mac with stale work_routes enrollment_epoch is refused heartbeat');
update atum_private.device_services set enrollment_epoch = 1, rotated_at = null where device_service_id = current_setting('w.dev')::uuid;
select pg_temp.hb(current_setting('w.dev'), 'online', 37);

-- Revoked device refuses heartbeat and trigger clears stale liveness row.
update atum_private.device_services set state = 'revoked', revoked_at = clock_timestamp() where device_service_id = current_setting('w.dev')::uuid;
select is((select count(*)::int from atum_private.work_device_liveness where device_service_id = current_setting('w.dev')::uuid), 0,
  'revoking a device deletes its liveness row');
select is(pg_temp.err($q$select pg_temp.hb(current_setting('w.dev'), 'online')$q$),
  'P0001:matrix_denied:revoked', 'revoked device cannot emit heartbeat');
update atum_private.device_services set state = 'active', revoked_at = null where device_service_id = current_setting('w.dev')::uuid;

-- ── 3. Live-ranked work_mac_order: live online > legacy-fresh > degraded > sleeping/offline ──────────────────────────
-- Set up 4 Macs for owner:
--   w.dev  = MacBook Pro (laptop, tier 2) -> will get live online heartbeat
--   w.dev2 = Mac mini (desktop, tier 0)   -> legacy-fresh (no heartbeat, fresh observed_ms <= 90m)
--   w.m3   = Mac Studio (desktop, tier 0) -> degraded heartbeat (2m old)
--   w.m4   = Mac Pro (desktop, tier 0)    -> sleeping heartbeat
update atum_private.device_services set display_name = 'MacBook Pro' where device_service_id = current_setting('w.dev')::uuid;
update atum_private.device_services set display_name = 'Mac mini' where device_service_id = current_setting('w.dev2')::uuid;

select set_config('w.m3', 'e3b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
select set_config('w.m4', 'e4b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
insert into atum_private.device_services(
  device_service_id, owner_principal, display_name, os_version, identity_key_spki, identity_key_id,
  approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id, matrix_fingerprint,
  enrollment_epoch, scopes, pinned_controller_keys, state
)
select id, current_setting('w.owner')::uuid, name, '26.6.2', k, atum_private.key_id(k), k, atum_private.key_id(k),
  '@w:work.test', dev_id, repeat('a', 43), 1, array['terminal'], array['fixture'], 'active'
from (values
  (current_setting('w.m3')::uuid, 'Mac Studio', 'WRELAYMAC3', repeat('c', 89)::bytea || int2send(81::smallint)),
  (current_setting('w.m4')::uuid, 'Mac Pro', 'WRELAYMAC4', repeat('d', 89)::bytea || int2send(82::smallint))
) v(id, name, dev_id, k);

select pg_temp.enroll(current_setting('w.m3'));
select pg_temp.enroll(current_setting('w.m4'));

-- Report Codex on all 4 Macs with V2 effort metadata; publish T3 MCP on dev, dev2, m3, m4.
select pg_temp.plan_report(current_setting('w.dev'), 'codex', '[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol","efforts":["low","medium","high","xhigh"],"defaultEffort":"high"}]'::jsonb);
select pg_temp.plan_report(current_setting('w.dev2'), 'codex', '[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol"}]'::jsonb);
select pg_temp.plan_report(current_setting('w.m3'), 'codex', '[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol"}]'::jsonb);
select pg_temp.plan_report(current_setting('w.m4'), 'codex', '[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol"}]'::jsonb);
select pg_temp.plan_report(current_setting('w.dev'), 'opencode-go', '[{"id":"opencode-go/deepseek-v4.1-flash","displayName":"DeepSeek V4.1 Flash"}]'::jsonb);
select pg_temp.t3_publish(current_setting('w.dev'));
select pg_temp.t3_publish(current_setting('w.dev2'));
select pg_temp.t3_publish(current_setting('w.m3'));
select pg_temp.t3_publish(current_setting('w.m4'));

-- Regression (0556 tier preservation): among unheartbeated Macs, a MacBook (tier 2) with a fresh legacy fact
-- must NOT jump ahead of an unheartbeated desktop Fixture Mac (tier 0) with no facts; a live online heartbeat
-- DOES promote the MacBook ahead of the Fixture Mac, while a sleeping heartbeat drops behind both.
select set_config('w.unhb_desk', 'e8b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
insert into atum_private.device_services(
  device_service_id, owner_principal, display_name, os_version, identity_key_spki, identity_key_id,
  approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id, matrix_fingerprint,
  enrollment_epoch, scopes, pinned_controller_keys, state
)
select current_setting('w.unhb_desk')::uuid, current_setting('w.owner')::uuid, 'Fixture Mac', '26.6.2', k, atum_private.key_id(k),
  k, atum_private.key_id(k), '@w:work.test', 'WUNHBDESK1', repeat('a', 43), 1, array['terminal'], array['fixture'], 'active'
from (select repeat('g', 89)::bytea || int2send(92::smallint) as k) v;

select pg_temp.hb(current_setting('w.m4'), 'sleeping');
select is(
  (select jsonb_agg(device_service_id order by ord) from atum_private.work_mac_order(current_setting('w.owner')::uuid)
   where device_service_id in (current_setting('w.dev')::uuid, current_setting('w.unhb_desk')::uuid, current_setting('w.m4')::uuid)),
  jsonb_build_array(current_setting('w.unhb_desk'), current_setting('w.dev'), current_setting('w.m4')),
  'unheartbeated tier-0 Fixture Mac stays ahead of unheartbeated legacy-fact MacBook, and both beat sleeping Mac Pro');

-- Heartbeats: dev = live online, dev2 = no heartbeat (legacy-fresh), m3 = degraded (120s old), m4 = sleeping.
select pg_temp.hb(current_setting('w.dev'), 'online', 24);
select is(
  (select jsonb_agg(device_service_id order by ord) from atum_private.work_mac_order(current_setting('w.owner')::uuid)
   where device_service_id in (current_setting('w.dev')::uuid, current_setting('w.unhb_desk')::uuid, current_setting('w.m4')::uuid)),
  jsonb_build_array(current_setting('w.dev'), current_setting('w.unhb_desk'), current_setting('w.m4')),
  'live-heartbeat online MacBook jumps ahead of unheartbeated tier-0 Fixture Mac and sleeping Mac Pro');

delete from atum_private.agent_home_mac_executor_keys where device_service_id = current_setting('w.unhb_desk')::uuid;
delete from atum_private.device_services where device_service_id = current_setting('w.unhb_desk')::uuid;

select pg_temp.hb(current_setting('w.m3'), 'online', 180);
update atum_private.work_device_liveness
  set last_heartbeat_at = clock_timestamp() - interval '120 seconds',
      recorded_at = clock_timestamp() - interval '120 seconds'
  where device_service_id = current_setting('w.m3')::uuid;

select is(
  pg_temp.order_ids(),
  jsonb_build_array(current_setting('w.dev'), current_setting('w.dev2'), current_setting('w.m3'), current_setting('w.m4')),
  'work_mac_order ranks live online laptop > legacy-fresh mini > degraded studio > sleeping pro');

-- Heartbeat aged > 5 minutes drops to offline (rank 3), behind degraded and legacy-fresh.
update atum_private.work_device_liveness
  set last_heartbeat_at = clock_timestamp() - interval '6 minutes',
      recorded_at = clock_timestamp() - interval '6 minutes'
  where device_service_id = current_setting('w.dev')::uuid;
select is(
  (select liveness from atum_private.work_device_liveness_view(current_setting('w.owner')::uuid) where device_service_id = current_setting('w.dev')::uuid),
  'offline',
  'heartbeat older than 5 minutes classifies as offline');
select is(
  (select jsonb_agg(device_service_id order by ord) from atum_private.work_mac_order(current_setting('w.owner')::uuid)
   where device_service_id in (current_setting('w.dev')::uuid, current_setting('w.dev2')::uuid, current_setting('w.m3')::uuid)),
  jsonb_build_array(current_setting('w.dev2'), current_setting('w.m3'), current_setting('w.dev')),
  'expired heartbeat Mac drops behind legacy-fresh and degraded Macs');

-- Restore live online heartbeat on w.dev.
select pg_temp.hb(current_setting('w.dev'), 'online', 22);

-- ── 4. Single-RPC merged plan eligibility + live-ranked machines ─────────────────────────────────────────────────────
-- Grant 0605 account-level consent (foreground + scheduled) and pause claude to verify 0605 invariance.
select atum.device_service_work_account_consent_set(
  current_setting('w.owner')::uuid,
  '{"operation":"work_account_consent_set","alsoWhenScheduled":true}'::jsonb
);
select atum.device_service_work_consent_revoke(
  current_setting('w.owner')::uuid,
  '{"operation":"work_consent_revoke","provider":"claude"}'::jsonb
);
select pg_temp.plan_report(current_setting('w.dev'), 'claude', '[{"id":"claude-opus-5-5","displayName":"Claude Opus 5.5"}]'::jsonb);

select set_config('t.merged',
  atum.device_service_work_plan_eligibility_with_machines_read(
    current_setting('w.owner')::uuid,
    current_setting('w.a1')::uuid,
    array['codex', 'claude', 'antigravity', 'opencode-go']
  )::text, true);

select is(
  (select jsonb_agg(p - 'machines' order by ordinality)
   from jsonb_array_elements((current_setting('t.merged')::jsonb)->'plans') with ordinality x(p, ordinality)),
  atum.device_service_work_plan_eligibility_read(
    current_setting('w.owner')::uuid,
    current_setting('w.a1')::uuid,
    array['codex', 'claude', 'antigravity', 'opencode-go']
  )->'plans',
  'merged plan eligibility matches legacy eligibility read exactly');

select is(
  (select jsonb_agg(jsonb_build_object('plan', p->>'plan', 'machines', p->'machines') order by ordinality)
   from jsonb_array_elements((current_setting('t.merged')::jsonb)->'plans') with ordinality x(p, ordinality)),
  atum.device_service_work_plan_machines_read(
    current_setting('w.owner')::uuid,
    current_setting('w.a1')::uuid,
    array['codex', 'claude', 'antigravity', 'opencode-go']
  )->'plans',
  'merged machines list matches legacy machines read and live ranking exactly');

select is(
  ((current_setting('t.merged')::jsonb)->'plans'->0->'machines'),
  jsonb_build_array(current_setting('w.dev'), current_setting('w.dev2'), current_setting('w.m3'), current_setting('w.m4')),
  'codex machines are live-ranked (online > legacy-fresh > degraded > sleeping)');

select is(
  ((current_setting('t.merged')::jsonb)->'plans'->1->'machines'),
  '[]'::jsonb,
  '0605 paused plan (claude) returns zero consented machines');

select is(
  ((current_setting('t.merged')::jsonb)->'plans'->3->>'status'),
  'selectable',
  'opencode-go is selectable when published and covered by account consent');

-- ── 5. Single-RPC work_account_snapshot ──────────────────────────────────────────────────────────────────────────────
select set_config('t.acct_snap', atum.device_service_work_account_snapshot(current_setting('w.owner')::uuid)::text, true);
select is((current_setting('t.acct_snap')::jsonb)->>'profile', 'atum.work-account-snapshot/1', 'account snapshot returns profile');
select is((current_setting('t.acct_snap')::jsonb)->'accountConsent'->>'state', 'on', 'account snapshot includes 0605 accountConsent');
select is((current_setting('t.acct_snap')::jsonb)->'accountConsent'->'pausedPlans', '["claude"]'::jsonb, 'account snapshot preserves pausedPlans');
select ok(
  (current_setting('t.acct_snap')::jsonb)->'plans' ?& array['codex', 'claude', 'antigravity', 'opencode-go'],
  'account snapshot includes all 4 plans');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'plans'->'codex'->'facts'->0->>'deviceServiceId'),
  current_setting('w.dev'),
  'account snapshot orders codex facts by live work_mac_order');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'plans'->'codex'->'facts'->0->>'liveness'),
  'online',
  'live Mac reports liveness=online');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'plans'->'codex'->'facts'->0->>'livenessSource'),
  'heartbeat',
  'live Mac reports livenessSource=heartbeat');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'plans'->'codex'->'facts'->0->'models'->0->'efforts'),
  '["low","medium","high","xhigh"]'::jsonb,
  'account snapshot preserves 0597 model effort metadata');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'plans'->'codex'->'facts'->1->>'livenessSource'),
  'legacy_fact',
  'older Mac without heartbeat reports livenessSource=legacy_fact');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'plans'->'codex'->'facts'->2->>'liveness'),
  'degraded',
  '120s heartbeat reports liveness=degraded');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'plans'->'codex'->'facts'->3->>'liveness'),
  'sleeping',
  'sleeping heartbeat reports liveness=sleeping');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'accountConnections'->>'profile'),
  'atum.account-connections/1',
  'account snapshot embeds accountConnections');
select is(
  (select jsonb_agg(c->>'id' order by c->>'id')
   from jsonb_array_elements((current_setting('t.acct_snap')::jsonb)->'accountConnections'->'connections') c),
  '["antigravity","claude","codex","opencode_go"]'::jsonb,
  'account snapshot emits only non-Google Work/model provider connections (zero Google or non-model state)');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'subscriptions'->'chatGptRelay'->>'profile'),
  'atum.chatgpt-relay/1',
  'account snapshot embeds chatGptRelay status');
select is(
  ((current_setting('t.acct_snap')::jsonb)->'subscriptions'->'openCodeGo'->>'profile'),
  'atum.provider-connections/1',
  'account snapshot embeds openCodeGo status');

-- snapshotRevision advances monotonically on consent change.
select set_config('t.rev1', ((current_setting('t.acct_snap')::jsonb)->>'snapshotRevision'), true);
select atum.device_service_work_account_consent_set(
  current_setting('w.owner')::uuid,
  '{"operation":"work_account_consent_set","alsoWhenScheduled":false}'::jsonb
);
select set_config('t.rev2', (atum.device_service_work_account_snapshot(current_setting('w.owner')::uuid)->>'snapshotRevision'), true);
select ok(
  current_setting('t.rev2')::bigint > current_setting('t.rev1')::bigint,
  'snapshotRevision advances monotonically when consent changes');

-- ── 6. Consolidated single-RPC matrix_agents_model_bootstrap ─────────────────────────────────────────────────────────
select set_config('t.boot_all',
  atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, null, true)::text, true);

select is((current_setting('t.boot_all')::jsonb)->>'profile', 'atum.agent-model-bootstrap/1', 'bootstrap returns profile');
select is(jsonb_array_length((current_setting('t.boot_all')::jsonb)->'agents'), 2, 'null p_agents returns all active agents owned by caller');
select ok((current_setting('t.boot_all')::jsonb) ? 'accountSnapshot', 'include_account=true embeds accountSnapshot');
select is((current_setting('t.boot_all')::jsonb)->'agents'->0->'cloudOffer'->>'profile', 'atum.model-choice/1.1', 'bootstrap embeds 1.1 cloudOffer');
select ok((current_setting('t.boot_all')::jsonb)->'agents'->0->'destinations'->>'profile' in ('atum.model-choice/1.3', 'atum.model-choice/1.4', 'atum.model-choice/1.5'),
  'bootstrap embeds 1.3/1.4/1.5 destinations');
select is(jsonb_array_length((current_setting('t.boot_all')::jsonb)->'agents'->0->'workSelection'->'efforts'), 9,
  'bootstrap workSelection advertises full V2 effort vocabulary');
select is(jsonb_array_length((current_setting('t.boot_all')::jsonb)->'agents'->0->'planEligibility'->'plans'), 4,
  'bootstrap planEligibility covers all 4 plans with merged machines');

-- Explicit principal batch preserves order and omits accountSnapshot when include_account=false.
select set_config('t.boot_ordered',
  atum.matrix_agents_model_bootstrap(
    current_setting('w.owner')::uuid,
    array[current_setting('w.a2')::uuid, current_setting('w.a1')::uuid],
    false
  )::text, true);
select is(
  jsonb_build_array(
    (current_setting('t.boot_ordered')::jsonb)->'agents'->0->>'agentPrincipal',
    (current_setting('t.boot_ordered')::jsonb)->'agents'->1->>'agentPrincipal'
  ),
  jsonb_build_array(current_setting('w.a2'), current_setting('w.a1')),
  'bootstrap preserves requested agent principal order');
select is((current_setting('t.boot_ordered')::jsonb) ? 'accountSnapshot', false, 'include_account=false omits accountSnapshot');

-- Fail-closed authorization & input validation on bootstrap.
select is(
  pg_temp.err($q$select atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.b1')::uuid], false)$q$),
  'P0001:matrix_not_found',
  'bootstrap refuses another owner agent');
select is(
  pg_temp.err($q$select atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, '{}'::uuid[], false)$q$),
  'P0001:matrix_invalid:invalid',
  'bootstrap refuses empty explicit agent array');
select is(
  pg_temp.err($q$select atum.matrix_agents_model_bootstrap(current_setting('w.owner')::uuid, array[current_setting('w.a1')::uuid, current_setting('w.a1')::uuid], false)$q$),
  'P0001:matrix_invalid:invalid',
  'bootstrap refuses duplicate agent principals');

-- Zero secret/token keys or Google connection entries anywhere in bootstrap JSON (Google data-fence & custody invariant).
select is(
  current_setting('t.boot_all') ~* '"[^"]*(secret|token|password|credential|authorization)[^"]*"\s*:',
  false,
  'bootstrap payload contains zero secret, token, password, credential, or authorization keys');
select is(
  exists (
    select 1
    from jsonb_array_elements((current_setting('t.boot_all')::jsonb)->'accountSnapshot'->'accountConnections'->'connections') c
    where c->>'id' = 'google' or c->>'provider' = 'google'
  ),
  false,
  'bootstrap accountSnapshot contains zero Google connection state');

-- ── 6b. Per-plan facts bound (P2: capped at 64 per plan) ─────────────────────────────────────────────────────────────
do $$
declare
  i integer;
  v_id uuid;
  v_k bytea;
  v_now bigint := floor(extract(epoch from clock_timestamp()) * 1000)::bigint;
begin
  for i in 1..62 loop
    v_id := gen_random_uuid();
    v_k := repeat('f', 89)::bytea || int2send((200 + i)::smallint);
    insert into atum_private.device_services(
      device_service_id, owner_principal, display_name, os_version, identity_key_spki, identity_key_id,
      approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id, matrix_fingerprint,
      enrollment_epoch, scopes, pinned_controller_keys, state
    ) values (
      v_id, current_setting('w.owner')::uuid, 'Mac Overflow ' || i, '26.6.2', v_k, atum_private.key_id(v_k),
      v_k, atum_private.key_id(v_k), '@w:work.test', 'WOVF' || lpad(i::text, 4, '0'), repeat('a', 43),
      1, array['terminal'], array['fixture'], 'active'
    );
    insert into atum_private.work_routes(device_service_id, enrollment_epoch, route_epoch, socket_path)
    values (v_id, 1, 1, '/Users/nm/.atum/w/0123456789ab/g');
    insert into atum_private.work_subscription_facts(device_service_id, provider, state, observed_ms, models)
    values (v_id, 'codex', 'connected', v_now - (i * 1000), '[{"id":"gpt-6.2-sol","displayName":"GPT-6.2 Sol"}]'::jsonb);
  end loop;
end $$;

select is(
  jsonb_array_length(atum.device_service_work_account_snapshot(current_setting('w.owner')::uuid)->'plans'->'codex'->'facts'),
  64,
  'work_account_snapshot caps per-plan facts at 64 when >64 active Macs report');
select is(
  atum.device_service_work_account_snapshot(current_setting('w.owner')::uuid)->'plans'->'codex'->'facts'->0->>'deviceServiceId',
  current_setting('w.dev'),
  'capped per-plan facts retain highest-ranked live Mac first');

-- ── 7. Rollback cleanliness check (outer test tx rolls back right after finish()) ────────────────────────────────────
-- Note: runs directly in the outer test transaction (never inside a rolled-back savepoint)
-- so pgTAP emitted test count matches finish() plan identically.
drop function atum.matrix_agents_model_bootstrap(uuid, uuid[], boolean);
drop function atum.device_service_work_account_snapshot(uuid);
drop function atum_private.work_account_snapshot_json(uuid);
drop function atum_private.work_snapshot_revision(uuid, uuid[]);
drop function atum.device_service_work_plan_eligibility_with_machines_read(uuid, uuid, text[]);
drop function atum_private.work_plan_eligibility_with_machines_json(uuid, uuid, text[]);
drop function atum.device_service_work_heartbeat(uuid, jsonb);
create or replace function atum_private.work_mac_order(p_owner uuid) returns table (device_service_id uuid, ord bigint)
language sql stable security invoker set search_path = pg_catalog, pg_temp as $$
  select r.device_service_id, row_number() over (order by r.tier, r.bucket desc, r.created_at, r.device_service_id)
  from (
    select d.device_service_id, d.created_at,
      case when d.display_name ~* '(macbook|laptop|notebook)'
        then case when coalesce(p.keep_awake, false) then 1 else 2 end
        else case when coalesce(p.keep_awake, true) then 0 else 1 end end as tier,
      floor(extract(epoch from greatest(
        coalesce(p.reported_at, 'epoch'::timestamptz),
        coalesce((select max(f.recorded_at) from atum_private.work_subscription_facts f where f.device_service_id = d.device_service_id
          and f.provider <> 'opencode-go'), 'epoch'::timestamptz)
      )) / 3600) as bucket
    from atum_private.device_services d
    left join atum_private.device_service_power p on p.device_service_id = d.device_service_id
    where d.owner_principal = p_owner and d.state = 'active'
  ) r
$$;
drop function atum_private.work_device_liveness_view(uuid);
drop trigger work_device_liveness_device_revoked on atum_private.device_services;
drop function atum_private.work_device_liveness_device_revoked();
drop table atum_private.work_device_liveness;

select is(to_regclass('atum_private.work_device_liveness'), null, 'rollback cleanly drops work_device_liveness');
select ok((select count(*) >= 4 from atum_private.work_mac_order(current_setting('w.owner')::uuid)),
  'restored 0596 work_mac_order executes cleanly after rollback');

select * from finish();
rollback;
