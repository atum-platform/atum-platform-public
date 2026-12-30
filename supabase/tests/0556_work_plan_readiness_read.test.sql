\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
select plan(33);

\if :{?reuse_seed}
select set_config('w.owner', owner::text, true), set_config('w.a1', principal::text, true)
from atum.matrix_agents where mas_user = 'wrelay-a1';
select set_config('w.other', owner::text, true) from atum.matrix_agents where mas_user = 'wrelay-b1';
select set_config('w.dev', 'e1b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
select set_config('w.dev2', 'e2b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
\else
\ir fixtures/0536_work_relay.inline-seed.sql
\endif

create function pg_temp.readiness(p_owner uuid default current_setting('w.owner')::uuid)
returns jsonb language sql as $$
  select atum.device_service_work_plan_readiness_read(p_owner)
$$;

create function pg_temp.readiness_report(p_device text, p_plan text, p_state text, p_route_epoch integer default 1,
  p_models jsonb default '[]')
returns jsonb language sql as $$
  select atum.device_service_work_subscription_report(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_subscription_report', 'accountId', current_setting('w.owner'),
    'deviceServiceId', p_device, 'routeEpoch', p_route_epoch, 'provider', p_plan, 'state', p_state,
    'observedAt', greatest(floor(extract(epoch from clock_timestamp()) * 1000)::bigint,
      coalesce((select observed_ms + 1 from atum_private.work_subscription_facts
        where device_service_id = p_device::uuid and provider = p_plan), 0)),
    'models', p_models
  ))
$$;

create function pg_temp.readiness_publish(p_device text, p_expires_at bigint)
returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_set(current_setting('w.owner')::uuid, p_device::uuid,
    'https://mac.work.test/mcp', 'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.cc', 1, p_expires_at)
$$;

create function pg_temp.claude_eligibility() returns jsonb language sql as $$
  select atum.device_service_work_plan_eligibility_read(
    current_setting('w.owner')::uuid, current_setting('w.a1')::uuid, array['claude'])->'plans'->0
$$;

create function pg_temp.reenroll(p_route_epoch integer default 2) returns jsonb language sql as $$
  select atum.device_service_work_enroll(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_enroll', 'deviceServiceId', current_setting('w.dev2'),
    'socketPath', '/Users/nm/.atum/w/0123456789ab/g',
    'gateId', jsonb_build_object('deviceServiceId', current_setting('w.dev2'), 'accountId', current_setting('w.owner'),
      'routeEpoch', p_route_epoch)
  ))
$$;

select set_config('w.readiness_expiry',
  (floor(extract(epoch from clock_timestamp()) * 1000)::bigint + 600000)::text, true);

-- The shared fixture starts with one signed-in Codex Mac.
select is(pg_temp.readiness() - 'checkedAt', '{
  "profile":"atum.work-plan-readiness/1",
  "plans":{"codex":{"state":"grant_missing"},"claude":{"state":"not_connected"},"antigravity":{"state":"not_connected"}}
}'::jsonb, 'the owner starts with one missing grant and a closed, three-plan response');
select is((pg_temp.readiness()->>'checkedAt')::bigint,
  floor(extract(epoch from statement_timestamp()) * 1000)::bigint, 'checkedAt is the read time in epoch milliseconds');

select pg_temp.readiness_publish(current_setting('w.dev2'), current_setting('w.readiness_expiry')::bigint);
select is(pg_temp.readiness()->'plans'->'codex', '{"state":"grant_missing"}'::jsonb,
  'a publication on a different Mac cannot make Codex ready');
select is(pg_temp.readiness()->'plans'->'claude', '{"state":"not_connected"}'::jsonb,
  'publication without sign-in does not connect another plan');

