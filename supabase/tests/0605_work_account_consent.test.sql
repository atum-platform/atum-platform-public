\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
select no_plan();

\ir fixtures/0536_work_relay.inline-seed.sql

-- Helper wrappers for 0605 account-level Work consent RPCs.
create function pg_temp.ac_read(p_owner uuid default current_setting('w.owner')::uuid, p_extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.device_service_work_account_consent_read(p_owner, '{"operation":"work_account_consent_read"}'::jsonb || p_extra)
$$;
create function pg_temp.ac_set(p_sched boolean, p_resume text default null, p_owner uuid default current_setting('w.owner')::uuid, p_extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.device_service_work_account_consent_set(p_owner,
    jsonb_build_object('operation', 'work_account_consent_set', 'alsoWhenScheduled', p_sched)
    || case when p_resume is null then '{}'::jsonb else jsonb_build_object('resumePlan', p_resume) end
    || p_extra)
$$;
create function pg_temp.ac_revoke(p_owner uuid default current_setting('w.owner')::uuid, p_extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.device_service_work_account_consent_revoke(p_owner, '{"operation":"work_account_consent_revoke"}'::jsonb || p_extra)
$$;
create function pg_temp.plan_report(p_dev text, p_provider text, p_model text, p_state text default 'connected', p_offset int default 1000) returns jsonb
language sql as $$
  select atum.device_service_work_subscription_report(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_subscription_report',
    'deviceServiceId', p_dev,
    'accountId', current_setting('w.owner'),
    'routeEpoch', 1,
    'provider', p_provider,
    'state', p_state,
    'observedAt', current_setting('w.t0')::bigint + p_offset,
    'models', case when p_state = 'connected' and p_model is not null
                   then jsonb_build_array(jsonb_build_object('id', p_model, 'displayName', p_model))
                   else '[]'::jsonb end
  ))
$$;
create function pg_temp.go_publish(p_device text) returns jsonb language sql as $$
  select atum.device_service_work_t3_mcp_set(current_setting('w.owner')::uuid, p_device::uuid,
    'https://mac.work.test/mcp', 'v1.' || repeat('a', 16) || '.' || repeat('b', 22) || '.cc', 1, pg_temp.now_ms() + 600000)
$$;

-- ── 1. Client-trust invariants & privileges ──────────────────────────────────────────────────────────────────────────
select ok(
  (select relrowsecurity from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'atum_private' and c.relname = 'work_account_consents')
  and (select relrowsecurity from pg_class c join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'atum_private' and c.relname = 'work_account_consent_events'),
  'work_account_consents and events have RLS enabled');
select ok(
  not has_table_privilege('anon', 'atum_private.work_account_consents', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.work_account_consents', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.work_account_consents', 'SELECT')
  and not has_table_privilege('anon', 'atum_private.work_account_consent_events', 'SELECT')
  and not has_table_privilege('authenticated', 'atum_private.work_account_consent_events', 'SELECT')
  and not has_table_privilege('service_role', 'atum_private.work_account_consent_events', 'SELECT'),
  'account consent tables are revoked from all direct roles');
select ok(
  has_function_privilege('service_role', 'atum.device_service_work_account_consent_read(uuid,jsonb)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.device_service_work_account_consent_set(uuid,jsonb)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.device_service_work_account_consent_revoke(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.device_service_work_account_consent_read(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_work_account_consent_read(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_work_account_consent_set(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_work_account_consent_revoke(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.work_account_consent_record(uuid)', 'EXECUTE'),
  'only service_role invokes the 3 account consent RPCs; private reader stays private');
select is((
  select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('atum', 'atum_private')
    and p.proname like '%work_account_consent%'
    and not (p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp'])
), 0, 'every account consent function is security definer with fixed search_path');

-- ── 2. Default fail-closed & input validation ────────────────────────────────────────────────────────────────────────
-- Clear the fixture's legacy codex grant so we test a clean unconsented owner first.
delete from atum_private.work_consents where owner = current_setting('w.owner')::uuid;
delete from atum_private.work_account_consents where owner = current_setting('w.owner')::uuid;

select is(pg_temp.ac_read(), '{"state":"off","alsoWhenScheduled":false,"revision":0,"pausedPlans":[]}'::jsonb,
  'fresh owner defaults to off at revision 0 with empty pausedPlans');
select is(pg_temp.err($q$select pg_temp.ac_read(p_extra=>'{"owner":"x"}')$q$), 'P0001:matrix_invalid:invalid',
  'read rejects caller-supplied owner/unknown fields');
select is(pg_temp.err($q$select pg_temp.ac_set(true, p_extra=>'{"revision":99}')$q$), 'P0001:matrix_invalid:invalid',
  'set rejects caller-supplied revision');
select is(pg_temp.err($q$select pg_temp.ac_set(true, 'invalid-plan')$q$), 'P0001:matrix_invalid:invalid',
  'set rejects unknown resumePlan');
select is(pg_temp.err($q$select pg_temp.ac_revoke(p_extra=>'{"provider":"codex"}')$q$), 'P0001:matrix_invalid:invalid',
  'revoke rejects extra keys');

select pg_temp.plan_report(current_setting('w.dev'), 'claude', 'claude-opus-5-5');
select pg_temp.plan_report(current_setting('w.dev'), 'antigravity', 'gemini-fixture');
select pg_temp.plan_report(current_setting('w.dev'), 'opencode-go', 'opencode-go/deepseek-v4.1-flash');
select pg_temp.go_publish(current_setting('w.dev'));

select ok(
  not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'codex')
  and not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'claude')
  and not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'antigravity')
  and not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'opencode-go'),
  'unconsented owner fails closed across all four plans even when announced and connected');

