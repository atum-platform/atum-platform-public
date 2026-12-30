\set ON_ERROR_STOP on
begin;
set local search_path = public, extensions;
select no_plan();

create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_state text; v_msg text; v_detail text;
begin
  execute p_sql; return 'no error';
exception when others then
  get stacked diagnostics v_state = returned_sqlstate, v_msg = message_text, v_detail = pg_exception_detail;
  return v_state || ':' || v_msg || coalesce(':' || nullif(v_detail, ''), '');
end $$;

create function pg_temp.ac_read(p_owner uuid, p_extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.device_service_work_account_consent_read(p_owner, '{"operation":"work_account_consent_read"}'::jsonb || p_extra)
$$;

create function pg_temp.ac_set(p_owner uuid, p_sched boolean, p_extra jsonb default '{}') returns jsonb
language sql as $$
  select atum.device_service_work_account_consent_set(p_owner,
    jsonb_build_object('operation', 'work_account_consent_set', 'alsoWhenScheduled', p_sched) || p_extra)
$$;

create function pg_temp.ac_revoke(p_owner uuid) returns jsonb
language sql as $$
  select atum.device_service_work_account_consent_revoke(p_owner, '{"operation":"work_account_consent_revoke"}'::jsonb)
$$;

-- ── 1. Security definer, search_path, and privilege invariants ───────────────────────────────────────────────────────
select ok(
  has_function_privilege('service_role', 'atum.device_service_work_account_consent_read(uuid,jsonb)', 'EXECUTE')
  and has_function_privilege('service_role', 'atum.device_service_work_account_consent_set(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.device_service_work_account_consent_read(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('public', 'atum.device_service_work_account_consent_set(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.device_service_work_account_consent_read(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_work_account_consent_read(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum.device_service_work_account_consent_set(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum.device_service_work_account_consent_set(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('ledger_service', 'atum.device_service_work_account_consent_set(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('atum_drive_ingress', 'atum.device_service_work_account_consent_set(uuid,jsonb)', 'EXECUTE')
  and not has_function_privilege('public', 'atum_private.work_account_consent_has_history(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'atum_private.work_account_consent_has_history(uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'atum_private.work_account_consent_has_history(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'atum_private.work_account_consent_has_history(uuid)', 'EXECUTE'),
  '0616 preserves service_role-only RPC grants and keeps work_account_consent_has_history private');

select is((
  select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname in ('atum', 'atum_private')
    and p.proname like '%work_account_consent%'
    and not (p.prosecdef and p.proconfig @> array['search_path=pg_catalog, pg_temp'])
), 0, 'every work_account_consent* function is security definer with fixed search_path');

-- ── 2. Fixtures: distinct owners for each onboarding / history scenario ──────────────────────────────────────────────
select set_config('c.fresh',       atum.matrix_resolve_principal('https://nf2a.test', 'NF2A-FRESH')->>'principal', true);
select set_config('c.legacy_rev',  atum.matrix_resolve_principal('https://nf2a.test', 'NF2A-LEGACY-REV')->>'principal', true);
select set_config('c.acct_rev',    atum.matrix_resolve_principal('https://nf2a.test', 'NF2A-ACCT-REV')->>'principal', true);
select set_config('c.acct_ev',     atum.matrix_resolve_principal('https://nf2a.test', 'NF2A-ACCT-EV')->>'principal', true);
select set_config('c.legacy_ev',   atum.matrix_resolve_principal('https://nf2a.test', 'NF2A-LEGACY-EV')->>'principal', true);
select set_config('c.isolated',    atum.matrix_resolve_principal('https://nf2a.test', 'NF2A-ISOLATED')->>'principal', true);

-- ── 3. Brand-new untouched owner: backward-compatible read + includeHistory + conditional onboarding grant ───────────
select is(
  pg_temp.ac_read(current_setting('c.fresh')::uuid),
  '{"state":"off","alsoWhenScheduled":false,"revision":0,"pausedPlans":[]}'::jsonb,
  'default work_account_consent_read omits hasHistory for strict older clients');

select is(
  pg_temp.ac_read(current_setting('c.fresh')::uuid, '{"includeHistory":false}'::jsonb),
  '{"state":"off","alsoWhenScheduled":false,"revision":0,"pausedPlans":[]}'::jsonb,
  'includeHistory=false omits hasHistory and returns exact 0605 keys');

select is(
  pg_temp.ac_read(current_setting('c.fresh')::uuid, '{"includeHistory":true}'::jsonb),
  '{"state":"off","alsoWhenScheduled":false,"revision":0,"pausedPlans":[],"hasHistory":false}'::jsonb,
  'brand-new untouched owner reads hasHistory=false when includeHistory=true');

select set_config('c.fresh_grant',
  pg_temp.ac_set(current_setting('c.fresh')::uuid, true, '{"onlyIfUntouched":true}'::jsonb)::text, true);

select is(current_setting('c.fresh_grant')::jsonb->>'state', 'on',
  'onlyIfUntouched=true grants consent for brand-new untouched owner');
select is(current_setting('c.fresh_grant')::jsonb->>'revision', '1',
  'onlyIfUntouched=true starts brand-new owner at revision 1');
select is(current_setting('c.fresh_grant')::jsonb->>'alsoWhenScheduled', 'true',
  'onlyIfUntouched=true records requested alsoWhenScheduled flag');
select is(current_setting('c.fresh_grant')::jsonb->'pausedPlans', '[]'::jsonb,
  'onlyIfUntouched=true has empty pausedPlans');
select ok((current_setting('c.fresh_grant')::jsonb ? 'grantedAt')
  and not (current_setting('c.fresh_grant')::jsonb ? 'hasHistory'),
  'work_account_consent_set reply keeps exact 0605 shape without hasHistory');
select is((select count(*)::int from atum_private.work_account_consent_events
    where owner = current_setting('c.fresh')::uuid and kind = 'grant' and revision = 1), 1,
  'onlyIfUntouched=true logs exactly one grant event');

select ok(
  not (pg_temp.ac_read(current_setting('c.fresh')::uuid) ? 'hasHistory'),
  'default read after grant still omits hasHistory for older strict clients');
select is(
  pg_temp.ac_read(current_setting('c.fresh')::uuid, '{"includeHistory":true}'::jsonb)->>'hasHistory',
  'true',
  'includeHistory=true reports hasHistory=true after conditional onboarding grant');

-- Racing second conditional write (e.g. Mac B) fails cleanly with zero mutation.
select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, false, '{"onlyIfUntouched":true}'::jsonb)$q$, current_setting('c.fresh'))),
  'PT409:work_account_consent_already_configured',
  'second onlyIfUntouched=true call fails with PT409 work_account_consent_already_configured');
select is(
  (select row(state, also_when_scheduled, revision)::text from atum_private.work_account_consents
    where owner = current_setting('c.fresh')::uuid),
  '(on,t,1)',
  'rejected second conditional write leaves work_account_consents completely untouched');
select is(
  (select count(*)::int from atum_private.work_account_consent_events
    where owner = current_setting('c.fresh')::uuid),
  1,
  'rejected second conditional write appends no event row');

-- ── 4. Owner with ONLY revoked legacy work_consents row (reads as rev 0!) ────────────────────────────────────────────
select atum.device_service_work_consent_revoke(
  current_setting('c.legacy_rev')::uuid,
  '{"operation":"work_consent_revoke","provider":"claude"}'::jsonb
);

select is((select count(*)::int from atum_private.work_account_consents where owner = current_setting('c.legacy_rev')::uuid), 0,
  'owner with only legacy revoked provider row has no work_account_consents row');
select is(
  pg_temp.ac_read(current_setting('c.legacy_rev')::uuid),
  '{"state":"off","alsoWhenScheduled":false,"revision":0,"pausedPlans":[]}'::jsonb,
  'owner with only legacy revoked provider row still projects rev 0 without includeHistory');
select is(
  pg_temp.ac_read(current_setting('c.legacy_rev')::uuid, '{"includeHistory":true}'::jsonb),
  '{"state":"off","alsoWhenScheduled":false,"revision":0,"pausedPlans":[],"hasHistory":true}'::jsonb,
  'includeHistory=true detects legacy revoked work_consents row even when account projection is rev 0');

select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, true, '{"onlyIfUntouched":true}'::jsonb)$q$, current_setting('c.legacy_rev'))),
  'PT409:work_account_consent_already_configured',
  'onlyIfUntouched=true refuses owner with only revoked legacy work_consents row');
select is((select count(*)::int from atum_private.work_account_consents where owner = current_setting('c.legacy_rev')::uuid), 0,
  'refused conditional write creates no work_account_consents row');
select is((select count(*)::int from atum_private.work_account_consent_events where owner = current_setting('c.legacy_rev')::uuid), 0,
  'refused conditional write creates no work_account_consent_events row');
select is((select state from atum_private.work_consents where owner = current_setting('c.legacy_rev')::uuid and provider = 'claude'), 'off',
  'refused conditional write leaves legacy revoked work_consents row untouched');

-- Deliberate Settings reauthorization (onlyIfUntouched omitted or false) still succeeds!
select is(
  pg_temp.ac_set(current_setting('c.legacy_rev')::uuid, false, '{"onlyIfUntouched":false}'::jsonb)->>'state',
  'on',
  'explicit Settings write with onlyIfUntouched=false still reauthorizes legacy-revoked owner');
select ok(
  (pg_temp.ac_read(current_setting('c.legacy_rev')::uuid)->>'revision')::bigint > 1,
  'Settings reauthorization advances revision strictly above legacy revoke revision');

-- ── 5. Previously granted-then-revoked account (Two-Mac race / revoked account) ──────────────────────────────────────
select pg_temp.ac_set(current_setting('c.acct_rev')::uuid, true);
select pg_temp.ac_revoke(current_setting('c.acct_rev')::uuid);

select is(
  pg_temp.ac_read(current_setting('c.acct_rev')::uuid, '{"includeHistory":true}'::jsonb)->>'hasHistory',
  'true',
  'granted-then-revoked account reports hasHistory=true');
select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, true, '{"onlyIfUntouched":true}'::jsonb)$q$, current_setting('c.acct_rev'))),
  'PT409:work_account_consent_already_configured',
  'onlyIfUntouched=true refuses previously granted-then-revoked account');