select pg_temp.readiness_report(current_setting('w.dev'), 'claude', 'connected');
select pg_temp.readiness_report(current_setting('w.dev2'), 'claude', 'connected');
select is(pg_temp.readiness()->'plans'->'claude',
  jsonb_build_object('state', 'ready', 'validUntil', current_setting('w.readiness_expiry')::bigint),
  'a published sign-in wins over a signed-in Mac with a missing grant');
update atum_private.work_subscription_facts set recorded_at = clock_timestamp() - interval '2 days'
where device_service_id = current_setting('w.dev2')::uuid and provider = 'claude';
select is(pg_temp.readiness()->'plans'->'claude'->>'state', 'ready',
  'a stale sign-in on a sleeping Mac counts while its publication is valid');

select pg_temp.readiness_publish(current_setting('w.dev'), current_setting('w.readiness_expiry')::bigint + 60000);
select is(pg_temp.readiness() - 'checkedAt', jsonb_build_object('profile', 'atum.work-plan-readiness/1', 'plans', jsonb_build_object(
  'codex', jsonb_build_object('state', 'ready', 'validUntil', current_setting('w.readiness_expiry')::bigint + 60000),
  'claude', jsonb_build_object('state', 'ready', 'validUntil', current_setting('w.readiness_expiry')::bigint + 60000),
  'antigravity', jsonb_build_object('state', 'not_connected')
)), 'the latest valid expiry wins and the response contains only readiness metadata');

update atum_private.device_service_work_t3_mcp set expires_at_ms = 1
where device_service_id = current_setting('w.dev')::uuid;
select is(pg_temp.readiness()->'plans'->'codex', '{"state":"grant_expired"}'::jsonb,
  'a signed-in Mac with only an expired publication reports grant_expired');
select is(pg_temp.readiness()->'plans'->'claude'->>'state', 'ready', 'ready wins over an expired publication');
select atum.device_service_work_t3_mcp_clear(current_setting('w.owner')::uuid, current_setting('w.dev2')::uuid);
select is(pg_temp.readiness()->'plans'->'claude', '{"state":"grant_expired"}'::jsonb,
  'an expired publication on one signed-in Mac wins over a missing grant on another');

select pg_temp.readiness_publish(current_setting('w.dev2'), current_setting('w.readiness_expiry')::bigint);
select pg_temp.readiness_report(current_setting('w.dev2'), 'antigravity', 'connected');
select is(pg_temp.readiness()->'plans'->'antigravity'->>'state', 'ready', 'Antigravity can be ready on its own Mac');
select pg_temp.readiness_report(current_setting('w.dev2'), 'antigravity', 'disconnected');
select is(pg_temp.readiness()->'plans'->'antigravity', '{"state":"not_connected"}'::jsonb,
  'a disconnected fact on a published Mac does not count');
select atum.device_service_work_t3_mcp_clear(current_setting('w.owner')::uuid, current_setting('w.dev2')::uuid);
select atum.device_service_revoke(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid);
select is(pg_temp.readiness()->'plans'->'codex', '{"state":"not_connected"}'::jsonb, 'a revoked Mac does not supply a sign-in');
select is(pg_temp.readiness()->'plans'->'claude', '{"state":"grant_missing"}'::jsonb,
  'withdrawing the remaining signed-in Mac publication removes readiness');
select pg_temp.readiness_publish(current_setting('w.dev2'), current_setting('w.readiness_expiry')::bigint);
select pg_temp.readiness_report(current_setting('w.dev2'), 'claude', 'connected', 1,
  '[{"id":"claude-fixture","displayName":"Claude Fixture"}]');
select is(pg_temp.claude_eligibility()->>'status', 'selectable', 'M1 sees the reported model before rotation');

-- Exercise the production epoch-change trigger and the subsequent Work enrollment RPC.
update atum_private.device_services set enrollment_epoch = enrollment_epoch + 1
where device_service_id = current_setting('w.dev2')::uuid;
select is(pg_temp.readiness()->'plans'->'claude', '{"state":"not_connected"}'::jsonb,
  'a previous enrollment fact cannot match an active publication');