-- Opt-in requireConsent selection check returns structured work_consent_required without breaking legacy callers.
select is(pg_temp.err($q$
  select atum.device_service_work_selection_set(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_selection_set', 'agentPrincipal', current_setting('w.a1'), 'expectedRevision', 1,
    'requireConsent', true,
    'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'claude', 'model', 'claude-opus-5-5')))
$q$), 'P0001:matrix_denied:work_consent_required',
  'requireConsent=true returns structured work_consent_required for connected unconsented Claude');
select is(pg_temp.err($q$
  select atum.device_service_work_selection_set(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_selection_set', 'agentPrincipal', current_setting('w.a1'), 'expectedRevision', 1,
    'requireConsent', true,
    'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'opencode-go', 'model', 'opencode-go/deepseek-v4.1-flash')))
$q$), 'P0001:matrix_denied:work_consent_required',
  'requireConsent=true returns structured work_consent_required for connected unconsented OpenCode Go');
select is(atum.device_service_work_selection_set(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_selection_set', 'agentPrincipal', current_setting('w.a1'), 'expectedRevision', 1,
    'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'claude', 'model', 'claude-opus-5-5')))->>'plan',
  'claude', 'legacy work_selection_set without requireConsent remains backward-compatible');

-- ── 3. Account-level grant covers all plans, future Macs, and unannounced agents ─────────────────────────────────────
select set_config('w.ac1', pg_temp.ac_set(true)::text, true);
select is(current_setting('w.ac1')::jsonb->>'state', 'on', 'account consent turns on');
select is(current_setting('w.ac1')::jsonb->>'alsoWhenScheduled', 'true', 'alsoWhenScheduled stored as true');
select is(current_setting('w.ac1')::jsonb->>'revision', '1', 'first grant is revision 1');
select is(current_setting('w.ac1')::jsonb->'pausedPlans', '[]'::jsonb, 'no paused plans');
select ok((current_setting('w.ac1')::jsonb ? 'grantedAt') and not (current_setting('w.ac1')::jsonb ? 'revokedAt'), 'grantedAt set and revokedAt absent');
select is(pg_temp.ac_set(true), current_setting('w.ac1')::jsonb, 'identical repeat set is idempotent');
select is((select count(*)::int from atum_private.work_account_consent_events where owner = current_setting('w.owner')::uuid), 1,
  'idempotent retry emits no duplicate audit row');

-- Create a brand-new assistant (no work_agent_state.announced row) and a brand-new 3rd Mac AFTER consent.
select set_config('w.a3', gen_random_uuid()::text, true);
insert into atum.principals(id, kind) values (current_setting('w.a3')::uuid, 'agent');
insert into atum.matrix_agents(owner, principal, issuer, mas_user, matrix_user)
  values (current_setting('w.owner')::uuid, current_setting('w.a3')::uuid, 'https://work.test', 'wrelay-a3', '@wrelay-a3:work.test');
insert into atum.assistants(owner_principal, principal, identity_id, display_name, is_default)
  values (current_setting('w.owner')::uuid, current_setting('w.a3')::uuid, gen_random_uuid(), 'Post-consent assistant', false);

select set_config('w.dev3', 'e9b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
insert into atum_private.device_services(device_service_id, owner_principal, display_name, os_version,
  identity_key_spki, identity_key_id, approval_key_spki, approval_key_id,
  matrix_user_id, matrix_device_id, matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state)
select current_setting('w.dev3')::uuid, current_setting('w.owner')::uuid, 'Mac Studio', '26.6.2',
  k, atum_private.key_id(k), k, atum_private.key_id(k), '@w:work.test', 'WRELAYMAC3',
  repeat('b', 43), 1, array['terminal'], array['fixture'], 'active'
from (select repeat('e', 89)::bytea || int2send(79::smallint) as k) keys;
select pg_temp.enroll(current_setting('w.dev3'));

select ok(
  atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev3')::uuid, current_setting('w.a3')::uuid, 'codex')
  and atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev3')::uuid, current_setting('w.a3')::uuid, 'claude')
  and atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev3')::uuid, current_setting('w.a3')::uuid, 'antigravity')
  and atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev3')::uuid, current_setting('w.a3')::uuid, 'opencode-go'),
  'account consent immediately covers newly enrolled 3rd Mac and unannounced new assistant across all 4 plans');

-- Security boundaries remain enforced: foreign agent, company agent, excluded assistant, revoked Mac.
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev3')::uuid, current_setting('w.b1')::uuid, 'claude'),
  'foreign owner agent stays excluded');
insert into atum_private.work_agent_state(device_service_id, agent_principal, announced, excluded)
  values (current_setting('w.dev3')::uuid, current_setting('w.a3')::uuid, false, true);
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev3')::uuid, current_setting('w.a3')::uuid, 'claude'),
  'per-Mac exclusion overrides account consent');
update atum_private.work_agent_state set excluded = false
  where device_service_id = current_setting('w.dev3')::uuid and agent_principal = current_setting('w.a3')::uuid;

-- Backward-compatible work_consent_record + OpenCode Go foreground-only invariant.
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid, 'claude')->>'state', 'on', 'legacy consent record projects on for Claude');
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid, 'claude')->>'agents', 'all', 'legacy consent record projects agents=all');
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid, 'claude')->>'alsoWhenScheduled', 'true', 'legacy consent record projects alsoWhenScheduled=true for Claude');
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid, 'opencode-go')->>'state', 'on', 'legacy consent record projects on for OpenCode Go');
select is(atum_private.work_consent_record(current_setting('w.owner')::uuid, 'opencode-go')->>'alsoWhenScheduled', 'false',
  'OpenCode Go stays foreground-only (alsoWhenScheduled=false) even when account consent allows scheduled');

-- Runtime subscription projection & 1.6 sync pull.
insert into atum_private.cloud_controllers(id, capacity) values ('46050000-0000-4000-8000-000000000010', 10);
insert into atum.matrix_executors(id, owner, agent, device, operation_id, state)
  values ('46050000-0000-4000-8000-000000000011', current_setting('w.owner')::uuid, current_setting('w.a1')::uuid, 'AC0605', gen_random_uuid(), 'active');
insert into atum_private.cloud_enrollments(owner, agent, kind, executor, controller, request_id, request_hash, disclosure_version, state, trust)
  values (current_setting('w.owner')::uuid, current_setting('w.a1')::uuid, 'cloud', '46050000-0000-4000-8000-000000000011',
    '46050000-0000-4000-8000-000000000010', gen_random_uuid(), repeat('a', 64), 1, 'active', 'trusted');
insert into atum_private.agent_runtime(agent, owner, runtime, generation, computer, incarnation, image, home_root, credential_binding)
  values (current_setting('w.a1')::uuid, current_setting('w.owner')::uuid, 'hermes', 1,
    '46050000-0000-4000-8000-000000000001', '46050000-0000-4000-8000-000000000002', 'hermes:test', '/agents/w', 'opaque');
select atum.agent_runtime_host_register('46050000-0000-4000-8000-000000000001', '46050000-0000-4000-8000-000000000002', repeat('a', 64));
select set_config('w.cred', atum.agent_runtime_start(
  '46050000-0000-4000-8000-000000000001', '46050000-0000-4000-8000-000000000002',
  repeat('a', 64), current_setting('w.a1')::uuid, 'owner', 1)->>'credential', true);

select ok((select (r->>'consented')::boolean and (r->>'alsoWhenScheduled')::boolean and (r->>'connected')::boolean and (r->>'consentRevision')::int = 1
  from jsonb_array_elements(pg_temp.cloud()) r
  where r->>'provider' = 'claude' and r->>'deviceServiceId' = current_setting('w.dev')),
  'agent_runtime_work_subscriptions projects Claude consented + scheduled at revision 1');
select ok((select (r->>'consented')::boolean and not (r->>'alsoWhenScheduled')::boolean and (r->>'connected')::boolean and (r->>'consentRevision')::int = 1
  from jsonb_array_elements(pg_temp.cloud()) r
  where r->>'provider' = 'opencode-go' and r->>'deviceServiceId' = current_setting('w.dev')),
  'agent_runtime_work_subscriptions enforces opencode-go alsoWhenScheduled=false');