select is(
  (select row(state, revision)::text from atum_private.work_account_consents
    where owner = current_setting('c.acct_rev')::uuid),
  '(off,2)',
  'refused conditional write preserves revoked account consent state and revision');
select is(
  (select count(*)::int from atum_private.work_account_consent_events
    where owner = current_setting('c.acct_rev')::uuid),
  2,
  'refused conditional write appends no event to revoked account');
select is(
  pg_temp.ac_set(current_setting('c.acct_rev')::uuid, true)->>'state',
  'on',
  'ordinary work_account_consent_set without onlyIfUntouched still reauthorizes revoked account');

-- ── 6. Event-only history tables (defense in depth) ──────────────────────────────────────────────────────────────────
insert into atum_private.work_account_consent_events (owner, kind, revision, also_when_scheduled)
values (current_setting('c.acct_ev')::uuid, 'revoke', 1, false);
select is(
  pg_temp.ac_read(current_setting('c.acct_ev')::uuid, '{"includeHistory":true}'::jsonb)->>'hasHistory',
  'true',
  'row in work_account_consent_events alone marks hasHistory=true');
select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, true, '{"onlyIfUntouched":true}'::jsonb)$q$, current_setting('c.acct_ev'))),
  'PT409:work_account_consent_already_configured',
  'onlyIfUntouched=true refuses owner with work_account_consent_events row');