select is((select count(*) from atum_private.work_subscription_facts
  where device_service_id = current_setting('w.dev2')::uuid), 0::bigint,
  'the rotation transaction discards all plans from the previous enrollment');

select pg_temp.reenroll();
select is(pg_temp.readiness()->'plans'->'claude', '{"state":"not_connected"}'::jsonb,
  're-enrollment cannot revive a previous sign-in before the Mac reports again');
select is(pg_temp.claude_eligibility(), '{"plan":"claude","status":"connect","models":[]}'::jsonb,
  'M1 drops the previously selectable model after re-enrollment');

-- A pre-0556 rotation can leave a fact behind until the device re-enrolls.
update atum_private.device_services set enrollment_epoch = enrollment_epoch + 1
where device_service_id = current_setting('w.dev2')::uuid;
insert into atum_private.work_subscription_facts(device_service_id, provider, state, observed_ms, models)
values (current_setting('w.dev2')::uuid, 'claude', 'connected', 1, '[{"id":"old-claude","displayName":"Old Claude"}]');
select pg_temp.reenroll(3);
select is(pg_temp.readiness()->'plans'->'claude', '{"state":"not_connected"}'::jsonb,
  're-enrollment clears leftover sign-ins from a rotation before 0556');

select pg_temp.readiness_report(current_setting('w.dev2'), 'claude', 'connected', 3,
  '[{"id":"claude-fixture","displayName":"Claude Fixture"}]');
select pg_temp.reenroll(3);
select is(pg_temp.readiness()->'plans'->'claude'->>'state', 'ready',
  'a fresh sign-in restores readiness and survives a same-enrollment retry');
select is(pg_temp.claude_eligibility(), '{"plan":"claude","status":"selectable","models":[{"id":"claude-fixture","displayName":"Claude Fixture"}]}'::jsonb,
  'M1 offers only the freshly reported model');
-- A rotation and re-enrollment completed before 0556: epochs already match, the old fact stayed.
update atum_private.work_subscription_facts set recorded_at = clock_timestamp() - interval '2 hours'
where device_service_id = current_setting('w.dev2')::uuid and provider = 'claude';
update atum_private.device_services set rotated_at = clock_timestamp() - interval '1 hour'
where device_service_id = current_setting('w.dev2')::uuid;
select is(pg_temp.readiness()->'plans'->'claude', '{"state":"not_connected"}'::jsonb,
  'a sign-in recorded before the last key rotation never counts, even with matching epochs');
select pg_temp.readiness_report(current_setting('w.dev2'), 'claude', 'connected', 4,
  '[{"id":"claude-fixture","displayName":"Claude Fixture"}]');
select is(pg_temp.readiness()->'plans'->'claude'->>'state', 'ready',
  'a report after the rotation restores readiness');

select is(pg_temp.readiness(current_setting('w.other')::uuid) - 'checkedAt', '{
  "profile":"atum.work-plan-readiness/1",
  "plans":{"codex":{"state":"not_connected"},"claude":{"state":"not_connected"},"antigravity":{"state":"not_connected"}}
}'::jsonb, 'the second owner sees none of the first owner Macs');
select throws_ok($q$ select atum.device_service_work_plan_readiness_read(null) $q$,
  'P0001', 'matrix_denied', 'an unbound owner is denied');

select ok(has_function_privilege('service_role', 'atum.device_service_work_plan_readiness_read(uuid)', 'execute')
  and not has_function_privilege('authenticated', 'atum.device_service_work_plan_readiness_read(uuid)', 'execute')
  and not has_function_privilege('anon', 'atum.device_service_work_plan_readiness_read(uuid)', 'execute')
  and not has_function_privilege('ledger_service', 'atum.device_service_work_plan_readiness_read(uuid)', 'execute')
  and not has_function_privilege('atum_drive_ingress', 'atum.device_service_work_plan_readiness_read(uuid)', 'execute'),
  'only the service authority can execute the read');