select is((select (p->>'grantedAt')::bigint
  from jsonb_array_elements(atum.device_service_work_sync_pull_13(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_sync_pull', 'deviceServiceId', current_setting('w.dev'),
    'accountId', current_setting('w.owner'), 'appliedSeq', 0, 'routeEpoch', 1, 'contract', '1.6', 'planConsent', true))->'planConsents') p
  where p->>'provider' = 'claude'),
  (current_setting('w.ac1')::jsonb->>'grantedAt')::bigint,
  'sync_pull_13 projects account grantedAt when no per-provider work_consents row exists');

-- Opt-in requireConsent now succeeds for both Claude and OpenCode Go.
select is(atum.device_service_work_selection_set(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_selection_set', 'agentPrincipal', current_setting('w.a1'), 'expectedRevision', 2,
    'requireConsent', true,
    'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'opencode-go', 'model', 'opencode-go/deepseek-v4.1-flash')))->>'plan',
  'opencode-go', 'requireConsent=true succeeds once account consent is granted');

-- ── 4. Per-provider pause override, toggle preservation, selective resume, and re-pause ──────────────────────────────
-- First verify per-provider revoke is idempotent when no work_account_consents row exists (0529 compatibility).
select set_config('w.other_rev1', atum.device_service_work_consent_revoke(current_setting('w.other')::uuid,
  '{"operation":"work_consent_revoke","provider":"codex"}')::text, true);
select is(atum.device_service_work_consent_revoke(current_setting('w.other')::uuid,
  '{"operation":"work_consent_revoke","provider":"codex"}'),
  current_setting('w.other_rev1')::jsonb,
  'repeat per-provider revoke without work_account_consents row is idempotent');
select is((select count(*)::int from atum_private.work_consent_events
  where owner = current_setting('w.other')::uuid and provider = 'codex' and kind = 'revoke'), 1,
  'repeat per-provider revoke without work_account_consents row writes one event');

select set_config('w.claude_pause1', atum.device_service_work_consent_revoke(current_setting('w.owner')::uuid,
  '{"operation":"work_consent_revoke","provider":"claude"}')::text, true);
select is(current_setting('w.claude_pause1')::jsonb->>'state', 'off',
  'per-plan revoke pauses Claude while account consent stays on');
select is(atum.device_service_work_consent_revoke(current_setting('w.owner')::uuid,
  '{"operation":"work_consent_revoke","provider":"claude"}'),
  current_setting('w.claude_pause1')::jsonb,
  'repeat per-plan pause while account consent is on is idempotent');
select is(pg_temp.ac_read()->'pausedPlans', '["claude"]'::jsonb, 'account consent read reports claude in pausedPlans');
select ok(
  not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'claude')
  and atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'codex')
  and atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'antigravity'),
  'paused Claude is denied while Codex and Antigravity stay covered');

-- Also pause Antigravity, then toggle alsoWhenScheduled without resumePlan: both pauses must survive.
select atum.device_service_work_consent_revoke(current_setting('w.owner')::uuid,
  '{"operation":"work_consent_revoke","provider":"antigravity"}');
select is(pg_temp.ac_set(false)->'pausedPlans', '["antigravity","claude"]'::jsonb,
  'toggling alsoWhenScheduled=false preserves pausedPlans');
select ok((select (r->>'consented')::boolean and not (r->>'alsoWhenScheduled')::boolean
  from jsonb_array_elements(pg_temp.cloud()) r
  where r->>'provider' = 'codex' and r->>'deviceServiceId' = current_setting('w.dev')),
  'turning alsoWhenScheduled=false reflects immediately in agent_runtime_work_subscriptions');

-- Resume ONLY Claude while turning alsoWhenScheduled back on.
select is(pg_temp.ac_set(true, 'claude')->'pausedPlans', '["antigravity"]'::jsonb,
  'resumePlan=claude unpauses Claude while leaving Antigravity paused');
select ok(
  atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'claude')
  and not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'antigravity'),
  'resumed Claude is covered again; Antigravity remains paused');

-- Re-pausing Claude after resume must work even though work_consents(claude) already had state='off'.
select is(atum.device_service_work_consent_revoke(current_setting('w.owner')::uuid,
  '{"operation":"work_consent_revoke","provider":"claude"}')->>'state', 'off',
  're-pausing Claude after resume succeeds');
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'claude'),
  're-paused Claude is denied again');

-- P1-3(b): Legacy per-provider resume after account grant + pause + higher account revision strictly increases projected revision.
select pg_temp.ac_set(false);
select set_config('w.pre_legacy_rev', (
  select (r->>'consentRevision')::bigint::text
  from jsonb_array_elements(pg_temp.cloud()) r
  where r->>'provider' = 'claude' and r->>'deviceServiceId' = current_setting('w.dev')
), true);
select set_config('w.legacy_resume', atum.device_service_work_consent_set(current_setting('w.owner')::uuid, jsonb_build_object(
  'operation', 'work_consent_set', 'provider', 'claude', 'agents', '"all"'::jsonb,
  'devices', jsonb_build_array(current_setting('w.dev')), 'alsoWhenScheduled', true))::text, true);
select ok((current_setting('w.legacy_resume')::jsonb->>'revision')::bigint > current_setting('w.pre_legacy_rev')::bigint,
  'legacy per-provider resume after account grant strictly increases consent record revision');
select ok((select (r->>'consented')::boolean and (r->>'consentRevision')::bigint > current_setting('w.pre_legacy_rev')::bigint
  from jsonb_array_elements(pg_temp.cloud()) r
  where r->>'provider' = 'claude' and r->>'deviceServiceId' = current_setting('w.dev')),
  'legacy per-provider resume strictly increases projected agent_runtime_work_subscriptions revision');
select ok((select (p->>'revision')::bigint > current_setting('w.pre_legacy_rev')::bigint
  from jsonb_array_elements(atum.device_service_work_sync_pull_13(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_sync_pull', 'deviceServiceId', current_setting('w.dev'),
    'accountId', current_setting('w.owner'), 'appliedSeq', 0, 'routeEpoch', 1, 'contract', '1.6', 'planConsent', true))->'planConsents') p
  where p->>'provider' = 'claude'),
  'legacy per-provider resume strictly increases projected sync_pull_13 revision');

-- ── 5. Atomic master revoke clears account + materializes off rows across all 4 plans + sweeps pinned Mac ────────────
-- Delete antigravity and opencode-go rows from work_consents so they are covered ONLY by work_account_consents before master revoke.
delete from atum_private.work_consents where owner = current_setting('w.owner')::uuid and provider in ('antigravity', 'opencode-go');
select pg_temp.cset('"all"'::jsonb, jsonb_build_array(current_setting('w.dev')), true);
select atum.device_service_work_selection_set(current_setting('w.owner')::uuid, jsonb_build_object(
  'operation', 'work_selection_set', 'agentPrincipal', current_setting('w.a1'),
  'expectedRevision', (atum.device_service_work_selection_read(current_setting('w.owner')::uuid, current_setting('w.a1')::uuid)->>'revision')::bigint,
  'selection', jsonb_build_object('provider', 'atum-work', 'plan', 'codex', 'model', 'gpt-6.2-sol', 'deviceServiceId', current_setting('w.dev'))));