select is((select count(*)::int from atum_private.work_account_consents where owner = current_setting('c.acct_ev')::uuid), 0,
  'refusal on work_account_consent_events leaves work_account_consents empty');

insert into atum_private.work_consent_events (owner, provider, kind, revision)
values (current_setting('c.legacy_ev')::uuid, 'codex', 'revoke', 1);
select is(
  pg_temp.ac_read(current_setting('c.legacy_ev')::uuid, '{"includeHistory":true}'::jsonb)->>'hasHistory',
  'true',
  'row in work_consent_events alone marks hasHistory=true');
select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, true, '{"onlyIfUntouched":true}'::jsonb)$q$, current_setting('c.legacy_ev'))),
  'PT409:work_account_consent_already_configured',
  'onlyIfUntouched=true refuses owner with work_consent_events row');

-- Cross-owner isolation: other owners' history never blocks a fresh untouched owner.
select is(
  pg_temp.ac_read(current_setting('c.isolated')::uuid, '{"includeHistory":true}'::jsonb)->>'hasHistory',
  'false',
  'history on other owners never leaks into isolated untouched owner');
select is(
  pg_temp.ac_set(current_setting('c.isolated')::uuid, false, '{"onlyIfUntouched":true}'::jsonb)->>'state',
  'on',
  'isolated untouched owner succeeds with onlyIfUntouched=true');