select ok(
  (select relrowsecurity from pg_class where oid = 'atum_private.device_service_work_t3_mcp'::regclass)
  and (select relrowsecurity from pg_class where oid = 'atum_private.work_subscription_facts'::regclass)
  and not has_table_privilege('anon', 'atum_private.device_service_work_t3_mcp', 'select')
  and not has_table_privilege('authenticated', 'atum_private.work_subscription_facts', 'select')
  and not has_function_privilege('service_role', 'atum_private.work_t3_mcp_publications(uuid)', 'execute')
  and not has_function_privilege('authenticated', 'atum_private.work_signed_in_plan_macs(uuid)', 'execute')
  and not has_function_privilege('anon', 'atum_private.work_signed_in_plan_macs(uuid)', 'execute')
  and not has_function_privilege('service_role', 'atum_private.work_signed_in_plan_macs(uuid)', 'execute')
  and not has_function_privilege('service_role', 'atum_private.work_t3_mcp_runtime_candidates(uuid)', 'execute')
  and not has_table_privilege('service_role', 'atum_private.device_service_work_t3_mcp', 'select'),
  'the underlying facts and publication stay behind RLS and the metadata helper is private');

set local role service_role;
select is(atum.device_service_work_plan_readiness_read(current_setting('w.owner')::uuid)->'plans'->'claude'->>'state',
  'ready', 'the service role can use the owner-scoped RPC without underlying grants');
reset role;

-- Add 16 lower UUIDs, so the runtime's 17th publication is the existing signed-in Mac.
insert into atum_private.device_services(device_service_id, owner_principal, display_name, os_version,
  identity_key_spki, identity_key_id, approval_key_spki, approval_key_id, matrix_user_id, matrix_device_id,
  matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state)
select ('d1000000-0000-4000-8000-' || lpad(i::text, 12, '0'))::uuid, current_setting('w.owner')::uuid,
  'Fixture Mac', '26.6.2', k, atum_private.key_id(k), k, atum_private.key_id(k), '@w:work.test', 'WREADINESSMAC' || i,
  repeat('a', 43), 1, array['terminal'], array['fixture'], 'active'
from generate_series(1, 16) i
cross join lateral (select repeat('w', 89)::bytea || int2send(i::smallint) as k) keys;
select count(pg_temp.readiness_publish(device_service_id::text, current_setting('w.readiness_expiry')::bigint - 60000))
from atum_private.device_services where owner_principal = current_setting('w.owner')::uuid
  and matrix_device_id like 'WREADINESSMAC%';
select is(pg_temp.readiness()->'plans'->'claude', '{"state":"grant_missing"}'::jsonb,
  'the 17th Mac cannot make Claude ready even with a valid publication');
select is(pg_temp.claude_eligibility()->>'status', 'selectable',
  'M1 preserves its catalogue from all unexpired publications');

select set_config('w.first', 'd1000000-0000-4000-8000-000000000001', true);
insert into atum_private.work_routes(device_service_id, enrollment_epoch)
values (current_setting('w.first')::uuid, 1);
select pg_temp.readiness_report(current_setting('w.first'), 'claude', 'connected');
select is(pg_temp.readiness()->'plans'->'claude',
  jsonb_build_object('state', 'ready', 'validUntil', current_setting('w.readiness_expiry')::bigint - 60000),
  'the excluded 17th Mac cannot extend Claude validUntil even when a runtime candidate is ready');

update atum_private.device_service_work_t3_mcp set expires_at_ms = 1
where device_service_id = current_setting('w.first')::uuid;
select is(pg_temp.readiness()->'plans'->'claude',
  jsonb_build_object('state', 'ready', 'validUntil', current_setting('w.readiness_expiry')::bigint),
  'expiry frees a runtime slot so the formerly excluded Mac can supply readiness');

select * from finish();
rollback;