select set_config('w.rev_res', pg_temp.ac_revoke()::text, true);
select is(current_setting('w.rev_res')::jsonb->>'state', 'off', 'master revoke turns account consent off');
select is(current_setting('w.rev_res')::jsonb->>'alsoWhenScheduled', 'false', 'master revoke clears alsoWhenScheduled');
select is(current_setting('w.rev_res')::jsonb->'pausedPlans', '[]'::jsonb, 'master revoke clears pausedPlans');
select ok((current_setting('w.rev_res')::jsonb ? 'revokedAt'), 'master revoke records revokedAt');
select is((select count(*)::int from atum_private.work_consents where owner = current_setting('w.owner')::uuid and state = 'on'), 0,
  'master revoke atomically revokes legacy work_consents on rows');
select is((select count(*)::int from atum_private.work_consents where owner = current_setting('w.owner')::uuid and state = 'off'
    and provider in ('codex', 'claude', 'antigravity', 'opencode-go')), 4,
  'P1-4: master revoke materializes explicit state=off rows for all 4 plans including account-only plans');
select ok(not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'codex'),
  'master revoke immediately revokes coverage');
select is(atum.device_service_work_selection_read(current_setting('w.owner')::uuid, current_setting('w.a1')::uuid)->'selection' ? 'deviceServiceId', false,
  'master revoke trigger sweeps pinned deviceServiceId to Automatic');
select is(pg_temp.ac_revoke(), current_setting('w.rev_res')::jsonb, 'repeat master revoke is idempotent');

-- P1-4 rollback semantics (off): even if an owner had work_account_consents.state='off' with missing work_consents rows,
-- the 0605 down-migration materializes state='off' across all 4 plans with strictly monotonic revisions so 0596 fallback
-- can never restore revoked authority.
select set_config('w.pre_off_rev', (select revision::text from atum_private.work_account_consents where owner = current_setting('w.owner')::uuid), true);
delete from atum_private.work_consents where owner = current_setting('w.owner')::uuid and provider in ('claude', 'antigravity');
with active_devices as (
  select d.owner_principal as owner, array_agg(d.device_service_id order by d.device_service_id) as devices
  from (
    select d.owner_principal, d.device_service_id,
      row_number() over (partition by d.owner_principal order by d.device_service_id) as n
    from atum_private.device_services d
    join atum_private.work_routes w
      on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
    where d.state = 'active'
  ) d where d.n <= 32 group by d.owner_principal
),
desired as (
  select
    ac.owner, p.plan as provider,
    case when eff.is_on then 'on' else 'off' end as state,
    eff.is_on as all_owner_agents,
    '{}'::uuid[] as agents,
    case when eff.is_on then ad.devices else '{}'::uuid[] end as devices,
    case when eff.is_on then (ac.also_when_scheduled and p.plan <> 'opencode-go') else false end as also_when_scheduled,
    greatest(coalesce(c.revision, 0), ac.revision) + 1 as revision,
    case when eff.is_on then coalesce(ac.granted_at, clock_timestamp()) else c.granted_at end as granted_at,
    case when eff.is_on then null when eff.is_paused then c.revoked_at else coalesce(ac.revoked_at, c.revoked_at, clock_timestamp()) end as revoked_at,
    clock_timestamp() as updated_at
  from atum_private.work_account_consents ac
  cross join (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
  left join atum_private.work_consents c on c.owner = ac.owner and c.provider = p.plan
  left join active_devices ad on ad.owner = ac.owner
  cross join lateral (
    select
      (ac.state = 'on' and coalesce(c.state = 'off' and c.revoked_at > ac.granted_at, false)) as is_paused,
      (ac.state = 'on' and not coalesce(c.state = 'off' and c.revoked_at > ac.granted_at, false) and ad.devices is not null) as is_on
  ) eff
  where ac.owner = current_setting('w.owner')::uuid
),
materialized as (
  insert into atum_private.work_consents (
    owner, provider, state, agents, devices, also_when_scheduled,
    revision, granted_at, revoked_at, updated_at, all_owner_agents
  )
  select owner, provider, state, agents, devices, also_when_scheduled,
    revision, granted_at, revoked_at, updated_at, all_owner_agents
  from desired
  on conflict (owner, provider) do update set
    state = excluded.state, all_owner_agents = excluded.all_owner_agents, agents = excluded.agents,
    devices = excluded.devices, also_when_scheduled = excluded.also_when_scheduled,
    revision = excluded.revision, granted_at = excluded.granted_at,
    revoked_at = excluded.revoked_at, updated_at = excluded.updated_at
  returning provider, revision
)
select is((select count(*)::int from materialized), 4, 'rollback materialization updates/creates all 4 plan rows for revoked account consent');
select is((select count(*)::int from atum_private.work_consents where owner = current_setting('w.owner')::uuid and state = 'off'
    and not also_when_scheduled and revision > current_setting('w.pre_off_rev')::bigint), 4,
  'all 4 plans have explicit state=off tombstones at strictly higher revisions so 0596 fallback stays closed on rollback');

-- Re-granting after revoke starts fresh and clears all pre-revoke pauses.
select is(pg_temp.ac_set(true)->'pausedPlans', '[]'::jsonb, 're-granting after master revoke clears stale per-plan pauses');
select ok(
  atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'claude')
  and atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'antigravity'),
  're-granting after master revoke restores coverage for all plans');

-- P1-4 rollback semantics (on + foreground-only + paused plan + monotonic revisions):
-- Switch account consent to foreground-only (alsoWhenScheduled=false), leave a legacy codex row with
-- also_when_scheduled=true, pause claude, and delete antigravity/opencode-go rows to mimic 0596 fallback risk.
select pg_temp.ac_set(false);
update atum_private.work_consents
  set state = 'on', all_owner_agents = true, agents = '{}', devices = array[current_setting('w.dev')::uuid],
      also_when_scheduled = true, granted_at = clock_timestamp(), revoked_at = null
  where owner = current_setting('w.owner')::uuid and provider = 'codex';
select atum.device_service_work_consent_revoke(current_setting('w.owner')::uuid,
  '{"operation":"work_consent_revoke","provider":"claude"}');
delete from atum_private.work_consents
  where owner = current_setting('w.owner')::uuid and provider in ('antigravity', 'opencode-go');