-- ── 7. Invalid inputs and authorization checks ───────────────────────────────────────────────────────────────────────
select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, true, '{"onlyIfUntouched":"yes"}'::jsonb)$q$, current_setting('c.isolated'))),
  'P0001:matrix_invalid:invalid',
  'non-boolean string onlyIfUntouched raises matrix_invalid');
select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, true, '{"onlyIfUntouched":1}'::jsonb)$q$, current_setting('c.isolated'))),
  'P0001:matrix_invalid:invalid',
  'numeric onlyIfUntouched raises matrix_invalid');
select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, true, '{"onlyIfUntouched":null}'::jsonb)$q$, current_setting('c.isolated'))),
  'P0001:matrix_invalid:invalid',
  'null onlyIfUntouched raises matrix_invalid');
select is(
  pg_temp.err(format($q$select pg_temp.ac_set(%L::uuid, true, '{"onlyIfUntouched":true,"resumePlan":"claude"}'::jsonb)$q$, current_setting('c.isolated'))),
  'P0001:matrix_invalid:invalid',
  'combining onlyIfUntouched=true with resumePlan raises matrix_invalid');
select is(
  pg_temp.err(format($q$select pg_temp.ac_read(%L::uuid, '{"includeHistory":"true"}'::jsonb)$q$, current_setting('c.isolated'))),
  'P0001:matrix_invalid:invalid',
  'non-boolean includeHistory raises matrix_invalid');
select is(
  pg_temp.err(format($q$select pg_temp.ac_read(%L::uuid, '{"includeHistory":null}'::jsonb)$q$, current_setting('c.isolated'))),
  'P0001:matrix_invalid:invalid',
  'null includeHistory raises matrix_invalid');
select is(
  pg_temp.err(format($q$select pg_temp.ac_read(%L::uuid, '{"hasHistory":false}'::jsonb)$q$, current_setting('c.isolated'))),
  'P0001:matrix_invalid:invalid',
  'caller-supplied hasHistory on read is rejected with matrix_invalid');
select is(
  pg_temp.err($q$select pg_temp.ac_set(gen_random_uuid(), true, '{"onlyIfUntouched":true}'::jsonb)$q$),
  'P0001:matrix_denied',
  'unknown principal is rejected with matrix_denied on conditional set');
select is(
  pg_temp.err($q$select pg_temp.ac_read(gen_random_uuid(), '{"includeHistory":true}'::jsonb)$q$),
  'P0001:matrix_denied',
  'unknown principal is rejected with matrix_denied on history read');

select * from finish();
rollback;