select set_config('w.pre_fg_ac_rev', (select revision::text from atum_private.work_account_consents where owner = current_setting('w.owner')::uuid), true);
select set_config('w.pre_fg_claude_rev', (select revision::text from atum_private.work_consents where owner = current_setting('w.owner')::uuid and provider = 'claude'), true);

with active_devices as (
  select d.owner_principal as owner, array_agg(d.device_service_id order by d.device_service_id) as devices
  from (
    select d.owner_principal, d.device_service_id,
      row_number() over (partition by d.owner_principal order by d.device_service_id) as n
    from atum_private.device_services d
    join atum_private.work_routes w
      on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
    where d.state = 'active'
  ) d where d.n <= 32 group by d.owner_principal
),
desired as (
  select
    ac.owner, p.plan as provider,
    case when eff.is_on then 'on' else 'off' end as state,
    eff.is_on as all_owner_agents,
    '{}'::uuid[] as agents,
    case when eff.is_on then ad.devices else '{}'::uuid[] end as devices,
    case when eff.is_on then (ac.also_when_scheduled and p.plan <> 'opencode-go') else false end as also_when_scheduled,
    greatest(coalesce(c.revision, 0), ac.revision) + 1 as revision,
    case when eff.is_on then coalesce(ac.granted_at, clock_timestamp()) else c.granted_at end as granted_at,
    case when eff.is_on then null when eff.is_paused then c.revoked_at else coalesce(ac.revoked_at, c.revoked_at, clock_timestamp()) end as revoked_at,
    clock_timestamp() as updated_at
  from atum_private.work_account_consents ac
  cross join (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
  left join atum_private.work_consents c on c.owner = ac.owner and c.provider = p.plan
  left join active_devices ad on ad.owner = ac.owner
  cross join lateral (
    select
      (ac.state = 'on' and coalesce(c.state = 'off' and c.revoked_at > ac.granted_at, false)) as is_paused,
      (ac.state = 'on' and not coalesce(c.state = 'off' and c.revoked_at > ac.granted_at, false) and ad.devices is not null) as is_on
  ) eff
  where ac.owner = current_setting('w.owner')::uuid
),
materialized as (
  insert into atum_private.work_consents (
    owner, provider, state, agents, devices, also_when_scheduled,
    revision, granted_at, revoked_at, updated_at, all_owner_agents
  )
  select owner, provider, state, agents, devices, also_when_scheduled,
    revision, granted_at, revoked_at, updated_at, all_owner_agents
  from desired
  on conflict (owner, provider) do update set
    state = excluded.state, all_owner_agents = excluded.all_owner_agents, agents = excluded.agents,
    devices = excluded.devices, also_when_scheduled = excluded.also_when_scheduled,
    revision = excluded.revision, granted_at = excluded.granted_at,
    revoked_at = excluded.revoked_at, updated_at = excluded.updated_at
  returning provider
)
select is((select count(*)::int from materialized), 4, 'P1-4: foreground-only rollback materializes all 4 plans');

-- Simulate work_account_consents dropped after rollback and verify all 3 projections.
delete from atum_private.work_account_consents where owner = current_setting('w.owner')::uuid;
select ok(
  atum_private.work_consent_record(current_setting('w.owner')::uuid, 'codex')->>'state' = 'on'
  and atum_private.work_consent_record(current_setting('w.owner')::uuid, 'codex')->>'alsoWhenScheduled' = 'false'
  and (atum_private.work_consent_record(current_setting('w.owner')::uuid, 'codex')->>'revision')::bigint > current_setting('w.pre_fg_ac_rev')::bigint
  and atum_private.work_consent_record(current_setting('w.owner')::uuid, 'antigravity')->>'state' = 'on'
  and atum_private.work_consent_record(current_setting('w.owner')::uuid, 'antigravity')->>'alsoWhenScheduled' = 'false'
  and (atum_private.work_consent_record(current_setting('w.owner')::uuid, 'antigravity')->>'revision')::bigint > current_setting('w.pre_fg_ac_rev')::bigint
  and atum_private.work_consent_record(current_setting('w.owner')::uuid, 'claude')->>'state' = 'off'
  and (atum_private.work_consent_record(current_setting('w.owner')::uuid, 'claude')->>'revision')::bigint > current_setting('w.pre_fg_claude_rev')::bigint,
  'P1-4: work_consent_record preserves foreground-only, paused Claude, and strictly monotonic revisions after rollback');
select ok((select bool_and(
    not (p->>'alsoWhenScheduled')::boolean
    and (p->>'revision')::bigint > current_setting('w.pre_fg_ac_rev')::bigint
    and case when p->>'provider' = 'claude' then p->>'state' = 'off' and (p->>'revision')::bigint > current_setting('w.pre_fg_claude_rev')::bigint else true end
  )
  from jsonb_array_elements(atum.device_service_work_sync_pull_13(current_setting('w.owner')::uuid, jsonb_build_object(
    'operation', 'work_sync_pull', 'deviceServiceId', current_setting('w.dev'),
    'accountId', current_setting('w.owner'), 'appliedSeq', 0, 'routeEpoch', 1, 'contract', '1.6', 'planConsent', true))->'planConsents') p),
  'P1-4: sync_pull_13 preserves foreground-only, paused Claude, and strictly monotonic revisions after rollback');
select ok((select bool_and(
    not (r->>'alsoWhenScheduled')::boolean
    and (r->>'consentRevision')::bigint > current_setting('w.pre_fg_ac_rev')::bigint
    and case when r->>'provider' = 'claude' then not (r->>'consented')::boolean and (r->>'consentRevision')::bigint > current_setting('w.pre_fg_claude_rev')::bigint
             else (r->>'consented')::boolean end
  )
  from jsonb_array_elements(pg_temp.cloud()) r
  where r->>'deviceServiceId' = current_setting('w.dev')),
  'P1-4: agent_runtime_work_subscriptions preserves foreground-only, paused Claude, and strictly monotonic revisions after rollback');

-- P1-4 (Sol R3): Owner with connected Claude/Antigravity work_subscription_facts and NO work_account_consents row
-- must also receive explicit state='off', also_when_scheduled=false rows on rollback so restored 0596 fallback
-- logic does not authorize unattended work, while pre-existing legacy work_consents rows are never clobbered.
select set_config('w.uncons_owner', atum.matrix_resolve_principal('https://work.test', 'O-WRELAY-UNCONS')->>'principal', true);
select set_config('w.uncons_agent', atum.matrix_assign_agent(current_setting('w.uncons_owner')::uuid, 'https://work.test', 'wrelay-uncons1', '@wrelay-uncons1:work.test')::text, true);
select set_config('w.uncons_dev', 'ebb1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
insert into atum_private.device_services(device_service_id, owner_principal, display_name, os_version,
  identity_key_spki, identity_key_id, approval_key_spki, approval_key_id,
  matrix_user_id, matrix_device_id, matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state)
select current_setting('w.uncons_dev')::uuid, current_setting('w.uncons_owner')::uuid, 'Unconsented Mac', '26.6.2',
  k, atum_private.key_id(k), k, atum_private.key_id(k), '@uncons:work.test', 'WRELAYUNC1',
  repeat('d', 43), 1, array['terminal'], array['fixture'], 'active'
from (select repeat('f', 89)::bytea || int2send(82::smallint) as k) keys;
select atum.device_service_work_enroll(current_setting('w.uncons_owner')::uuid, jsonb_build_object(
  'operation', 'work_enroll', 'deviceServiceId', current_setting('w.uncons_dev'),
  'socketPath', '/Users/nm/.atum/w/0123456789ac/g',
  'gateId', jsonb_build_object('deviceServiceId', current_setting('w.uncons_dev'), 'accountId', current_setting('w.uncons_owner'), 'routeEpoch', 1)));
update atum_private.work_routes set grant_accepted_ms = 1790000000000, grant_epoch = 1
  where device_service_id = current_setting('w.uncons_dev')::uuid;
select atum.device_service_work_sync_pull_12(current_setting('w.uncons_owner')::uuid, jsonb_build_object(
  'operation', 'work_sync_pull', 'deviceServiceId', current_setting('w.uncons_dev'),
  'accountId', current_setting('w.uncons_owner'), 'appliedSeq', 0, 'routeEpoch', 1, 'contract', '1.2'));
insert into atum_private.work_subscription_facts(device_service_id, provider, state, observed_ms, models)
values
  (current_setting('w.uncons_dev')::uuid, 'claude', 'connected', pg_temp.now_ms(), '[{"id":"claude-opus-5-5","displayName":"Claude"}]'::jsonb),
  (current_setting('w.uncons_dev')::uuid, 'antigravity', 'connected', pg_temp.now_ms(), '[{"id":"antigravity-fixture","displayName":"Antigravity"}]'::jsonb);

-- Second unconsented owner with a pre-existing legacy work_consents row for codex to prove ON CONFLICT DO NOTHING.
select set_config('w.leg_owner', atum.matrix_resolve_principal('https://work.test', 'O-WRELAY-LEG')->>'principal', true);
select set_config('w.leg_dev', 'eab1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
insert into atum_private.device_services(device_service_id, owner_principal, display_name, os_version,
  identity_key_spki, identity_key_id, approval_key_spki, approval_key_id,
  matrix_user_id, matrix_device_id, matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state)
select current_setting('w.leg_dev')::uuid, current_setting('w.leg_owner')::uuid, 'Legacy Mac', '26.6.2',
  k, atum_private.key_id(k), k, atum_private.key_id(k), '@leg:work.test', 'WRELAYLEG1',
  repeat('e', 43), 1, array['terminal'], array['fixture'], 'active'
from (select repeat('f', 89)::bytea || int2send(83::smallint) as k) keys;
select atum.device_service_work_enroll(current_setting('w.leg_owner')::uuid, jsonb_build_object(
  'operation', 'work_enroll', 'deviceServiceId', current_setting('w.leg_dev'),
  'socketPath', '/Users/nm/.atum/w/0123456789ad/g',
  'gateId', jsonb_build_object('deviceServiceId', current_setting('w.leg_dev'), 'accountId', current_setting('w.leg_owner'), 'routeEpoch', 1)));
update atum_private.work_routes set grant_accepted_ms = 1790000000000, grant_epoch = 1
  where device_service_id = current_setting('w.leg_dev')::uuid;
insert into atum_private.work_subscription_facts(device_service_id, provider, state, observed_ms, models)
values (current_setting('w.leg_dev')::uuid, 'claude', 'connected', pg_temp.now_ms(), '[{"id":"claude-opus-5-5","displayName":"Claude"}]'::jsonb);
insert into atum_private.work_consents(owner, provider, state, agents, devices, also_when_scheduled, revision, granted_at, revoked_at, all_owner_agents)
values (current_setting('w.leg_owner')::uuid, 'codex', 'on', '{}', array[current_setting('w.leg_dev')::uuid], false, 4, clock_timestamp(), null, true);

-- Mirror 0596's restored work_consent_covers predicate from 0605_work_account_consent.down.sql verbatim.
create function pg_temp.work_consent_covers_0596(p_owner uuid, p_device uuid, p_agent uuid, p_provider text) returns boolean
language sql stable as $$
  select exists(
    select 1
    from atum_private.device_services d
    join atum_private.work_routes w on w.device_service_id = d.device_service_id and w.enrollment_epoch = d.enrollment_epoch
    left join atum_private.work_consents c on c.owner = p_owner and c.provider = p_provider
    left join atum_private.work_agent_state s on s.device_service_id = d.device_service_id and s.agent_principal = p_agent
    where d.device_service_id = p_device and d.owner_principal = p_owner and d.state = 'active'
      and atum_private.work_agent_eligible(p_owner, p_agent)
      and not coalesce(s.excluded, false)
      and case when c.owner is null then p_provider <> 'opencode-go' and coalesce(s.announced, false) and exists(
        select 1 from atum_private.work_subscription_facts f where f.device_service_id = p_device and f.provider = p_provider and f.state = 'connected')
      else c.state = 'on' and p_device = any(c.devices) and
        (c.all_owner_agents or (p_agent = any(c.agents) and coalesce(s.announced, false))) end
  )
$$;

-- Confirm the 0596 fallback WOULD have authorized both connected plans before unconsented rollback materialization.
select ok(
  pg_temp.work_consent_covers_0596(current_setting('w.uncons_owner')::uuid, current_setting('w.uncons_dev')::uuid, current_setting('w.uncons_agent')::uuid, 'claude')
  and pg_temp.work_consent_covers_0596(current_setting('w.uncons_owner')::uuid, current_setting('w.uncons_dev')::uuid, current_setting('w.uncons_agent')::uuid, 'antigravity'),
  'P1-4 (pre-fix hazard): 0596 fallback covers unconsented connected Claude/Antigravity without explicit off rows');

-- Execute the exact unconsented-owner rollback materialization pass from 0605_work_account_consent.down.sql.
with unconsented_owners as (
  select distinct d.owner_principal as owner
  from atum_private.device_services d
  join atum_private.work_subscription_facts f
    on f.device_service_id = d.device_service_id
  left join atum_private.work_account_consents ac
    on ac.owner = d.owner_principal
  where ac.owner is null
    and d.owner_principal in (current_setting('w.uncons_owner')::uuid, current_setting('w.leg_owner')::uuid)
),
unconsented_materialized as (
  insert into atum_private.work_consents (
    owner, provider, state, agents, devices, also_when_scheduled,
    revision, granted_at, revoked_at, updated_at, all_owner_agents
  )
  select
    uo.owner,
    p.plan,
    'off',
    '{}'::uuid[],
    '{}'::uuid[],
    false,
    1,
    null,
    clock_timestamp(),
    clock_timestamp(),
    false
  from unconsented_owners uo
  cross join (values ('codex'), ('claude'), ('antigravity'), ('opencode-go')) p(plan)
  on conflict (owner, provider) do nothing
  returning owner, provider, revision, agents, devices, also_when_scheduled, all_owner_agents
),
logged as (
  insert into atum_private.work_consent_events (
    owner, provider, kind, revision, agents, devices, also_when_scheduled, all_owner_agents
  )
  select owner, provider, 'revoke', revision, agents, devices, also_when_scheduled, all_owner_agents
  from unconsented_materialized
  returning owner, provider
)
select is((select count(*)::int from logged), 7,
  'P1-4: unconsented rollback pass materializes 4 off rows for w.uncons_owner and 3 missing plans for w.leg_owner');

select is(
  (select count(*)::int from atum_private.work_consents
   where owner = current_setting('w.uncons_owner')::uuid
     and state = 'off' and not also_when_scheduled and not all_owner_agents
     and agents = '{}'::uuid[] and devices = '{}'::uuid[]
     and revision = 1 and revoked_at is not null),
  4,
  'P1-4: unconsented owner with connected facts gets explicit state=off, also_when_scheduled=false rows across all 4 plans');

select ok(
  not pg_temp.work_consent_covers_0596(current_setting('w.uncons_owner')::uuid, current_setting('w.uncons_dev')::uuid, current_setting('w.uncons_agent')::uuid, 'claude')
  and not pg_temp.work_consent_covers_0596(current_setting('w.uncons_owner')::uuid, current_setting('w.uncons_dev')::uuid, current_setting('w.uncons_agent')::uuid, 'antigravity')
  and not exists (
    select 1 from atum_private.work_consents c
    where c.owner = current_setting('w.uncons_owner')::uuid
      and c.provider in ('claude', 'antigravity')
      and coalesce(c.also_when_scheduled, true)
  ),
  'P1-4: restored 0596 coverage and scheduled fallback do NOT authorize unattended work for unconsented connected owner');

select ok((
  select state = 'on' and revision = 4 and not also_when_scheduled and all_owner_agents
  from atum_private.work_consents
  where owner = current_setting('w.leg_owner')::uuid and provider = 'codex'
), 'P1-4: ON CONFLICT DO NOTHING preserves pre-existing legacy work_consents row untouched');

-- ── 6. Safe backfill invariants: paused plans, Go-only foreground owner (P1-2), and 0596 observed_ms upgrade (P1-3a) ─
-- Create two additional isolated owners for Go-only backfill (w.go_owner) and 0596 observed_ms upgrade (w.obs_owner).
select set_config('w.go_owner', atum.matrix_resolve_principal('https://work.test', 'O-WRELAY-GO')->>'principal', true);
select set_config('w.obs_owner', atum.matrix_resolve_principal('https://work.test', 'O-WRELAY-OBS')->>'principal', true);
select set_config('w.obs_agent', atum.matrix_assign_agent(current_setting('w.obs_owner')::uuid, 'https://work.test', 'wrelay-obs1', '@wrelay-obs1:work.test')::text, true);
select set_config('w.obs_dev', 'e8b1d4e3-8f72-4a1b-8d4c-3e5f7a9b1c2d', true);
insert into atum_private.device_services(device_service_id, owner_principal, display_name, os_version,
  identity_key_spki, identity_key_id, approval_key_spki, approval_key_id,
  matrix_user_id, matrix_device_id, matrix_fingerprint, enrollment_epoch, scopes, pinned_controller_keys, state)
select current_setting('w.obs_dev')::uuid, current_setting('w.obs_owner')::uuid, 'Upgrade Mac', '26.6.2',
  k, atum_private.key_id(k), k, atum_private.key_id(k), '@obs:work.test', 'WRELAYOBS1',
  repeat('c', 43), 1, array['terminal'], array['fixture'], 'active'
from (select repeat('f', 89)::bytea || int2send(81::smallint) as k) keys;
select atum.device_service_work_enroll(current_setting('w.obs_owner')::uuid, jsonb_build_object(
  'operation', 'work_enroll', 'deviceServiceId', current_setting('w.obs_dev'),
  'socketPath', '/Users/nm/.atum/w/0123456789ab/g',
  'gateId', jsonb_build_object('deviceServiceId', current_setting('w.obs_dev'), 'accountId', current_setting('w.obs_owner'), 'routeEpoch', 1)));
update atum_private.work_routes set grant_accepted_ms = 1790000000000, grant_epoch = 1
  where device_service_id = current_setting('w.obs_dev')::uuid;
-- Seed a 0596-era connected fact with observed_ms = 1790000000000 and NO work_consents row for w.obs_owner.
insert into atum_private.work_subscription_facts(device_service_id, provider, state, observed_ms, models)
  values (current_setting('w.obs_dev')::uuid, 'claude', 'connected', 1790000000000, '[{"id":"claude-opus-5-5","displayName":"Claude"}]'::jsonb);

-- Clear consent tables for all 4 backfill test owners and seed pre-0605 state.
delete from atum_private.work_account_consent_events
  where owner in (current_setting('w.owner')::uuid, current_setting('w.other')::uuid, current_setting('w.go_owner')::uuid, current_setting('w.obs_owner')::uuid);
delete from atum_private.work_account_consents
  where owner in (current_setting('w.owner')::uuid, current_setting('w.other')::uuid, current_setting('w.go_owner')::uuid, current_setting('w.obs_owner')::uuid);
delete from atum_private.work_consents
  where owner in (current_setting('w.owner')::uuid, current_setting('w.other')::uuid, current_setting('w.go_owner')::uuid, current_setting('w.obs_owner')::uuid);
-- Also clear unconsented subscription facts for w.owner so w.owner tests the pure work_consents revision path (max_rev=5).
delete from atum_private.work_subscription_facts
  where device_service_id in (select device_service_id from atum_private.device_services where owner_principal = current_setting('w.owner')::uuid)
    and provider not in ('codex', 'claude');

insert into atum_private.work_consents(owner, provider, state, agents, devices, also_when_scheduled, revision, granted_at, revoked_at, all_owner_agents)
values
  (current_setting('w.owner')::uuid, 'codex', 'on', '{}', array[current_setting('w.dev')::uuid], true, 2, timestamptz '2026-11-25 10:00:00+00', null, true),
  (current_setting('w.owner')::uuid, 'claude', 'off', '{}', '{}', false, 5, null, timestamptz '2026-11-20 10:00:00+00', false),
  (current_setting('w.other')::uuid, 'codex', 'off', '{}', '{}', false, 3, null, timestamptz '2026-11-22 10:00:00+00', false),
  (current_setting('w.go_owner')::uuid, 'opencode-go', 'on', '{}', array[current_setting('w.dev')::uuid], false, 2, timestamptz '2026-11-26 10:00:00+00', null, true);

-- Execute the exact 0605 backfill query across the 4 test owners.
with scoped_owners(owner) as (
  values
    (current_setting('w.owner')::uuid),
    (current_setting('w.other')::uuid),
    (current_setting('w.go_owner')::uuid),
    (current_setting('w.obs_owner')::uuid)
),
unconsented_facts as (
  select d.owner_principal as owner, max(f.observed_ms) as max_observed_ms
  from atum_private.device_services d
  join scoped_owners so on so.owner = d.owner_principal
  join atum_private.work_subscription_facts f on f.device_service_id = d.device_service_id
  left join atum_private.work_consents fc
    on fc.owner = d.owner_principal and fc.provider = f.provider
  where fc.owner is null
  group by d.owner_principal
),
consent_agg as (
  select
    c.owner,
    bool_or(c.state = 'on') as has_any_on,
    coalesce(bool_or(c.also_when_scheduled) filter (where c.state = 'on' and c.provider <> 'opencode-go'), false) as any_non_go_sched,
    max(c.revision) as max_c_rev,
    least(
      coalesce(min(c.granted_at) filter (where c.state = 'on'), clock_timestamp()),
      coalesce(min(c.revoked_at) filter (where c.state = 'off') - interval '1 millisecond', clock_timestamp())
    ) as backfilled_granted_at
  from atum_private.work_consents c
  join scoped_owners so on so.owner = c.owner
  group by c.owner
),
on_candidates as (
  select
    ca.owner,
    ca.any_non_go_sched as also_when_scheduled,
    greatest(
      1::bigint,
      ca.max_c_rev,
      case when uf.max_observed_ms is not null then uf.max_observed_ms + 1 else 0::bigint end
    ) as rev,
    ca.backfilled_granted_at
  from consent_agg ca
  left join unconsented_facts uf on uf.owner = ca.owner
  where ca.has_any_on
),
inserted_on as (
  insert into atum_private.work_account_consents (
    owner, state, also_when_scheduled, revision, granted_at, revoked_at, updated_at
  )
  select owner, 'on', also_when_scheduled, rev, backfilled_granted_at, null, clock_timestamp()
  from on_candidates
  on conflict (owner) do nothing
  returning owner, revision, also_when_scheduled
),
off_candidates as (
  select
    uf.owner,
    greatest(coalesce(ca.max_c_rev, 0::bigint), uf.max_observed_ms) + 1 as rev
  from unconsented_facts uf
  left join consent_agg ca on ca.owner = uf.owner
  where not coalesce(ca.has_any_on, false)
),
inserted_off as (
  insert into atum_private.work_account_consents (
    owner, state, also_when_scheduled, revision, granted_at, revoked_at, updated_at
  )
  select owner, 'off', false, rev, null, clock_timestamp(), clock_timestamp()
  from off_candidates
  on conflict (owner) do nothing
  returning owner, revision, also_when_scheduled
)
insert into atum_private.work_account_consent_events (owner, kind, revision, also_when_scheduled)
select owner, 'grant', revision, also_when_scheduled from inserted_on
union all
select owner, 'revoke', revision, also_when_scheduled from inserted_off;

select is(pg_temp.ac_read()->>'state', 'on', 'backfill creates account grant for owner with >=1 on row');
select is(pg_temp.ac_read()->>'revision', '5', 'backfill revision takes max existing revision');
select is(pg_temp.ac_read()->'pausedPlans', '["claude"]'::jsonb,
  'backfill preserves pre-existing explicit state=off row as paused override even when revoked before codex was granted');
select ok(
  not atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev')::uuid, current_setting('w.a1')::uuid, 'claude')
  and atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev2')::uuid, current_setting('w.a1')::uuid, 'codex')
  and atum_private.work_consent_covers(current_setting('w.owner')::uuid, current_setting('w.dev2')::uuid, current_setting('w.a1')::uuid, 'antigravity'),
  'backfill keeps Claude paused while unlocking Codex and Antigravity across all Macs');
select is(pg_temp.ac_read(current_setting('w.other')::uuid)->>'state', 'off',
  'owner with only revoked rows is NOT backfilled');

-- P1-2: Go-only foreground owner MUST NOT receive also_when_scheduled=true for Codex/Claude/Antigravity.
select is(pg_temp.ac_read(current_setting('w.go_owner')::uuid)->>'state', 'on',
  'P1-2: Go-only owner receives account grant');
select is(pg_temp.ac_read(current_setting('w.go_owner')::uuid)->>'alsoWhenScheduled', 'false',
  'P1-2: Go-only foreground owner keeps alsoWhenScheduled=false (never implicitly scheduled)');
select is(atum_private.work_consent_record(current_setting('w.go_owner')::uuid, 'codex')->>'alsoWhenScheduled', 'false',
  'P1-2: projected Codex consent for Go-only owner stays foreground-only');

-- P1-3(a): Upgrade from a 0596 observed_ms snapshot (1790000000000) never moves revision backward!
select is(pg_temp.ac_read(current_setting('w.obs_owner')::uuid)->>'state', 'off',
  'P1-3(a): 0596 implicit-only owner fails closed after upgrade');
select ok((pg_temp.ac_read(current_setting('w.obs_owner')::uuid)->>'revision')::bigint > 1790000000000,
  'P1-3(a): 0596 observed_ms upgrade revision is strictly above 1790000000000');
select ok((select p->>'state' = 'off' and (p->>'revision')::bigint > 1790000000000
  from jsonb_array_elements(atum.device_service_work_sync_pull_13(current_setting('w.obs_owner')::uuid, jsonb_build_object(
    'operation', 'work_sync_pull', 'deviceServiceId', current_setting('w.obs_dev'),
    'accountId', current_setting('w.obs_owner'), 'appliedSeq', 0, 'routeEpoch', 1, 'contract', '1.6', 'planConsent', true))->'planConsents') p
  where p->>'provider' = 'claude'),
  'P1-3(a): sync_pull_13 after 0596 upgrade projects state=off at revision > observed_ms');
select ok((pg_temp.ac_set(true, null, current_setting('w.obs_owner')::uuid)->>'revision')::bigint > 1790000000001,
  'P1-3(a): subsequent account grant advances strictly above upgrade floor');

-- ── 7. Account deletion erasure hook: work_account_consents* AND 0602 peer_bot_rooms (P1-7) ──────────────────────────
select ok(
  position('delete from atum_private.work_account_consents where owner=p;' in
    pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)) > 0
  and position('delete from atum_private.work_account_consent_events where owner=p;' in
    pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)) > 0
  and position('update atum_private.peer_bot_rooms' in
    pg_get_functiondef('atum_private.account_deletion_erase_principal(uuid,uuid,text)'::regprocedure)) > 0,
  'account_deletion_erase_principal explicitly erases work_account_consents* and redacts peer_bot_rooms');
-- Live dual-login account_deletion_erase_principal execution lives in
-- supabase/tests/0605_account_deletion_work_consent.test.sql (run as supabase_admin in CI).

select * from finish();
rollback;
