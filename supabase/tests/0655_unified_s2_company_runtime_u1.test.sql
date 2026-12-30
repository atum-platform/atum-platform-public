-- REQ-TEAMSPACE-UNIFIED-S2-RUNTIME-01, wave U1, lane S: pgTAP for 0655.
-- Covers U1 acceptance 1-9, 11 and 12 at the SQL level. What only a second session, the Gateway or Shell can
-- prove (true lock races, the stub-upstream failure classes, the live Synapse reader set) is named in the session
-- log, never claimed here.
-- REPEATABLE READ: atum.host_key_release requires it (0637), and every other assertion is isolation-neutral.
begin isolation level repeatable read;
create extension if not exists pgtap with schema extensions;
set local search_path = public, extensions;
select no_plan();
\ir fixtures/0467_company_host.seed.sql

-- ── Helpers ──────────────────────────────────────────────────────────────────────────────────────────────────
-- err: the error a statement raises, as `message` or `message:detail`; `no_error` when it raises nothing. The
-- statement's writes are rolled back when it raises, kept when it does not.
create function pg_temp.err(p_sql text) returns text language plpgsql as $$
declare v_detail text;
begin
  execute p_sql;
  return 'no_error';
exception when others then
  get stacked diagnostics v_detail = pg_exception_detail;
  return sqlerrm || case when coalesce(v_detail, '') <> '' then ':' || v_detail else '' end;
end $$;
-- probe: run `p_setup`, then return `p_probe`'s one text value (or `ERR:message[:detail]`), and ALWAYS roll both
-- back. This is how a branch (an abort, a removal, a pause) is observed without leaving the main line.
create function pg_temp.probe(p_setup text, p_probe text) returns text language plpgsql as $$
declare v text; v_detail text;
begin
  begin
    if coalesce(p_setup, '') <> '' then execute p_setup; end if;
    begin
      execute p_probe into v;
    exception when others then
      get stacked diagnostics v_detail = pg_exception_detail;
      v := 'ERR:' || sqlerrm || case when coalesce(v_detail, '') <> '' then ':' || v_detail else '' end;
    end;
    raise exception using errcode = 'U1655', message = coalesce(v, '<null>');
  exception when sqlstate 'U1655' then
    return sqlerrm;
  end;
end $$;
create function pg_temp.g(p_name text) returns uuid language sql as $$ select current_setting(p_name)::uuid $$;
create function pg_temp.dig(p_text text) returns text language sql as $$
  select encode(sha256(convert_to(p_text, 'UTF8')), 'hex') $$;
create function pg_temp.now_ms(p_age_seconds numeric default 0) returns bigint language sql as $$
  select ((extract(epoch from clock_timestamp()) - p_age_seconds) * 1000)::bigint $$;
-- Shell's server-derived proof for the default channel, for one member.
create function pg_temp.csrc(p_member uuid, p_readers boolean default true, p_age_seconds numeric default 0)
returns jsonb language sql as $$
  select jsonb_build_object('channelId', pg_temp.g('d0.channel'), 'memberPrincipal', p_member,
    'admissionGeneration', (select a.generation from atum_private.company_channel_admissions a
      where a.company = pg_temp.g('d0.company') and a.channel = pg_temp.g('d0.channel') and a.member = p_member),
    'channelGeneration', (select ch.generation from atum_private.company_channels ch where ch.id = pg_temp.g('d0.channel')),
    'threadRootEventId', '$u1root', 'readersProved', p_readers, 'originServerTs', pg_temp.now_ms(p_age_seconds)) $$;
create function pg_temp.psrc(p_readers boolean default true, p_age_seconds numeric default 0) returns jsonb
language sql as $$
  select jsonb_build_object('memberPrincipal', pg_temp.g('d0.member'), 'readersProved', p_readers,
    'originServerTs', pg_temp.now_ms(p_age_seconds)) $$;
create function pg_temp.room() returns text language sql as $$
  select room from atum_private.company_channel_rooms where channel = pg_temp.g('d0.channel') $$;
-- One shared-agent turn call: reserve, check or settle for `p_event` under capability `p_cap`.
create function pg_temp.turn(p_event text, p_phase text, p_cap text, p_more jsonb default '{}',
  p_member uuid default null, p_readers boolean default true) returns jsonb language sql as $$
  select atum.company_turn('d0-company-runtime', pg_temp.room(), p_event,
    pg_temp.csrc(coalesce(p_member, pg_temp.g('d0.owner')), p_readers), p_phase,
    jsonb_build_object('capabilityDigest', pg_temp.dig(p_cap)) || p_more) $$;
create function pg_temp.chunk(p_kind text, p_index integer, p_count integer, p_payload text) returns jsonb
language sql as $$
  select jsonb_build_object('kind', p_kind, 'chunkIndex', p_index, 'chunkCount', p_count, 'payloadDigest', p_payload) $$;
create function pg_temp.trow(p_event text) returns atum_private.company_turns language sql as $$
  select t from atum_private.company_turns t where t.agent in (pg_temp.g('d0.agent'), pg_temp.g('d0.pair')) and t.event = p_event $$;
-- The predecessor of a function 0655 changed in place, rebuilt from the stored DDL under a session-local name.
create function pg_temp.materialize(p_signature text, p_name text) returns void language plpgsql as $$
declare v_ddl text; v_proname text := split_part(p_signature, '(', 1);
begin
  select ddl into strict v_ddl from atum_private.company_s2_predecessors where signature = p_signature;
  if position('FUNCTION ' || v_proname || '(' in v_ddl) = 0 then raise exception 'materialize: % not found', v_proname; end if;
  execute replace(v_ddl, 'FUNCTION ' || v_proname || '(', 'FUNCTION pg_temp.' || p_name || '(');
end $$;
create function pg_temp.cron_has_turn_sweep() returns boolean language plpgsql as $$
declare v boolean;
begin
  if to_regclass('cron.job') is null then return true; end if;
  execute $q$select exists (select 1 from cron.job where jobname = 'atum-company-work-runs'
    and command = 'select atum.company_work_runs_sweep(); select atum.company_turns_sweep()')$q$ into v;
  return v;
end $$;
select set_config('u1.host_digest', pg_temp.dig('d0-host-secret'), false);
select set_config('u1.executor', (select executor::text from atum_private.company_ai_agents where agent = pg_temp.g('d0.agent')), false);
select set_config('u1.pair_executor', (select executor::text from atum_private.company_private_cos_bindings where agent = pg_temp.g('d0.pair')), false);
select set_config('u1.random', (select id::text from atum_private.company_channels
  where company = pg_temp.g('d0.company') and system_key is null), false);
select set_config('u1.computer', computer::text, false), set_config('u1.incarnation', incarnation::text, false)
  from atum_private.agent_runtime where agent = pg_temp.g('d0.agent');

-- ── Acceptance 11: nothing new is reachable by a client role ─────────────────────────────────────────────────
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'atum_private' and c.relkind = 'r' and c.relname in ('company_s2_predecessors',
    'company_s2_model_aliases', 'company_s2_markers', 'company_s2_policy', 'company_s2_release',
    'company_runtime_cutovers', 'company_s2_matrix_sessions', 'company_s2_health', 'company_turns',
    'company_turn_calls', 'company_turn_notice_lines') and c.relrowsecurity), 11,
  'the eleven new tables live in atum_private with RLS enabled');
select is((select count(*)::int from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join unnest(array['anon', 'authenticated', 'service_role', 'ledger_service']) r(role)
  cross join unnest(array['select', 'insert', 'update', 'delete', 'truncate', 'references', 'trigger']) p(priv)
  where n.nspname = 'atum_private' and c.relkind = 'r' and (c.relname like 'company\_s2\_%'
    or c.relname in ('company_runtime_cutovers', 'company_turns', 'company_turn_calls', 'company_turn_notice_lines'))
    and has_table_privilege(r.role, c.oid, p.priv)), 0, 'no role holds any privilege on a new table');
select is((select count(*)::int from unnest(array['anon', 'authenticated']) r(role)
  cross join unnest(array['select', 'insert', 'update', 'references']) p(priv)
  where has_column_privilege(r.role, 'atum_private.s2_company_turn_receipts', 'daily_budget_micro_protons', p.priv)), 0,
  'the additive receipt column is not reachable by a client role');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  cross join unnest(array['public', 'anon', 'authenticated']) r(role)
  where n.nspname in ('atum', 'atum_private') and (p.proname like 'company\_s2\_%' or p.proname like 'company\_turn%'
    or p.proname like 'company\_cutover\_%' or p.proname like 'company\_runtime\_cutover\_%' or p.proname like '%\_pre\_0655')
    and has_function_privilege(r.role, p.oid, 'execute')), 0, 'no new function is executable by public, anon or authenticated');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where (n.nspname = 'atum_private' and (p.proname like 'company\_s2\_%' or p.proname like 'company\_turn%'
      or p.proname like 'company\_cutover\_%') or p.proname like '%\_pre\_0655')
    and has_function_privilege('service_role', p.oid, 'execute')), 0,
  'private helpers and predecessor copies are owner-only');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and (p.proname like 'company\_s2\_%' or p.proname like 'company\_turn%'
      or p.proname like 'company\_runtime\_cutover\_%')
    and not has_function_privilege('service_role', p.oid, 'execute')), 0, 'every new RPC is granted to service_role');
select is((select array_agg(p.proname::text order by p.proname) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'atum' and (p.proname like 'company\_s2\_%' or p.proname like 'company\_turn%'
      or p.proname like 'company\_runtime\_cutover\_%') and has_function_privilege('ledger_service', p.oid, 'execute')),
  array['company_turn_model_charge', 'company_turn_model_dispatched', 'company_turn_model_reserve'],
  'the Gateway ledger role reaches exactly the three money RPCs');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='atum' and (p.proname like 'company\_s2\_%' or p.proname like 'company\_turn%'
    or p.proname like 'company\_runtime\_cutover\_%')
    and (not p.prosecdef or not coalesce(p.proconfig @> array['search_path=pg_catalog, pg_temp'],false))),
  0, 'all new RPCs are security definers with a pinned search path');
select is((select count(*)::int from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  cross join lateral aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) acl
  where n.nspname in ('atum','atum_private') and p.proname like '%\_pre\_0655' and acl.grantee<>p.proowner),
  0, 'no non-owner role has any grant on a predecessor copy');
select is((select count(*)::int from atum_private.company_s2_predecessors), 14, 'fourteen predecessors are recorded');
select is((select count(*)::int from atum_private.company_s2_predecessors p
  where p.mode = 'wrap' and md5((select prosrc from pg_proc where oid = p.copy_signature::regprocedure)) = p.body_md5), 7,
  'every wrapped predecessor is kept as a byte-identical copy');
select is((select count(*)::int from atum_private.company_s2_predecessors p
  where md5((select prosrc from pg_proc where oid = p.signature::regprocedure)) = p.installed_md5), 14,
  'every installed body matches the md5 the rollback will check');
select ok(pg_temp.cron_has_turn_sweep(), 'the turn sweep runs in the every-minute Work sweep job');
select is((select count(*)::int from atum_private.company_turn_notice_lines), 10, 'ten locked notice lines');
select is((select array_agg(distinct notice_kind order by notice_kind) from atum_private.company_turn_notice_lines),
  array['busy', 'daily_limit', 'insufficient_funds', 'interrupted', 'unavailable'], 'the five notice kinds, two languages each');

-- ── Acceptance 1: golden equivalence for a non-cohort company (no policy row, no cutover row) ────────────────
select pg_temp.materialize('atum.host_key_release(uuid,uuid,text,uuid,uuid,bigint,text,text)', 'key_release_pre');
select pg_temp.materialize('atum.company_funding_settle(uuid,bigint)', 'funding_settle_pre');
select pg_temp.materialize('atum.company_ai_session_rotate_begin(uuid,text,uuid,jsonb)', 'rotate_begin_pre');
select pg_temp.materialize('atum_private.company_ai_membership_plan_snapshot(uuid,uuid,bigint,boolean)', 'snapshot_pre');
select pg_temp.materialize('atum_private.company_ai_membership_plan(uuid,text,uuid,uuid)', 'plan_pre');
select pg_temp.materialize('atum.company_host_execute(text,jsonb,jsonb)', 'host_execute_pre');
select is(atum_private.company_runtime_scope(a), atum_private.company_runtime_scope_pre_0655(a), 'golden: runtime scope ' || label)
  from (values (pg_temp.g('d0.agent'), 'shared'), (pg_temp.g('d0.pair'), 'pair')) v(a, label);
select is(atum_private.company_host_agent_binding(a), atum_private.company_host_agent_binding_pre_0655(a), 'golden: host binding ' || label)
  from (values (pg_temp.g('d0.agent'), 'shared'), (pg_temp.g('d0.pair'), 'pair')) v(a, label);
select is(atum.agent_runtime_host_account(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation),
    atum.agent_runtime_host_account_pre_0655(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation),
    'golden: account projection')
  from atum_private.agent_runtime r where r.owner = pg_temp.g('d0.company');
select is(pg_temp.err($$select atum.agent_runtime_matrix_session('d0-company-runtime')$$),
  pg_temp.err($$select atum.agent_runtime_matrix_session_pre_0655('d0-company-runtime')$$), 'golden: Matrix session, shared');
select is(pg_temp.err($$select atum.agent_runtime_matrix_session('d0-pair-runtime')$$),
  pg_temp.err($$select atum.agent_runtime_matrix_session_pre_0655('d0-pair-runtime')$$), 'golden: Matrix session, pair');
select is(atum.company_bot_key_ready(pg_temp.g('d0.company'), pg_temp.g('d0.agent')),
  atum.company_bot_key_ready_pre_0655(pg_temp.g('d0.company'), pg_temp.g('d0.agent')), 'golden: bot key readiness');
select is(atum_private.company_ai_current_state(a), atum_private.company_ai_current_state_pre_0655(a), 'golden: display state')
  from atum_private.company_ai_agents a where a.agent = pg_temp.g('d0.agent');
select is(atum.host_key_release(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation, 'chat', null),
    pg_temp.key_release_pre(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation, 'chat', null),
    'golden: key scope on an unprofiled host')
  from atum_private.agent_runtime r where r.owner = pg_temp.g('d0.company');
select is(atum.host_key_release(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation, 'chat', null)->>'scope',
    'legacy', 'a non-cohort organization on an unprofiled host still answers legacy')
  from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent');
select is(pg_temp.probe($$update atum_private.agent_runtime_hosts set payment_authority_profile = 'atum.payment-authority/1'
      where computer = pg_temp.g('u1.computer')$$,
    $$select (atum.host_key_release(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation, 'chat', null)->>'scope')
      || '|' || (pg_temp.key_release_pre(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation, 'chat', null)->>'scope')
      from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent')$$),
  'company_only|company_only', 'golden: key scope on a profiled host');
select is(atum_private.company_ai_membership_plan_snapshot(pg_temp.g('d0.company'), ch.id, 1, cur),
    pg_temp.snapshot_pre(pg_temp.g('d0.company'), ch.id, 1, cur), 'golden: membership snapshot')
  from atum_private.company_channels ch cross join (values (true), (false)) v(cur) where ch.company = pg_temp.g('d0.company');
update atum_private.company_channel_manager set lease_holder = gen_random_uuid(), lease_token = repeat('m', 40),
  lease_acquired = clock_timestamp(), lease_expires = clock_timestamp() + interval '1 hour' where singleton;
select is(pg_temp.probe('', format($$select atum_private.company_ai_membership_plan(%L, repeat('c', 64), %L, %L)::text$$,
      pg_temp.g('d0.controller'), pg_temp.g('d0.company'), ch.id)),
    pg_temp.probe('', format($$select pg_temp.plan_pre(%L, repeat('c', 64), %L, %L)::text$$,
      pg_temp.g('d0.controller'), pg_temp.g('d0.company'), ch.id)), 'golden: membership plan')
  from atum_private.company_channels ch where ch.company = pg_temp.g('d0.company');
select unalike(pg_temp.probe('', format($$select atum_private.company_ai_membership_plan(%L, repeat('c', 64), %L, %L)::text$$,
  pg_temp.g('d0.controller'), pg_temp.g('d0.company'), pg_temp.g('d0.channel'))), 'ERR:%', 'the membership plan answers for this fixture');
-- 0532's guard, verbatim, on the sixth controller function: a Hermes-placed agent (this fixture's placement) is
-- fenced whether or not its company is in the cohort; a controller-served agent is compared further down.
select is(pg_temp.err(format($$select atum.company_ai_session_rotate_begin(%L, repeat('c', 64), %L, '{}')$$,
    pg_temp.g('d0.controller'), pg_temp.g('u1.executor'))), 'runtime_fenced', 'rotation begin is fenced for a Hermes-placed agent');
select is(pg_temp.err(format($$select atum.company_turn('d0-pair-runtime', '!d0pair:company-host.invalid', '$g1', %L, 'reserve', '{}')$$,
    pg_temp.psrc())),
  pg_temp.err(format($$select atum.s2_company_turn('d0-pair-runtime', '!d0pair:company-host.invalid', '$g1', %L, 'reserve')$$,
    pg_temp.psrc() - 'readersProved' - 'originServerTs')), 'golden: the dispatcher is the predecessor for a non-cohort binding');
select is(pg_temp.err($$select atum.company_host_execute('d0-company-runtime', '{}', '{}')$$),
  pg_temp.err($$select pg_temp.host_execute_pre('d0-company-runtime', '{}', '{}')$$), 'golden: host execute refusal');
select ok(atum_private.company_s2_partition_admits(pg_temp.g('d0.company'), pg_temp.g('d0.agent'), ch.id),
    'a non-cohort agent is admitted to every channel by the partition predicate')
  from atum_private.company_channels ch where ch.company = pg_temp.g('d0.company');
-- A pilot / legacy reservation no turn owns settles through the legacy function exactly as its predecessor does.
select ledger._topup(pg_temp.g('d0.company'), 100000, 'u1 wallet', 'u1-wallet', atum_private.company_ledger_accounts(pg_temp.g('d0.company')));
create function pg_temp.legacy_reservation(p_scope text, p_ceiling bigint, p_key text) returns uuid language sql as $$
  insert into atum_private.company_funding_reservations(company, funding_revision, ceiling, hold, scope_kind, requester,
      agent, model_ceiling, compute_seconds)
    select pg_temp.g('d0.company'), f.revision, p_ceiling,
      (ledger._hold(pg_temp.g('d0.company'), p_ceiling, 'usage', p_key, atum_private.company_ledger_accounts(pg_temp.g('d0.company')))->>'hold')::uuid,
      p_scope, pg_temp.g('d0.owner'), pg_temp.g('d0.agent'), p_ceiling, 1
    from atum_private.company_funding_policy f where f.company = pg_temp.g('d0.company')
    returning id $$;
select set_config('u1.pilot', pg_temp.legacy_reservation('native_turn', 500, 'u1-pilot-hold')::text, false);
select is(pg_temp.probe('', format($$select atum.company_funding_settle(%L, 200)::text$$, pg_temp.g('u1.pilot'))),
  pg_temp.probe('', format($$select pg_temp.funding_settle_pre(%L, 200)::text$$, pg_temp.g('u1.pilot'))),
  'golden: a pilot native_turn reservation settles through the legacy function, unchanged');
select lives_ok(format($$select atum.company_funding_settle(%L, 200)$$, pg_temp.g('u1.pilot')), 'the pilot reservation settles');

-- ── Acceptance 12: the reconcile gate is read-only and cohort-only ───────────────────────────────────────────
select is((select array_agg(provolatile::text order by proname) from pg_proc
  where proname in ('company_s2_reconcile_eligible', 'company_s2_reconcile_companies')), array['s', 's'],
  'both reconcile gate functions are STABLE: they cannot write');
select ok(not atum.company_s2_reconcile_eligible(pg_temp.g('d0.controller'), pg_temp.g('d0.company')),
  'a non-cohort company is not eligible for the new reconcile caller');
select is(atum.company_s2_reconcile_companies(pg_temp.g('d0.controller'))->'companies', '[]'::jsonb,
  'the new caller class sees no company while none is in the cohort');

-- ── The cohort policy: default off, guarded ──────────────────────────────────────────────────────────────────
select is(pg_temp.err(format($$select atum.company_runtime_cutover_plan(%L, %L)$$, pg_temp.g('d0.company'), pg_temp.g('d0.agent'))),
  'cutover_not_in_cohort', 'plan refuses a company outside the cohort');
select is(pg_temp.err(format($$insert into atum_private.company_s2_policy(company, shared, model_alias) values (%L, true, 'nguyet-thuc')$$,
  pg_temp.g('d0.company'))), 'company_s2_policy_refused:explicit_caps_required', 'the policy needs explicit daily caps');
update atum_private.company_funding_policy set task_limit = 1000, company_daily_limit_micro_protons = 5000,
  requester_daily_limit_micro_protons = 3000 where company = pg_temp.g('d0.company');
select is(pg_temp.probe($$update atum_private.matrix_model_catalog set active = false where alias = 'nguyet-thuc'$$,
  format($$insert into atum_private.company_s2_policy(company, shared, model_alias) values (%L, true, 'nguyet-thuc') returning 'ok'$$,
    pg_temp.g('d0.company'))), 'ERR:company_s2_policy_refused:model_alias_not_allowed', 'a model outside the alias map is refused');
select is(pg_temp.err(format($$insert into atum_private.company_s2_policy(company, shared, pairs, model_alias) values (%L, true, true, 'nguyet-thuc')$$,
  pg_temp.g('d0.company'))), 'company_s2_policy_refused:g1_required', 'pairs need the G1 marker');
select is(pg_temp.err(format($$insert into atum_private.company_s2_policy(company, shared, brain, model_alias) values (%L, true, true, 'nguyet-thuc')$$,
  pg_temp.g('d0.company'))), 'company_s2_policy_refused:b0_required', 'brain needs the B0 marker');
select throws_ok(format($$insert into atum_private.company_s2_policy(company, shared, fleet, model_alias) values (%L, true, true, 'nguyet-thuc')$$,
  pg_temp.g('d0.company')), '23514', null, 'fleet cannot be switched on in this release');
select is(pg_temp.err(format($$insert into atum_private.company_s2_policy(company, shared, model_alias) values (%L, true, 'nguyet-thuc')$$,
  gen_random_uuid())), 'company_s2_policy_refused:company_unavailable', 'the policy needs a live company');
insert into atum_private.company_s2_policy(company, shared, model_alias) values (pg_temp.g('d0.company'), true, 'nguyet-thuc');
select is((select row(shared, pairs, brain, fleet, retention)::text from atum_private.company_s2_policy), '(t,f,f,f,undecided)',
  'the cohort row defaults every other switch off and the retention decision undecided');
select is(pg_temp.probe($$update atum_private.company_funding_policy set company_daily_limit_micro_protons = null where company = pg_temp.g('d0.company')$$,
  $$update atum_private.company_s2_policy set shared = false where company = pg_temp.g('d0.company') returning shared::text$$),
  'false', 'the switch can always be turned off, even after the caps were removed');
select is(pg_temp.probe($$update atum_private.company_funding_policy set company_daily_limit_micro_protons = null where company = pg_temp.g('d0.company');
    update atum_private.company_s2_policy set shared = false where company = pg_temp.g('d0.company')$$,
  $$update atum_private.company_s2_policy set shared = true where company = pg_temp.g('d0.company') returning shared::text$$),
  'ERR:company_s2_policy_refused:explicit_caps_required', 'and cannot be turned back on without them');
select is(atum_private.company_runtime_scope(pg_temp.g('d0.agent')), atum_private.company_runtime_scope_pre_0655(pg_temp.g('d0.agent')),
  'a cohort company whose agent is not cut over still runs the predecessor');

-- ── Acceptance 8: the cutover, step by step, for the shared agent ────────────────────────────────────────────
-- The agent starts on the controller, with the receipt 0466 requires (seeded as 0495's suite does).
update atum_private.agent_runtime r set ratelimit_override_receipt = jsonb_build_object('matrix_user', a.matrix_user,
    'override', jsonb_build_object('messages_per_second', 0, 'burst_count', 0), 'cleanup', 'complete')
  from atum.matrix_agents a where a.principal = r.agent and a.owner = r.owner and r.owner = pg_temp.g('d0.company');
delete from atum_private.agent_runtime_credentials where agent in (pg_temp.g('d0.agent'), pg_temp.g('d0.pair'));
update atum_private.agent_runtime set runtime = 'controller' where owner = pg_temp.g('d0.company');
select is(pg_temp.err(format($$select atum.company_ai_session_rotate_begin(%L, repeat('c', 64), x.id, '{}')$$, pg_temp.g('d0.controller'))),
    pg_temp.err(format($$select pg_temp.rotate_begin_pre(%L, repeat('c', 64), x.id, '{}')$$, pg_temp.g('d0.controller'))),
    'golden: rotation begin for a controller-served agent that is not cut over (' || x.kind || ')')
  from atum.matrix_executors x where x.id in (pg_temp.g('u1.executor'), pg_temp.g('u1.pair_executor'));
select set_config('u1.blockers', (atum.company_runtime_cutover_plan(pg_temp.g('d0.company'), pg_temp.g('d0.agent'))#>'{inventory,blockers}')::text, false);
select ok(current_setting('u1.blockers')::jsonb @> '["legacy_recovery_lineage_missing", "legacy_session_missing", "welcome_unpublished"]'::jsonb,
  'plan names what blocks the cutover: no legacy lineage, no owned session, welcome not published');
-- Held history has no G1, so the fixture's shared agent carries a default assistant; full history does not.
select is(current_setting('u1.blockers')::jsonb ? 'personal_automation_residue',
  exists (select 1 from atum.assistants where principal = pg_temp.g('d0.agent'))
    or exists (select 1 from atum_private.agent_routines where agent = pg_temp.g('d0.agent')),
  'placement refuses on personal-automation residue exactly when the agent has any');
select is((select state || ':' || kind from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.agent')),
  'planned:company', 'plan writes only the cutover row');
select is(pg_temp.err(format($$select atum.company_runtime_cutover_prepare(%L, %L, %L, %L, 'hermes:u1', '/srv/u1', 'u1-binding')$$,
  pg_temp.g('d0.company'), pg_temp.g('d0.agent'), pg_temp.g('u1.computer'), pg_temp.g('u1.incarnation'))),
  'cutover_retention_undecided', 'prepare refuses without the retention decision');
update atum_private.company_s2_policy set retention = 'retain_in_place' where company = pg_temp.g('d0.company');
create function pg_temp.prepare(p_agent text default 'd0.agent') returns jsonb language sql as $$
  select atum.company_runtime_cutover_prepare(pg_temp.g('d0.company'), pg_temp.g(p_agent), r.computer, r.incarnation,
    'hermes:u1', '/srv/u1', 'u1-binding') from atum_private.agent_runtime r where r.agent = pg_temp.g(p_agent) $$;
create function pg_temp.cut(p_step text, p_arg jsonb default null, p_agent text default 'd0.agent') returns jsonb
language plpgsql as $$
begin
  return case p_step
    when 'plan' then atum.company_runtime_cutover_plan(pg_temp.g('d0.company'), pg_temp.g(p_agent))
    when 'quiesce' then atum.company_runtime_cutover_quiesce(pg_temp.g('d0.company'), pg_temp.g(p_agent))
    when 'begin' then atum.company_runtime_cutover_begin(pg_temp.g('d0.company'), pg_temp.g(p_agent))
    when 'legacy_revoking' then atum.company_runtime_cutover_legacy_revoking(pg_temp.g('d0.company'), pg_temp.g(p_agent))
    when 'legacy_revoked' then atum.company_runtime_cutover_legacy_revoked(pg_temp.g('d0.company'), pg_temp.g(p_agent), p_arg)
    when 'finish' then atum.company_runtime_cutover_finish(pg_temp.g('d0.company'), pg_temp.g(p_agent), p_arg)
    when 'abort' then atum.company_runtime_cutover_abort(pg_temp.g('d0.company'), pg_temp.g(p_agent), p_arg)
    when 'reissue' then atum.company_runtime_cutover_reissue(pg_temp.g('d0.company'), pg_temp.g(p_agent))
  end;
end $$;
create function pg_temp.cstate(p_agent text default 'd0.agent') returns text language sql as $$
  select state from atum_private.company_runtime_cutovers where agent = pg_temp.g(p_agent) $$;
select matches(pg_temp.err($$select pg_temp.prepare()$$), '^cutover_blocked:legacy_recovery_lineage_missing,legacy_session_missing',
  'prepare refuses while a blocker stands, and names each');
-- Production's shape (U0-5: no organization-owned assistant row) and a published welcome.
delete from atum_private.agent_routines where agent = pg_temp.g('d0.agent');
delete from atum.assistants where principal = pg_temp.g('d0.agent');
update atum_private.company_onboarding_welcomes set state = 'published', published_event = '$u1welcome', published_at = clock_timestamp()
  where company = pg_temp.g('d0.company') and state = 'pending';
-- The legacy lineage a controller-served agent really has: a live session owned by a committed operation, custody,
-- a home placement and a lease generation.
update atum.matrix_executors set session_id = 'U1LEGACYSESSION', expires_at = clock_timestamp() + interval '1 hour'
  where id = pg_temp.g('u1.executor');
insert into atum_private.company_ai_session_operations(executor, action, assignment_epoch, home_epoch, store_generation, state, session_id, expires_at)
  values (pg_temp.g('u1.executor'), 'create', 1, 1, 1, 'committed', 'U1LEGACYSESSION', clock_timestamp() + interval '1 hour');
insert into atum_private.company_ai_custody(executor, assignment_epoch, home_epoch, store_generation, generation, sealed_ciphertext)
  values (pg_temp.g('u1.executor'), 1, 1, 1, 1, 'u1-retained-custody');
insert into atum_private.agent_home_placements(home_id, owner_principal, agent_principal, location_kind, home_epoch,
    placement_revision, selected_generation, rollback_floor_generation)
  values (gen_random_uuid(), pg_temp.g('d0.company'), pg_temp.g('d0.agent'), 'cloud', 1, 1, 1, 1);
insert into atum_private.cloud_lease_generations(agent, generation) values (pg_temp.g('d0.agent'), 1);
update atum_private.company_ai_identity_jobs set state = 'bound', controller = pg_temp.g('d0.controller'), bound_at = clock_timestamp()
  where company = pg_temp.g('d0.company');
select is(pg_temp.cut('plan')#>'{inventory,blockers}', '[]'::jsonb, 'a re-plan with the lineage present has no blocker');
select is(pg_temp.err($$select pg_temp.cut('quiesce')$$), 'cutover_state_invalid', 'quiesce refuses before prepare');
select is(pg_temp.err($$select pg_temp.cut('begin')$$), 'cutover_state_invalid', 'begin refuses before quiesce');
select is(pg_temp.err($$select pg_temp.cut('legacy_revoking')$$), 'cutover_state_invalid', 'the revocation refuses before begin');
select is(pg_temp.err($$select pg_temp.cut('finish', '{}')$$), 'cutover_state_invalid', 'finish refuses before the revocation');
select is(pg_temp.err($$select pg_temp.cut('reissue')$$), 'cutover_state_invalid', 'reissue refuses before begin');
select is(pg_temp.err(format($$select atum.company_runtime_cutover_quiesce(%L, %L)$$, pg_temp.g('d0.company'), pg_temp.g('d0.pair'))),
  'cutover_not_planned', 'a step refuses an agent with no cutover row');
-- 0323 leaves a published uncertainty notice in state uncertain. Model the retained U0 history
-- using 0537's queue fixture and the settled funding hold above. Missing evidence still blocks.
do $$
declare q bigint; f uuid := gen_random_uuid();
begin
  insert into atum.matrix_invocations(room,event,agent,owner,executor,request_hash,sender_device,agent_device,fence,state,expires_at)
    values(pg_temp.room(),'$old',pg_temp.g('d0.agent'),pg_temp.g('d0.company'),pg_temp.g('u1.executor'),
      repeat('a',64),'sender','agent',f,'completed',clock_timestamp()-interval '1 day');
  insert into atum_private.cloud_agent_queue(owner_principal,agent_principal,source,room_id,event_id,request_hash,
      origin_kind,state,terminal_reason,sender_device)
    values(pg_temp.g('d0.company'),pg_temp.g('d0.agent'),'matrix',pg_temp.room(),'$old',repeat('a',64),
      'other','done','uncertain','sender') returning seq into q;
  insert into atum_private.company_ai_runs(request_id,verified_hash,company,requester,requester_membership_epoch,
      channel,channel_admission_generation,thread_root,trigger_event,agent,assignment_epoch,queue_seq,invocation_fence,
      authority_generation,channel_generation,source_generation,publication_scope_digest,state,reservation)
    values(gen_random_uuid(),repeat('a',64),pg_temp.g('d0.company'),pg_temp.g('d0.owner'),1,pg_temp.g('d0.channel'),
      1,'$old','$old',pg_temp.g('d0.agent'),1,q,f,1,1,0,repeat('a',64),'uncertain',pg_temp.g('u1.pilot'));
end $$;
select is(pg_temp.err($$select pg_temp.prepare()$$), 'cutover_busy', 'uncertain work without delivery evidence still blocks');
insert into atum_private.cloud_agent_outbox(outbox_id,owner_principal,agent_principal,queue_seq,invocation_id,
    kind,status_code,body_sha256,body_key,transaction_id,lease_generation,state,published_event,published_at)
  select gen_random_uuid(),company,agent,queue_seq,invocation_fence,'status','couldnt_confirm',repeat('a',64),
    'history/body/old',gen_random_uuid(),1,'published','$oldstatus',clock_timestamp()
  from atum_private.company_ai_runs where agent=pg_temp.g('d0.agent') and trigger_event='$old';
select is(pg_temp.probe($$update atum_private.company_ai_runs set state='dispatched' where trigger_event='$old'$$,
  $$select pg_temp.prepare()::text$$), 'ERR:cutover_busy', 'a live run blocks even with retained delivery evidence');
select is(pg_temp.probe('', $$select pg_temp.prepare()->>'state'$$), 'prepared',
  'a terminal uncertainty with completed invocation, published outbox and settled hold is retained history');
-- A fresh pending rotation blocks prepare; a stale one is retained (the existing six-minute rule).
insert into atum_private.company_ai_session_operations(operation, executor, action, assignment_epoch, home_epoch, store_generation, state)
  values ('00000000-0000-4000-8000-000000000655', pg_temp.g('u1.executor'), 'rotate', 1, 1, 1, 'pending');
update atum.matrix_executors set state = 'rotating', operation_id = '00000000-0000-4000-8000-000000000655' where id = pg_temp.g('u1.executor');
select is(pg_temp.err($$select pg_temp.prepare()$$), 'cutover_busy', 'a fresh pending rotation blocks prepare');
update atum_private.company_ai_session_operations set created_at = clock_timestamp() - interval '7 minutes'
  where operation = '00000000-0000-4000-8000-000000000655';
-- A live controller lease is allowed at prepare.
insert into atum_private.company_ai_leases(executor, assignment_epoch, home_epoch, holder, token, generation, acquired_at, expires_at)
  values (pg_temp.g('u1.executor'), 1, 1, gen_random_uuid(), repeat('u', 40), 1, clock_timestamp(), clock_timestamp() + interval '5 minutes');
select is(pg_temp.prepare()->>'state', 'prepared', 'prepare accepts a live lease and a stale rotation');
select is((select op.state || ':' || op.session_id || ':' || x.state from atum_private.company_ai_session_operations op
    join atum.matrix_executors x on x.id = op.executor where op.operation = '00000000-0000-4000-8000-000000000655'),
  'retained:U1LEGACYSESSION:active', 'the stale rotation is retained and the executor returns to active');
select is((select row(runtime, state, desired)::text from atum_private.agent_runtime where agent = pg_temp.g('d0.agent')),
  '(controller,active,stopped)', 'prepare stops the controller runtime through the native configure');
select is((select partition_channel::text || '|' || partition_room from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.agent')),
  current_setting('d0.channel') || '|' || pg_temp.room(), 'the partition is the default channel and its room');
select is((select string_agg(case when channel = pg_temp.g('d0.channel') then 'default' else 'other' end || '=' || desired::text, ',' order by desired desc)
    from atum_private.company_ai_channel_memberships where agent = pg_temp.g('d0.agent')), 'default=true,other=false',
  'prepare rewrites channel membership through the partition predicate');
select is(pg_temp.prepare()->>'state', 'prepared', 'prepare is idempotent');
select is(pg_temp.err(format($$select atum.company_ai_session_rotate_begin(%L, repeat('c', 64), %L, '{}')$$,
  pg_temp.g('d0.controller'), pg_temp.g('u1.executor'))), 'runtime_fenced', 'rotation begin is refused after prepare');
select is(pg_temp.err(format($$select atum.company_ai_configure(%L, %L, %L)$$, pg_temp.g('d0.owner'), pg_temp.g('d0.company'),
  jsonb_build_object('schemaVersion', 1, 'requestId', gen_random_uuid(), 'expectedRevision',
    (select revision from atum_private.company_ai_agents where agent = pg_temp.g('d0.agent')), 'enabled', false))),
  'matrix_unavailable', 'a pause is refused while the cutover holds quiescence');
-- The partition predicate at its four sites, for a cut-over agent.
select ok(not atum_private.company_s2_partition_admits(pg_temp.g('d0.company'), pg_temp.g('d0.agent'), pg_temp.g('u1.random'))
  and atum_private.company_s2_partition_admits(pg_temp.g('d0.company'), pg_temp.g('d0.agent'), pg_temp.g('d0.channel')),
  'the predicate admits the partition channel only');
select is(atum_private.company_ai_membership_plan_snapshot(pg_temp.g('d0.company'), pg_temp.g('d0.channel'), 1, true),
  pg_temp.snapshot_pre(pg_temp.g('d0.company'), pg_temp.g('d0.channel'), 1, true), 'site 1 (snapshot): the partition channel is unchanged');
select isnt(atum_private.company_ai_membership_plan_snapshot(pg_temp.g('d0.company'), pg_temp.g('u1.random'), 1, true),
  pg_temp.snapshot_pre(pg_temp.g('d0.company'), pg_temp.g('u1.random'), 1, true), 'site 1 (snapshot): another channel no longer desires the agent');
create function pg_temp.plan_desired(p_function text, p_channel uuid) returns text language sql as $$
  select pg_temp.probe(format($q$select %s(%L, repeat('c', 64), %L, %L)$q$, p_function, pg_temp.g('d0.controller'), pg_temp.g('d0.company'), p_channel),
    format($q$select desired::text from atum_private.company_ai_channel_memberships where channel = %L and agent = %L$q$, p_channel, pg_temp.g('d0.agent'))) $$;
select is(pg_temp.plan_desired('atum_private.company_ai_membership_plan', pg_temp.g('u1.random')) || '|' ||
    pg_temp.plan_desired('pg_temp.plan_pre', pg_temp.g('u1.random')) || '|' ||
    pg_temp.plan_desired('atum_private.company_ai_membership_plan', pg_temp.g('d0.channel')), 'false|true|true',
  'site 2 (plan overload): another channel is written not-desired, where the predecessor wrote desired; the partition channel stays desired');
select is(pg_temp.probe(format($$insert into atum_private.company_channels(id, company, display_name, state, created_by)
      values ('00000000-0000-4000-8000-0000000c0655', %L, 'u1 new channel', 'active', %L)$$, pg_temp.g('d0.company'), pg_temp.g('d0.owner')),
    format($$select desired::text from atum_private.company_ai_channel_memberships
      where channel = '00000000-0000-4000-8000-0000000c0655' and agent = %L$$, pg_temp.g('d0.agent'))),
  'false', 'site 3 (channel trigger): a new channel does not desire the cut-over agent');

-- Step 3 refuses a live lease, passes once it expired without anyone releasing it, and retires the row.
select is(pg_temp.err($$select pg_temp.cut('quiesce')$$), 'cutover_lease_live', 'quiesce refuses a live lease');
select is(pg_temp.probe($$select pg_temp.cut('abort')$$,
    $$select c.state || '|' || coalesce(c.partition_room, 'none') || '|' || r.desired || '|' ||
        (select count(*) from atum_private.company_ai_channel_memberships m where m.agent = c.agent and m.desired)
      from atum_private.company_runtime_cutovers c join atum_private.agent_runtime r on r.agent = c.agent
      where c.agent = pg_temp.g('d0.agent')$$),
  'planned|none|running|2', 'abort from prepared: back to planned, partition cleared, memberships restored, controller running');
update atum_private.company_ai_leases set acquired_at = clock_timestamp() - interval '2 minutes', expires_at = clock_timestamp() - interval '1 second'
  where executor = pg_temp.g('u1.executor');
select is(pg_temp.cut('quiesce')->>'state', 'quiesced', 'quiesce passes once the lease expired, with no release');
select is((select count(*)::int from atum_private.company_ai_leases where executor = pg_temp.g('u1.executor')), 0, 'the expired lease row is retired');
select is(pg_temp.cut('quiesce')->>'state', 'quiesced', 'quiesce is idempotent');
select is(pg_temp.probe($$select pg_temp.cut('abort')$$, $$select pg_temp.cstate() || '|' ||
    (select desired from atum_private.agent_runtime where agent = pg_temp.g('d0.agent'))$$), 'planned|running', 'abort from quiesced');
select is(pg_temp.err($$select pg_temp.cut('legacy_revoking')$$), 'cutover_state_invalid', 'the revocation refuses before the move window opens');

-- Step 4: the membership read-back, the rate-limit receipt, then the native begin.
select is(pg_temp.err($$select pg_temp.cut('begin')$$), 'cutover_membership_pending', 'begin refuses while the identity is still joined elsewhere');
update atum_private.company_ai_service_observations set membership = 'leave', join_event = null
  where principal = pg_temp.g('d0.agent') and channel = pg_temp.g('u1.random');
select is(pg_temp.probe($$update atum_private.agent_runtime set ratelimit_override_receipt = null where agent = pg_temp.g('d0.agent')$$,
  $$select pg_temp.cut('begin')::text$$), 'ERR:runtime_ratelimit_pending', 'begin keeps the native rate-limit gate');
select is(pg_temp.probe(format($$insert into atum_private.company_ai_leases(executor, assignment_epoch, home_epoch, holder, token, generation, acquired_at, expires_at)
    values (%L, 1, 1, gen_random_uuid(), repeat('v', 40), 1, clock_timestamp(), clock_timestamp() + interval '5 minutes')$$, pg_temp.g('u1.executor')),
  $$select pg_temp.cut('begin')::text$$), 'ERR:cutover_lease_live', 'begin re-proves quiescence');
select is(pg_temp.cut('begin')->>'state', 'begun', 'begin opens the move window');
select is((select row(runtime, state, target_runtime, desired)::text from atum_private.agent_runtime where agent = pg_temp.g('d0.agent')),
  '(controller,moving,hermes,stopped)', 'the runtime row is moving to hermes');
select is(pg_temp.err($$select pg_temp.cut('reissue')$$), 'cutover_move_live', 'reissue refuses a live move');
select is(pg_temp.probe($$select pg_temp.cut('abort')$$, $$select pg_temp.cstate() || '|' ||
    (select row(runtime, state, desired)::text from atum_private.agent_runtime where agent = pg_temp.g('d0.agent'))$$),
  'planned|(controller,active,running)', 'abort from begun takes the native abort');
-- An expired move: the revocation refuses, reissue takes a fresh native begin.
select set_config('u1.generation', (select generation::text from atum_private.agent_runtime where agent = pg_temp.g('d0.agent')), false);
update atum_private.agent_runtime set moving_deadline = clock_timestamp() - interval '1 second' where agent = pg_temp.g('d0.agent');
select is(pg_temp.err($$select pg_temp.cut('legacy_revoking')$$), 'cutover_move_expired', 'the revocation refuses an expired move');
select is(pg_temp.probe($$select pg_temp.cut('abort')$$, $$select pg_temp.cstate() || '|' ||
    (select row(runtime, state, desired)::text from atum_private.agent_runtime where agent = pg_temp.g('d0.agent'))$$),
  'planned|(controller,active,running)', 'abort with an expired move still ends on a running controller');
select is(pg_temp.cut('reissue')->>'state', 'begun', 'reissue after an expired move keeps the step reached');
select ok((select state = 'moving' and moving_deadline > clock_timestamp() and generation > current_setting('u1.generation')::bigint
  from atum_private.agent_runtime where agent = pg_temp.g('d0.agent')), 'reissue opens a new window on a new generation');

-- Step 5: the two SQL steps of the legacy session revocation.
select is(pg_temp.probe($$update atum_private.company_ai_session_operations set state = 'revoked' where executor = pg_temp.g('u1.executor')$$,
  $$select pg_temp.cut('legacy_revoking')::text$$), 'ERR:cutover_session_unowned', 'no owning operation: the step refuses and nothing is revoked');
select is(pg_temp.cut('legacy_revoking')->>'legacySessionId', 'U1LEGACYSESSION', 'step 5a records the session it is about to revoke');
select is((select x.state || '|' || e.state || '|' || e.trust || '|' || (select count(*) from atum_private.company_ai_session_operations op
      where op.executor = x.id and op.state = 'uncertain')
    from atum.matrix_executors x join atum_private.cloud_enrollments e on e.executor = x.id where x.id = pg_temp.g('u1.executor')),
  'revoking|revoking|recovery_needed|1', 'step 5a: executor revoking, enrollment revoking, one operation uncertain');
select is(pg_temp.cut('legacy_revoking')->>'state', 'session_revoking', 'step 5a is idempotent');
select is(pg_temp.probe($$update atum_private.company_ai_session_operations set state='retained'
    where executor=pg_temp.g('u1.executor') and state='uncertain'$$,
  $$select pg_temp.cut('legacy_revoked','{"sessionId":"U1LEGACYSESSION","revokeReadbackVerified":true}')::text$$),
  'ERR:cutover_state_invalid', 'revocation cannot acknowledge a lost session operation');
select is(pg_temp.err($$select pg_temp.cut('finish', '{}')$$), 'cutover_state_invalid', 'finish refuses an interrupted revocation');
select is(pg_temp.err($$select pg_temp.cut('abort')$$), 'cutover_evidence_required', 'abort from session_revoking needs the revocation read-back');
select is(pg_temp.err($$select pg_temp.cut('legacy_revoked', '{"sessionId":"OTHER","revokeReadbackVerified":true}')$$),
  'cutover_evidence_required', 'step 5c refuses evidence for another session');
select is(pg_temp.err($$select pg_temp.cut('legacy_revoked', '{"sessionId":"U1LEGACYSESSION","revokeReadbackVerified":false}')$$),
  'cutover_evidence_required', 'step 5c refuses without the read-back');
create function pg_temp.recovery_plan() returns text language sql as $$
  select atum.company_ai_identity_recovery_plan('op:u1', gen_random_uuid(), pg_temp.g('d0.company'), pg_temp.g('d0.agent'),
    pg_temp.g('u1.executor'), 'u1 cutover abort')->>'state' $$;
create function pg_temp.after_abort() returns text language sql as $$
  select c.state || '|' || coalesce(c.partition_room, 'none') || '|' || x.state || '|' || x.session_id || '|' || e.state || '|' || e.trust
      || '|' || a.state || '|' || (select count(*) from atum_private.company_ai_channel_memberships m where m.agent = c.agent and m.desired)
      || '|' || (select row(runtime, state, desired)::text from atum_private.agent_runtime r where r.agent = c.agent)
      || '|' || pg_temp.recovery_plan()
    from atum_private.company_runtime_cutovers c join atum.matrix_executors x on x.id = c.executor
    join atum_private.cloud_enrollments e on e.executor = x.id join atum_private.company_ai_agents a on a.agent = c.agent
    where c.agent = pg_temp.g('d0.agent') $$;
select is(pg_temp.probe($$select pg_temp.cut('abort', '{"sessionId":"U1LEGACYSESSION","revokeReadbackVerified":true}')$$, $$select pg_temp.after_abort()$$),
  'aborted_recovery_needed|none|revoked|U1LEGACYSESSION|revoked|recovery_needed|attention|2|(controller,active,running)|eligible',
  'abort from session_revoking finishes the revocation, rearms recovery, and the existing recovery plan answers eligible');
select is(pg_temp.cut('legacy_revoked', '{"sessionId":"U1LEGACYSESSION","revokeReadbackVerified":true}')->>'state', 'session_revoked',
  'step 5c acknowledges the revocation');
select is((select x.state || '|' || x.session_id || '|' || coalesce(x.expires_at::text, 'none') || '|' || op.state
    from atum.matrix_executors x join atum_private.company_runtime_cutovers c on c.executor = x.id
    join atum_private.company_ai_session_operations op on op.operation = c.legacy_operation where x.id = pg_temp.g('u1.executor')),
  'revoked|U1LEGACYSESSION|none|revoked', 'step 5c writes exactly the ordinary session_revoked, keeping the session id');
select is(pg_temp.cut('legacy_revoked', '{}')->>'state', 'session_revoked', 'step 5c is idempotent');
select is(pg_temp.probe($$select pg_temp.cut('abort')$$, $$select pg_temp.after_abort()$$),
  'aborted_recovery_needed|none|revoked|U1LEGACYSESSION|revoked|recovery_needed|attention|2|(controller,active,running)|eligible',
  'abort from session_revoked rearms recovery, and the recovery plan answers eligible');
select is(pg_temp.probe($$delete from atum_private.company_ai_custody where executor = pg_temp.g('u1.executor'); select pg_temp.cut('abort')$$,
    $$select state || '|' || blocked_reason from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.agent')$$),
  'aborted_recovery_blocked|custody_missing', 'abort never reports a recoverable state it did not establish');
select is(pg_temp.probe($$select pg_temp.cut('abort')$$, $$select pg_temp.cut('plan')->>'state'$$),
  'ERR:cutover_state_invalid', 'a re-plan after an abort is refused until the blockers are cleared by recovery');
select is(pg_temp.probe($$update atum_private.agent_runtime set moving_deadline = clock_timestamp() - interval '1 second' where agent = pg_temp.g('d0.agent')$$,
    $$select (pg_temp.cut('reissue')->>'state') || '|' || (select state from atum_private.agent_runtime where agent = pg_temp.g('d0.agent'))$$),
  'session_revoked|moving', 'reissue after the revocation keeps the recorded revocation');

-- Step 6: finish with real evidence; legacy rows retained in place.
create function pg_temp.fence(p_digest text default null) returns jsonb language sql as $$
  select jsonb_build_object('drained', true, 'stopped', true, 'credentialsRevoked', true, 'storageFenced', true,
    'evidenceId', 'u1-evidence', 'freshHomeVerified', true, 'legacyHomeFencedVerified', true,
    'oldMasSessionRevokeReadbackVerified', true, 'retainedDigest', coalesce(p_digest,
      (select retained_digest from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.agent')))) $$;
select is(pg_temp.err($$select pg_temp.cut('finish', pg_temp.fence() - 'legacyHomeFencedVerified')$$), 'cutover_evidence_required',
  'finish refuses without the fenced-home evidence');
select is(pg_temp.err($$select pg_temp.cut('finish', pg_temp.fence() - 'oldMasSessionRevokeReadbackVerified')$$), 'cutover_evidence_required',
  'finish refuses without the revocation read-back');
select is(pg_temp.err($$select pg_temp.cut('finish', pg_temp.fence(repeat('0', 64)))$$), 'cutover_evidence_required',
  'finish refuses a retained digest that is not the recorded one');
select is(pg_temp.probe($$update atum_private.company_s2_policy set retention='undecided'$$,
  $$select pg_temp.cut('finish', pg_temp.fence())::text$$), 'ERR:cutover_evidence_required',
  'finish refuses a withdrawn retention decision');
select is(pg_temp.probe($$update atum_private.agent_home_placements set placement_revision=placement_revision+1
    where agent_principal=pg_temp.g('d0.agent')$$, $$select pg_temp.cut('finish', pg_temp.fence())::text$$),
  'ERR:cutover_evidence_required', 'finish detects a retained row changed since quiescence');
select is(pg_temp.err($$select pg_temp.cut('finish',pg_temp.fence() || '{"freshHomeVerified":"true"}')$$),
  'cutover_evidence_required', 'a text assertion is not a boolean fence receipt');
select is(pg_temp.err($$select pg_temp.cut('finish', pg_temp.fence() - 'storageFenced')$$), 'runtime_not_fenced',
  'finish keeps the native fence');
select is(pg_temp.cut('finish', pg_temp.fence())->>'state', 'serving', 'finish is the point of no return');
select is((select row(runtime, state, desired)::text || '|' || (manifest->>'placementMode') || '|' || (manifest->>'exported')
  from atum_private.agent_runtime where agent = pg_temp.g('d0.agent')), '(hermes,active,running)|retained|false',
  'the runtime row is hermes; the manifest says retained in place, nothing exported');
select is(atum_private.company_cutover_retained(pg_temp.g('d0.agent'))->>'digest',
  (select retained_digest from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.agent')),
  'no retained legacy row was moved, copied or deleted');
select is(pg_temp.err($$select pg_temp.cut('abort')$$), 'cutover_serving', 'there is no abort after finish');
select is(pg_temp.err($$select pg_temp.cut('plan')$$), 'cutover_state_invalid', 'a serving cutover cannot be re-planned');
select is(pg_temp.err(format($$select atum.company_runtime_cutover_plan(%L, %L)$$, gen_random_uuid(), pg_temp.g('d0.agent'))),
  'matrix_denied', 'a cutover function refuses a foreign company');

-- ── Acceptance 6: binding, projection, sessions, key scope ───────────────────────────────────────────────────
select ok(atum.company_s2_reconcile_eligible(pg_temp.g('d0.controller'), pg_temp.g('d0.company'))
  and not atum.company_s2_reconcile_eligible(gen_random_uuid(), pg_temp.g('d0.company'))
  and not atum.company_s2_reconcile_eligible(pg_temp.g('d0.controller'), gen_random_uuid()),
  'the reconcile gate admits exactly the cohort company on its own controller');
select is(atum.company_s2_reconcile_companies(pg_temp.g('d0.controller'))->'companies',
  jsonb_build_array(jsonb_build_object('companyId', pg_temp.g('d0.company'))), 'the new caller class is handed the cohort company only');
create function pg_temp.issue(p_token text, p_agent text) returns void language sql as $$
  insert into atum_private.agent_runtime_credentials(digest, agent, generation, computer, incarnation, audience, expires_at)
    select pg_temp.dig(p_token), r.agent, r.generation, r.computer, r.incarnation, 'owner', clock_timestamp() + interval '30 minutes'
    from atum_private.agent_runtime r where r.agent = pg_temp.g(p_agent) $$;
select pg_temp.issue('d0-company-runtime', 'd0.agent');
select is((select array_agg(k order by k) from jsonb_object_keys(atum.company_host_binding('d0-company-runtime')) k),
  (select array_agg(k order by k) from jsonb_object_keys(current_setting('d0.binding')::jsonb) k),
  'the cohort binding returns exactly the predecessor keys');
select is(atum.company_host_binding('d0-company-runtime') - 'generation', current_setting('d0.binding')::jsonb - 'generation',
  'the cohort binding carries the same authority facts as the predecessor did for this agent');
select is((select state || '|' || trust from atum_private.cloud_enrollments where executor = pg_temp.g('u1.executor')),
  'revoked|recovery_needed', 'trust is the cutover record: the legacy enrollment stays revoked and the binding still lives');
select is(atum_private.company_runtime_scope(pg_temp.g('d0.agent'))->>'payer', current_setting('d0.company'),
  'snapshot eligibility takes the same predicate: the company is the payer');
create function pg_temp.binding_after(p_setup text, p_token text default 'd0-company-runtime') returns text language sql as $$
  select pg_temp.probe(p_setup, format($q$select atum.company_host_binding(%L)->>'agent'$q$, p_token)) $$;
select is(pg_temp.binding_after($$update atum_private.agent_runtime set desired = 'stopped' where agent = pg_temp.g('d0.agent')$$),
  'ERR:matrix_denied', 'binding refused when stopped');
select is(pg_temp.binding_after($$update atum_private.company_ai_agents set enabled = false where agent = pg_temp.g('d0.agent')$$),
  'ERR:matrix_denied', 'binding refused when paused');
select is(pg_temp.binding_after($$update atum_private.company_s2_policy set shared = false where company = pg_temp.g('d0.company')$$),
  'ERR:matrix_denied', 'binding refused when the cohort switch is off');
select is(pg_temp.binding_after($$update atum_private.company_ai_agents set state = 'attention' where agent = pg_temp.g('d0.agent')$$),
  'ERR:matrix_denied', 'binding refused in attention');
select is(pg_temp.binding_after($$update atum_private.company_memberships set state = 'removed' where member = pg_temp.g('d0.owner')
    and company = pg_temp.g('d0.company')$$), 'ERR:matrix_denied', 'binding refused when the owner membership is gone');
select is(pg_temp.binding_after(''), current_setting('d0.agent'), 'the binding is live again once each change is undone');

select set_config('u1.account', atum.agent_runtime_host_account(r.computer, r.incarnation, current_setting('u1.host_digest'),
    r.owner, r.agent, r.generation)::text, false)
  from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent');
select is(current_setting('u1.account')::jsonb->>'companyRole', 'company-cos', 'projection: the shared agent is company-cos');
select is(current_setting('u1.account')::jsonb->>'model', 'nguyet-thuc', 'projection: the model is the priced alias, never the provider id');
select is(current_setting('u1.account')::jsonb->>'ownerRoom', pg_temp.room(), 'projection: the room is the partition room');
select is(current_setting('u1.account')::jsonb->'contextEpoch', '0'::jsonb, 'projection: the context epoch');
select ok(not (current_setting('u1.account')::jsonb ?| array['persona', 'definitionRevision', 'identityRevision', 'audienceUserId']),
  'projection: no persona, definition revision, identity revision or audience user for the shared agent');
select is((select array_agg(k order by k) from jsonb_object_keys(current_setting('u1.account')::jsonb->'companyDefinition') k),
  array['companyName', 'displayName', 'instructions', 'revision'], 'projection: the company definition keys');
select is(current_setting('u1.account')::jsonb->'homeIdentity', jsonb_build_object('company', pg_temp.g('d0.company'),
    'agent', pg_temp.g('d0.agent'), 'role', 'company-cos', 'audienceKind', 'company', 'audienceId', pg_temp.g('d0.company'), 'room', pg_temp.room()),
  'projection: the home identity');
select is(pg_temp.probe($$update atum_private.agent_runtime set desired = 'stopped' where agent = pg_temp.g('d0.agent')$$,
    $$select atum.agent_runtime_host_account(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation)::text
      from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent')$$), 'ERR:matrix_denied', 'projection refused when stopped');
select is(pg_temp.err($$select atum.agent_runtime_host_account(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation + 1)
    from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent')$$), 'runtime_binding_invalid', 'projection refused for another generation');

select is(atum.agent_runtime_matrix_session('d0-company-runtime') - 'generation' - 'computer' - 'incarnation',
  jsonb_build_object('companyRole', 'company-cos', 'owner', pg_temp.g('d0.company'), 'agent', pg_temp.g('d0.agent'), 'masUser', 'D0COS',
    'deviceId', 'ATUM_HERMES_' || replace(current_setting('d0.agent'), '-', '')), 'Matrix session: every value derived from the live binding');
select unalike(atum.agent_runtime_matrix_session('d0-company-runtime')->>'deviceId', '%-%', 'the device id is hyphen-free');
select is(pg_temp.probe($$update atum_private.company_ai_agents set enabled = false where agent = pg_temp.g('d0.agent')$$,
  $$select atum.agent_runtime_matrix_session('d0-company-runtime')::text$$), 'ERR:matrix_denied', 'Matrix session refused when paused');
select is(pg_temp.probe($$update atum_private.agent_runtime set desired = 'stopped' where agent = pg_temp.g('d0.agent')$$,
  $$select atum.agent_runtime_matrix_session('d0-company-runtime')::text$$), 'ERR:runtime_stale', 'Matrix session refused when stopped');
select is(pg_temp.probe($$update atum_private.company_s2_policy set shared = false where company = pg_temp.g('d0.company')$$,
  $$select atum.agent_runtime_matrix_session('d0-company-runtime')::text$$), 'ERR:matrix_denied', 'Matrix session refused when switched off');
-- The session ledger: rotation is revoke-then-create and never leaves two live sessions.
select set_config('u1.s1', atum.company_s2_session_begin('d0-company-runtime')::text, false);
select is(current_setting('u1.s1')::jsonb->'revoke', '[]'::jsonb, 'first issue: nothing to revoke');
select is(current_setting('u1.s1')::jsonb#>>'{session,deviceId}', 'ATUM_HERMES_' || replace(current_setting('d0.agent'), '-', ''), 'the issue carries the projection');
select is(atum.company_s2_session_record('d0-company-runtime', (current_setting('u1.s1')::jsonb->>'operation')::uuid, 'U1SESSION1',
  clock_timestamp() + interval '1 hour')->'recorded', 'true'::jsonb, 'the created session is recorded');
select is(atum.company_s2_session_record('d0-company-runtime', (current_setting('u1.s1')::jsonb->>'operation')::uuid, 'U1SESSION1',
  clock_timestamp() + interval '1 hour')->'recorded', 'true'::jsonb, 'a lost record response is replayed');
select set_config('u1.s2', atum.company_s2_session_begin('d0-company-runtime')::text, false);
select is(current_setting('u1.s2')::jsonb->'revoke', '["U1SESSION1"]'::jsonb, 'rotation names the session to revoke first');
select is(pg_temp.err(format($$select atum.company_s2_session_record('d0-company-runtime', %L, 'U1SESSION2', null)$$,
  current_setting('u1.s2')::jsonb->>'operation')), 'matrix_denied', 'a new session cannot be recorded while the old one is not revoked');
select is(pg_temp.err(format($$select atum.company_s2_session_revoked(%L, 'UNKNOWN')$$, pg_temp.g('d0.agent'))), 'matrix_denied',
  'an unknown session cannot be acknowledged');
select is(atum.company_s2_session_revoked(pg_temp.g('d0.agent'), 'U1SESSION1')->'revoked', 'true'::jsonb, 'the revocation is acknowledged after its read-back');
select is(atum.company_s2_session_record('d0-company-runtime', (current_setting('u1.s2')::jsonb->>'operation')::uuid, 'U1SESSION2',
  clock_timestamp() + interval '1 hour')->'recorded', 'true'::jsonb, 'the rotated session is recorded');
select is((select string_agg(state || ':' || mas_session_id, ',' order by created_at) from atum_private.company_s2_matrix_sessions
  where agent = pg_temp.g('d0.agent')), 'revoked:U1SESSION1,live:U1SESSION2', 'rotation leaves one live session; every created session is in the ledger');
select is(jsonb_array_length(atum.company_s2_sessions(pg_temp.g('d0.agent'))->'open'), 1, 'the read-back lists the one open session');
select is(pg_temp.probe(format($$select atum.company_s2_sessions_revoke_begin(%L); select atum.company_s2_session_revoked(%L, 'U1SESSION2')$$,
    pg_temp.g('d0.agent'), pg_temp.g('d0.agent')),
  format($$select (atum.company_s2_sessions(%L)->'open')::text || '|' || (atum.company_s2_sessions(%L)->>'revoked')$$, pg_temp.g('d0.agent'), pg_temp.g('d0.agent'))),
  '[]|2', 'withdrawal: revoke reads back empty');
-- No personal money, no provider key.
select is(atum.host_key_release(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation, 'chat', null),
    '{"scope": "company_turn"}'::jsonb, 'key scope: a cohort binding answers company_turn on an unprofiled host')
  from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent');
select is(pg_temp.probe($$update atum_private.agent_runtime_hosts set payment_authority_profile = 'atum.payment-authority/1'
      where computer = pg_temp.g('u1.computer')$$,
    $$select atum.host_key_release(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation, 'chat', null)->>'scope'
      from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.agent')$$), 'company_turn',
  'key scope: a cohort binding answers company_turn on a profiled host');
select ok(not atum.company_bot_key_ready(pg_temp.g('d0.company'), pg_temp.g('d0.agent')), 'no provider key is ever ready for a cut-over agent');

-- ── Acceptance 7: runtime health and the display state ───────────────────────────────────────────────────────
create function pg_temp.state() returns text language sql as $$
  select atum_private.company_ai_current_state(a) from atum_private.company_ai_agents a where a.agent = pg_temp.g('d0.agent') $$;
create function pg_temp.report(p_joined jsonb default null, p_invites jsonb default '[]', p_healthy boolean default true,
  p_started timestamptz default null) returns jsonb language sql as $$
  select atum.company_s2_health_report('d0-company-runtime', jsonb_build_object('schemaVersion', 1, 'healthy', p_healthy,
    'pluginRevision', 'u1-plugin', 'imageLabel', true, 'joinedRooms', coalesce(p_joined, jsonb_build_array(pg_temp.room())),
    'pendingInvites', p_invites, 'containerStartedAt', coalesce(p_started, clock_timestamp() - interval '1 minute'))) $$;
select is(pg_temp.state(), 'preparing', 'state: serving with no health report is preparing');
select is(pg_temp.report(), '{"schemaVersion": 1, "recorded": true, "restartPending": false, "outsidePartition": false}'::jsonb, 'a health report is recorded');
select is(pg_temp.state(), 'preparing', 'state: a report from a plugin revision that is not the released one is preparing');
insert into atum_private.company_s2_release(plugin_revision) values ('u1-plugin');
select is(pg_temp.state(), 'ready', 'state: healthy, released plugin, exactly the partition room, fresh report: ready');
select is(pg_temp.probe($$update atum_private.company_s2_health set reported_at = clock_timestamp() - interval '181 seconds'$$, $$select pg_temp.state()$$),
  'preparing', 'state: a stale report is preparing');
select is(pg_temp.probe($$update atum_private.company_s2_health set generation = generation + 1$$, $$select pg_temp.state()$$),
  'preparing', 'state: a report for another generation is preparing');
select is(pg_temp.probe($$update atum_private.company_s2_release set plugin_revision = 'u1-next'$$, $$select pg_temp.state()$$),
  'preparing', 'state: a stale plugin revision is preparing');
select is(pg_temp.probe($$update atum_private.company_s2_health set joined_rooms = joined_rooms || '!extra:company-host.invalid'::text$$, $$select pg_temp.state()$$),
  'attention', 'state: an extra joined room is attention');
select is(pg_temp.probe($$update atum_private.company_s2_health set pending_invites = array['!invite:company-host.invalid']$$, $$select pg_temp.state()$$),
  'attention', 'state: a pending invite outside the partition is attention');
select is(pg_temp.probe($$update atum_private.company_s2_health set healthy = false$$, $$select pg_temp.state()$$), 'attention', 'state: unhealthy is attention');
select is(pg_temp.probe($$update atum_private.company_s2_health set joined_rooms = '{}'$$, $$select pg_temp.state()$$), 'preparing', 'state: not yet joined is preparing');
select is(pg_temp.probe($$update atum_private.company_ai_agents set enabled = false where agent = pg_temp.g('d0.agent')$$, $$select pg_temp.state()$$),
  'paused', 'state: disabled is paused');
select is(pg_temp.probe($$update atum_private.company_s2_policy set shared = false where company = pg_temp.g('d0.company')$$, $$select pg_temp.state()$$),
  'preparing', 'state: switched off is not ready');
select is(pg_temp.err($$select atum.company_s2_health_report('d0-company-runtime', '{"schemaVersion":1,"healthy":true}')$$), 'matrix_invalid',
  'a health report with missing keys is refused');
select is(pg_temp.err($$select pg_temp.report('["not-a-room"]')$$), 'matrix_invalid', 'a health report with a malformed room is refused');
select is(pg_temp.err($$select atum.company_s2_health_report('not-a-credential', '{}')$$), 'matrix_denied', 'a health report needs the live host credential');

-- ── Acceptance 2: actor and reader matrix for reserve (shared agent) ─────────────────────────────────────────
create function pg_temp.reserve_after(p_setup text, p_member text default 'd0.owner', p_readers boolean default true) returns text
language sql as $$
  select pg_temp.probe(p_setup, format($q$select pg_temp.turn('$matrix', 'reserve', 'cap-matrix', '{}', pg_temp.g(%L), %L)::text$q$, p_member, p_readers)) $$;
select is(pg_temp.reserve_after('', 'd0.owner'), '{"state": "reserved", "thread": "$u1root"}', 'reserve: the active owner is admitted');
select is(pg_temp.reserve_after(setup), 'ERR:matrix_denied', 'reserve requires current host proof: ' || cause)
  from (values ('missing', 'delete from atum_private.company_s2_health'),
    ('stale', $$update atum_private.company_s2_health set reported_at = clock_timestamp() - interval '181 seconds'$$),
    ('old generation', 'update atum_private.company_s2_health set generation = generation + 1'),
    ('unreleased plugin', $$update atum_private.company_s2_release set plugin_revision = 'next'$$),
    ('missing image label', 'update atum_private.company_s2_health set image_label = false'),
    ('not joined', $$update atum_private.company_s2_health set joined_rooms = '{}'$$),
    ('outside invite', $$update atum_private.company_s2_health set pending_invites = array['!extra:x.invalid']$$)
  ) cases(cause, setup);
select is(pg_temp.reserve_after('', 'd0.member'), '{"state": "reserved", "thread": "$u1root"}', 'reserve: an active member is admitted');
select is(pg_temp.reserve_after($$update atum_private.company_memberships set state = 'removed' where member = pg_temp.g('d0.member')$$, 'd0.member'),
  'ERR:matrix_denied', 'reserve: a removed member is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', %L, '$matrix', %L, 'reserve', %L)$$, pg_temp.room(),
  pg_temp.csrc(pg_temp.g('d0.member')) || jsonb_build_object('admissionGeneration', 7),
  jsonb_build_object('capabilityDigest', pg_temp.dig('cap-matrix')))), 'matrix_denied', 'reserve: a stale admission generation is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', %L, '$matrix', %L, 'reserve', %L)$$, pg_temp.room(),
  pg_temp.csrc(pg_temp.g('d0.member')) || jsonb_build_object('channelGeneration', 7),
  jsonb_build_object('capabilityDigest', pg_temp.dig('cap-matrix')))), 'matrix_denied', 'reserve: a stale channel generation is refused');
select is(pg_temp.probe($$update atum_private.company_channel_admissions set membership_epoch = membership_epoch + 1
    where member = pg_temp.g('d0.member') and channel = pg_temp.g('d0.channel')$$,
  $$select pg_temp.turn('$matrix', 'reserve', 'cap-matrix', '{}', pg_temp.g('d0.member'))::text$$), 'ERR:matrix_denied',
  'reserve: an admission from another membership epoch is refused');
select is(pg_temp.reserve_after($$update atum_private.company_channel_admissions set state = 'revoking', revoke_reason = 'removed'
    where member = pg_temp.g('d0.member') and channel = pg_temp.g('d0.channel')$$, 'd0.member'),
  'ERR:matrix_denied', 'reserve: a member without a channel admission is refused');
select is(pg_temp.reserve_after($$update atum_private.company_memberships set state = 'revoking' where member = pg_temp.g('d0.member')$$, 'd0.owner'),
  'ERR:matrix_denied', 'reserve: default room with a removal in flight, asked by a different active member, is refused');
select is(pg_temp.reserve_after('', 'd0.agent'), 'ERR:matrix_denied', 'reserve: the agent as sender is refused');
select is(pg_temp.reserve_after('', 'd0.company'), 'ERR:matrix_denied', 'reserve: the organization as sender is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', %L, '$matrix', %L, 'reserve', %L)$$, pg_temp.room(),
  pg_temp.csrc(pg_temp.g('d0.owner')) || jsonb_build_object('memberPrincipal', gen_random_uuid()),
  jsonb_build_object('capabilityDigest', pg_temp.dig('cap-matrix')))), 'matrix_denied', 'reserve: a principal of another company is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', '!d0pair:company-host.invalid', '$matrix', %L, 'reserve', %L)$$,
  pg_temp.csrc(pg_temp.g('d0.owner')), jsonb_build_object('capabilityDigest', pg_temp.dig('cap-matrix')))), 'matrix_denied',
  'reserve: the right member in the wrong room is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', %L, '$matrix', %L, 'reserve', %L)$$,
  (select room from atum_private.company_channel_rooms where channel = pg_temp.g('u1.random')),
  pg_temp.csrc(pg_temp.g('d0.owner')) || jsonb_build_object('channelId', pg_temp.g('u1.random'), 'admissionGeneration', 2),
  jsonb_build_object('capabilityDigest', pg_temp.dig('cap-matrix')))), 'matrix_denied', 'reserve: a non-default public channel is refused');
select is(pg_temp.reserve_after($$update atum_private.company_channels set visibility = 'private' where id = pg_temp.g('d0.channel')$$),
  'ERR:matrix_denied', 'reserve: a private channel is refused');
select is(pg_temp.reserve_after($$update atum_private.company_channels set state = 'archived', archived_at = clock_timestamp() where id = pg_temp.g('d0.channel')$$),
  'ERR:matrix_denied', 'reserve: a tombstoned (archived) room is refused');
select is(pg_temp.reserve_after($$update atum_private.company_channel_manager set assignment_epoch = assignment_epoch + 1 where singleton$$),
  'ERR:matrix_denied', 'reserve: a room not reconciled at the current manager epoch is refused');
select is(pg_temp.reserve_after($$update atum_private.company_channel_manager set assignment_state = 'released' where singleton$$),
  'ERR:matrix_denied', 'reserve: a released (obsolete) manager assignment is refused');
select is(pg_temp.reserve_after('', 'd0.owner', false), 'ERR:matrix_denied',
  'reserve: a failed live reader proof (extra joined user, outsider invite, manager absent or only invited) is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', %L, '$matrix', %L, 'reserve', %L)$$, pg_temp.room(),
  pg_temp.csrc(pg_temp.g('d0.owner'), true, 181), jsonb_build_object('capabilityDigest', pg_temp.dig('cap-matrix')))), 'matrix_denied',
  'reserve: an event older than 180 seconds is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', %L, '$matrix', %L, 'reserve', %L)$$, pg_temp.room(),
  pg_temp.csrc(pg_temp.g('d0.owner'), true, -30), jsonb_build_object('capabilityDigest', pg_temp.dig('cap-matrix')))), 'matrix_denied',
  'reserve: an event from the future is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-company-runtime', %L, '$matrix', %L, 'reserve', %L)$$, pg_temp.room(),
  pg_temp.csrc(pg_temp.g('d0.owner')) || '{"extra":1}', jsonb_build_object('capabilityDigest', pg_temp.dig('cap-matrix')))), 'matrix_denied',
  'reserve: a proof with an unknown key is refused');
select is(pg_temp.probe($$select pg_temp.report(jsonb_build_array(pg_temp.room(), '!extra:company-host.invalid'))$$,
    $$select pg_temp.turn('$matrix', 'reserve', 'cap-matrix')::text$$), 'ERR:matrix_denied',
  'reserve: the identity joined to a room outside its partition is refused');
select is((select count(*)::int from atum_private.company_turns), 0, 'no refused reserve of the matrix left a row: nothing is published into an unproved room');
-- The authorized reader set SQL names for Shell's live comparison (manager rows, R3-3).
select is(atum.company_turn_readers('d0-company-runtime', pg_temp.room()) - 'room' - 'channelId', jsonb_build_object('schemaVersion', 1,
    'audience', 'company', 'agentUserId', '@d0cos:company-host.invalid', 'historyVisibility', 'shared',
    'managerUserId', '@d0manager:company-host.invalid',
    'memberUserIds', '["@d0member:company-host.invalid", "@d0owner:company-host.invalid"]'::jsonb, 'serviceUserIds', '[]'::jsonb),
  'readers: the active manager is required, the members are the expected members, no other user is authorized');
select is(pg_temp.probe($$update atum_private.company_channel_manager set assignment_state = 'released' where singleton$$,
  $$select atum.company_turn_readers('d0-company-runtime', pg_temp.room())::text$$), 'ERR:matrix_denied', 'readers: an obsolete manager is never named');
select is(pg_temp.probe($$update atum_private.company_memberships set state = 'removed' where member = pg_temp.g('d0.member')$$,
  $$select atum.company_turn_readers('d0-company-runtime', pg_temp.room())::text$$), 'ERR:matrix_denied',
  'readers: no reader set is named while the room is not reconciled to its expected members');
select is(pg_temp.err($$select atum.company_turn_readers('d0-company-runtime', '!d0pair:company-host.invalid')$$), 'matrix_denied',
  'readers: only the partition room');

-- ── Acceptance 3 and 4: receipts, publication and money, on the main line ────────────────────────────────────
create function pg_temp.wallet() returns jsonb language sql as $$
  select atum.company_wallet(pg_temp.g('d0.owner'), pg_temp.g('d0.company'))->'balances' $$;
create function pg_temp.shape(p_event text) returns text language sql as $$
  select concat_ws('|', coalesce(t.state, 'none'), t.disposition, coalesce(t.notice_kind, '-'), coalesce(t.close_reason, '-'),
    coalesce(t.cancel_reason, '-')) from pg_temp.trow(p_event) t $$;
create function pg_temp.mreserve(p_cap text, p_key text, p_ceiling bigint, p_alias text default 'nguyet-thuc') returns jsonb
language sql as $$ select atum.company_turn_model_reserve(pg_temp.dig(p_cap), p_key, p_alias, p_ceiling) $$;
create function pg_temp.mcharge(p_event text, p_key text, p_amount bigint) returns jsonb language sql as $$
  select atum.company_turn_model_charge((pg_temp.trow(p_event)).id, p_key, p_amount) $$;
create function pg_temp.notice(p_kind text, p_language text default 'en') returns text language sql as $$
  select payload_digest from atum_private.company_turn_notice_lines where notice_kind = p_kind and language = p_language $$;
select set_config('u1.available', (pg_temp.wallet()->>'available'), false);

-- Turn 1 (owner).
select is(pg_temp.turn('$e1', 'reserve', 'cap1'), '{"state": "reserved", "thread": "$u1root"}'::jsonb, 'T1 reserve: reserved, with the thread root');
select is(pg_temp.shape('$e1'), 'open|pending|-|-|-', 'T1: an admitted row is open and pending');
select is((pg_temp.wallet()->>'held')::bigint, 1000::bigint, 'T1: the company wallet holds one turn ceiling');
select is((select scope_kind || '|' || ceiling || '|' || requester from atum_private.company_funding_reservations
  where id = (pg_temp.trow('$e1')).funding_reservation), 'native_turn|1000|' || current_setting('d0.owner'), 'T1: a native_turn funding reservation for the requester');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a'))), '{"state": "closed"}'::jsonb,
  'reserve alone authorizes no chunk');
select is(pg_temp.turn('$e1', 'reserve', 'cap1'), '{"state": "reserved", "thread": "$u1root"}'::jsonb, 'a lost reserve response: the same receipt');
select is((select count(*)::int from atum_private.company_turns), 1, 'the retried reserve made no second row');
select is((pg_temp.wallet()->>'held')::bigint, 1000::bigint, 'the retried reserve made no second hold');
select is(pg_temp.turn('$e1', 'reserve', 'cap-other'), '{"state": "duplicate"}'::jsonb, 'the same event under another capability is a duplicate');
select is(pg_temp.err($$select pg_temp.turn('$e1b', 'reserve', 'cap1')$$), 'matrix_denied', 'a capability digest is never reused for another event');
select is(pg_temp.turn('$e2', 'reserve', 'cap2', '{}', pg_temp.g('d0.member')), '{"state": "busy", "noticeKind": "busy"}'::jsonb,
  'one open turn per agent: the next event is busy');
select is(pg_temp.shape('$e2'), 'none|notice|busy|-|-', 'a refused row authorizes one notice and holds no money');
select ok((select not admitted and hold is null and funding_reservation is null and ceiling is null from pg_temp.trow('$e2')),
  'a refused row has no hold, reservation or ceiling');
select is(pg_temp.turn('$e2', 'check', 'cap2', pg_temp.chunk('notice', 0, 2, pg_temp.notice('busy')), pg_temp.g('d0.member')),
  '{"state": "closed"}'::jsonb, 'a notice has exactly one line');
select is(pg_temp.turn('$e2', 'check', 'cap2', pg_temp.chunk('notice', 0, 1, pg_temp.dig('model text')), pg_temp.g('d0.member')),
  '{"state": "closed"}'::jsonb, 'a notice digest outside the frozen table is refused');
select is(pg_temp.turn('$e2', 'check', 'cap2', pg_temp.chunk('notice', 0, 1, pg_temp.notice('interrupted')), pg_temp.g('d0.member')),
  '{"state": "closed"}'::jsonb, 'a locked line of another kind is refused');
select is(pg_temp.turn('$e2', 'check', 'cap2', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a')), pg_temp.g('d0.member')),
  '{"state": "closed"}'::jsonb, 'a refused row never authorizes a reply');
select is(pg_temp.turn('$e2', 'check', 'cap2', pg_temp.chunk('notice', 0, 1, pg_temp.notice('busy', 'vi')), pg_temp.g('d0.member')),
  '{"state": "checked", "thread": "$u1root"}'::jsonb, 'the locked busy line is allowed, in either language');
select is(pg_temp.turn('$e2', 'check', 'cap2', pg_temp.chunk('notice', 0, 1, pg_temp.notice('busy', 'en')), pg_temp.g('d0.member')),
  '{"state": "closed"}'::jsonb, 'the notice cannot then be swapped for its other language');
select is(pg_temp.turn('$e2', 'settle', 'cap2', '{"answered": true}', pg_temp.g('d0.member')),
  '{"state": "settled", "publication": "notice", "noticeKind": "busy"}'::jsonb, 'settle on a refused row reports its notice and changes nothing');
select is(pg_temp.turn('$e1', 'settle', 'cap-foreign', '{"answered": true}'), '{"state": "closed"}'::jsonb, 'settle with a foreign digest answers closed');
select is(pg_temp.turn('$e1', 'check', 'cap-foreign', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a'))), '{"state": "closed"}'::jsonb,
  'check with a foreign digest answers closed');
select is(pg_temp.shape('$e1'), 'open|pending|-|-|-', 'a foreign caller changed nothing');
select is(pg_temp.probe('', $$select atum.company_turn('d0-company-runtime',pg_temp.room(),'$e1',null,'settle',
  jsonb_build_object('capabilityDigest',pg_temp.dig('cap1'),'answered',true))->>'publication'$$),
  'reply', 'the execution can settle without another Synapse read');
select is(pg_temp.err($$select pg_temp.turn('$unknown', 'settle', 'cap1', '{"answered": true}')$$), 'matrix_denied', 'settle for an unknown event is refused');
-- Owner-turn current check for the channel task tool.
select ok(atum_private.company_s2_owner_turn_current(atum.company_host_binding('d0-company-runtime'),
  jsonb_build_object('room', pg_temp.room(), 'event', '$e1'),
  jsonb_build_object('capabilityDigest', pg_temp.dig('cap1'), 'memberPrincipal', pg_temp.g('d0.owner'))), 'owner-turn: the open turn of this execution is current');
select ok(not atum_private.company_s2_owner_turn_current(atum.company_host_binding('d0-company-runtime'),
  jsonb_build_object('room', pg_temp.room(), 'event', '$e1'),
  jsonb_build_object('capabilityDigest', pg_temp.dig('cap-foreign'), 'memberPrincipal', pg_temp.g('d0.owner'))), 'owner-turn: another execution is not');
select ok(not atum_private.company_s2_owner_turn_current(atum.company_host_binding('d0-company-runtime'),
  jsonb_build_object('room', pg_temp.room(), 'event', '$e2'),
  jsonb_build_object('capabilityDigest', pg_temp.dig('cap2'), 'memberPrincipal', pg_temp.g('d0.member'))), 'owner-turn: a refused turn is not');

-- Drive the complete 0525 dispatcher. The turn digest belongs to the authority gate, not the
-- exact verified-event schema used by the existing board receipt and evidence writers.
create function pg_temp.channel_task(p_digest text, p_native boolean default true) returns jsonb language sql as $$
  select atum.company_host_execute('d0-company-runtime',
    jsonb_build_object('profile','atum.company-host/1','binding',atum.company_host_binding('d0-company-runtime'),
      'processCredentialId',repeat('a',64),'operationId','native-turn','effectId','create-task',
      'source',jsonb_build_object('kind','owner_turn','room',t.room,'event',t.event),
      'call',jsonb_build_object('operation','board.evidence','payload',jsonb_build_object(
        'schemaVersion',1,'operation','propose','requestId',t.id,'companyId',t.company,
        'channelId',t.proof->>'channelId','eventId',t.event,'actionDigest',repeat('a',64),
        'cardId',null,'expectedCardRevision',null,'proposal',jsonb_build_object('title','U1 task',
          'status','to_do','owners',jsonb_build_array(ref),'primaryOwner',ref)))),
    (t.proof - 'membershipEpoch') || jsonb_build_object('acceptanceKind','explicit_self',
      'agentPrincipal',t.agent,'at','2026-12-15T10:00:00Z','authorityGeneration',w.generation,
      'companyId',t.company,'eventId',t.event,'factsStreamPosition',1,'observedStreamPosition',1,
      'memberRef',ref,'revisionEventId',null,'scopeDigest',repeat('d',64))
      || case when p_native then jsonb_build_object('nativeCompanyTask',true,'capabilityDigest',p_digest)
        else '{}'::jsonb end)
  from pg_temp.trow('$e1') t join atum_private.company_workspaces w on w.principal=t.company
    cross join lateral atum_private.company_member_ref(t.company,t.member) ref
$$;
select is(pg_temp.err($$select pg_temp.channel_task(null,false)$$), 'matrix_denied', 'an omitted task marker cannot skip the turn gate');
select is(pg_temp.err($$select pg_temp.channel_task(pg_temp.dig('other'))$$), 'matrix_denied', 'a foreign execution cannot write the task');
select is(pg_temp.channel_task(pg_temp.dig('cap1'))->>'state', 'applied', 'the reserving execution can create a channel task');
select is(pg_temp.channel_task(pg_temp.dig('cap1'))->>'state', 'duplicate', 'the same execution recovers the board receipt');

-- Per-call money under the turn.
select is(pg_temp.mreserve('cap1', 'k1', 400), jsonb_build_object('state', 'reserved', 'reservationId', (pg_temp.trow('$e1')).id, 'requestKey', 'k1',
  'payer', pg_temp.g('d0.company'), 'ceilingMicroProtons', 400, 'remainingMicroProtons', 600), 'model reserve: allocated under the turn, the company pays');
select is(pg_temp.mreserve('cap1', 'k1', 400)->'remainingMicroProtons', '600'::jsonb, 'a retried model call allocates nothing more');
select is(pg_temp.mreserve('cap1', 'k1', 401), '{"state": "denied", "reason": "request_conflict"}'::jsonb, 'the same key with another ceiling conflicts');
select is(pg_temp.mreserve('cap1', 'k1', 400, 'other'), '{"state":"denied","reason":"request_conflict"}'::jsonb,
  'an alias change on the same key conflicts without closing the original turn');
select is(pg_temp.mreserve('cap1', 'k2', 700), '{"state": "denied", "reason": "budget_exhausted"}'::jsonb, 'a call over the remaining budget is refused');
select is(pg_temp.mreserve('cap1', 'k2', 600)->'remainingMicroProtons', '0'::jsonb, 'a second continuation takes the last unit');
select is(pg_temp.mreserve('cap1', 'k3', 1), '{"state": "denied", "reason": "budget_exhausted"}'::jsonb,
  'an immediate retry at the last unit is refused: the first allocation is still held');
select is(pg_temp.mreserve('cap-nobody', 'k1', 1), '{"state": "denied", "reason": "turn_unknown"}'::jsonb, 'an unknown capability allocates nothing');
select is(pg_temp.mreserve('cap2', 'k1', 1), '{"state": "denied", "reason": "turn_unknown"}'::jsonb, 'a refused turn has no budget');
select is(pg_temp.err($$select pg_temp.mreserve('cap1', 'k4', 0)$$), 'matrix_invalid:invalid', 'a non-positive ceiling is invalid');
select is(atum.company_turn_model_dispatched((pg_temp.trow('$e1')).id, 'k1')->>'state', 'dispatched', 'the dispatch mark is recorded');
select set_config('u1.dispatched', (select dispatched_at::text from atum_private.company_turn_calls where request_key = 'k1'), false);
select is((select (atum.company_turn_model_dispatched((pg_temp.trow('$e1')).id, 'k1')->>'state') || '|' ||
  (dispatched_at::text = current_setting('u1.dispatched'))::text from atum_private.company_turn_calls where request_key = 'k1'), 'dispatched|true',
  'the dispatch mark is set once and never moved');
select is(atum.company_turn_model_dispatched((pg_temp.trow('$e1')).id, 'nope'),
  '{"state":"denied","reason":"reservation_closed"}'::jsonb, 'a dispatch mark needs an allocated call');
select ok((select charged is null and dispatched_at is not null from atum_private.company_turn_calls where request_key = 'k1'),
  'accepted upstream, response lost: no charge is recorded and the call row stays uncharged');
select is(pg_temp.mcharge('$e1', 'k1', 250), jsonb_build_object('state', 'charged', 'reservationId', (pg_temp.trow('$e1')).id, 'requestKey', 'k1',
  'chargedMicroProtons', 250, 'remainingMicroProtons', 150), 'a charge replaces the ceiling');
select is(pg_temp.mcharge('$e1', 'k1', 250)->>'state', 'charged', 'a replayed charge is the same answer');
select is(pg_temp.err($$select pg_temp.mcharge('$e1', 'k1', 251)$$), 'matrix_conflict:request_conflict', 'a different amount for a charged call conflicts');
select is(pg_temp.err($$select pg_temp.mcharge('$e1', 'k2', 601)$$), 'matrix_invalid:invalid', 'a charge above the call ceiling is invalid');
select is(pg_temp.err($$select pg_temp.mcharge('$e1', 'nope', 1)$$), 'matrix_invalid:invalid', 'a charge needs an allocated call');
select is(pg_temp.mreserve('cap1', 'k3', 150)->'remainingMicroProtons', '0'::jsonb, 'the freed difference is allocatable at once');
select is(pg_temp.mcharge('$e1', 'k3', 0)->'remainingMicroProtons', '150'::jsonb, 'a definitive zero frees the unit at once');
select is(pg_temp.mcharge('$e1', 'k3', 0)->>'state', 'charged', 'the zero replays after a failed record');
select is(atum.company_turn_model_dispatched((pg_temp.trow('$e1')).id, 'k3'),
  '{"state":"denied","reason":"reservation_closed"}'::jsonb, 'a released zero cannot be marked dispatched');
-- One settlement owner (R3-2): the legacy settle refuses a reservation a turn owns, and changes nothing.
create function pg_temp.money_digest(p_event text) returns text language sql as $$
  select md5(pg_temp.wallet()::text || (select to_jsonb(h)::text from ledger.holds h where h.id = t.hold)
    || (select to_jsonb(fr)::text from atum_private.company_funding_reservations fr where fr.id = t.funding_reservation))
  from pg_temp.trow(p_event) t $$;
select set_config('u1.money', pg_temp.money_digest('$e1'), false);
select is(pg_temp.err(format($$select atum.company_funding_settle(%L, 100)$$, (pg_temp.trow('$e1')).funding_reservation)), 'matrix_denied',
  'the legacy settle refuses an open turn''s reservation');
select is(pg_temp.money_digest('$e1'), current_setting('u1.money'), 'wallet, hold and reservation rows are byte-identical after the refusal');
-- The generic stale-hold jobs skip a turn hold older than their interval.
update ledger.holds set created_at = clock_timestamp() - interval '3 days' where id = (pg_temp.trow('$e1')).hold;
select ledger.release_stale_holds(interval '1 hour', 100);
select ledger.settle_stale_usage_hold(interval '1 hour');
select is((select state from ledger.holds where id = (pg_temp.trow('$e1')).hold), 'open', 'both generic stale jobs skip the turn hold');

select is(pg_temp.turn('$e1', 'settle', 'cap1', '{"answered": true}'), '{"state": "settled", "publication": "reply"}'::jsonb, 'T1 settle: the reply may be published');
select is(pg_temp.shape('$e1'), 'closing|reply|-|settled|-', 'T1: spending is closing while one call has no charge');
select ok((select call_deadline > clock_timestamp() + interval '9 minutes' and window_expires_at between clock_timestamp() + interval '110 seconds'
  and clock_timestamp() + interval '120 seconds' from pg_temp.trow('$e1')), 'T1: a ten-minute call deadline and a 120-second reply window');
select is(pg_temp.turn('$e1', 'settle', 'cap1', '{"answered": false}'), '{"state": "settled", "publication": "reply"}'::jsonb,
  'a duplicate settle is the stored outcome, whatever it now says');
select is(pg_temp.err(format($$select atum.company_funding_settle(%L, 100)$$, (pg_temp.trow('$e1')).funding_reservation)), 'matrix_denied',
  'the legacy settle refuses a closing turn''s reservation');
select is(pg_temp.mreserve('cap1', 'k9', 1), '{"state": "denied", "reason": "turn_closed"}'::jsonb, 'no allocation after the close');
select is(atum.company_turn_model_dispatched((pg_temp.trow('$e1')).id, 'k2'),
  '{"state":"denied","reason":"turn_closed"}'::jsonb, 'no new dispatch after the close');
select is(pg_temp.err($$select pg_temp.channel_task(pg_temp.dig('cap1'))$$), 'matrix_denied', 'a closed turn cannot reuse a board receipt');
select is(pg_temp.probe($$select atum.company_turn('d0-company-runtime',pg_temp.room(),'$e1','{"readersProved":false}',
  'check',pg_temp.chunk('reply',0,1,pg_temp.dig('one')) || jsonb_build_object('capabilityDigest',pg_temp.dig('cap1')))$$,
  $$select (pg_temp.trow('$e1')).disposition$$), 'cancelled', 'an unavailable source cancels without a fabricated sender proof');
select is(pg_temp.probe($$select atum.company_turn('d0-company-runtime',pg_temp.room(),'$e1',
  pg_temp.csrc(pg_temp.g('d0.owner')) || '{"channelGeneration":999}', 'check',
  pg_temp.chunk('reply',0,1,pg_temp.dig('one')) || jsonb_build_object('capabilityDigest',pg_temp.dig('cap1')))$$,
  $$select (pg_temp.trow('$e1')).disposition$$), 'cancelled', 'a changed generation in the live proof cancels the reply');
-- The delivery plan (rule 6).
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 1, 3, pg_temp.dig('b'))), '{"state": "closed"}'::jsonb, 'the plan starts at index 0');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 0, 3, pg_temp.dig('a'))), '{"state": "checked", "thread": "$u1root"}'::jsonb, 'chunk 0 of 3 is allowed');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 0, 3, pg_temp.dig('a'))), '{"state": "checked", "thread": "$u1root"}'::jsonb, 'a redelivered chunk with the same payload is allowed');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 0, 3, pg_temp.dig('x'))), '{"state": "closed"}'::jsonb, 'the same index with a different payload digest is refused');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 0, 3, pg_temp.dig('a'))), '{"state": "checked", "thread": "$u1root"}'::jsonb, 'the original digest is still accepted');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 2, 3, pg_temp.dig('c'))), '{"state": "closed"}'::jsonb, 'a skipped index is refused');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 1, 4, pg_temp.dig('b'))), '{"state": "closed"}'::jsonb, 'a changed count is refused');
select is(pg_temp.err($$select pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 3, 3, pg_temp.dig('d')))$$), 'matrix_denied', 'an index beyond the count is refused');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('notice', 0, 1, pg_temp.notice('interrupted'))), '{"state": "closed"}'::jsonb, 'a reply row authorizes no notice');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 1, 3, pg_temp.dig('b'))), '{"state": "checked", "thread": "$u1root"}'::jsonb, 'chunk 1 of 3 is allowed');
select is(pg_temp.shape('$e1'), 'closing|reply|-|settled|-', 'refused checks did not cancel the plan');

-- Turn 3 (member) opens while turn 1 is closing: a delayed call from turn 1 allocates nothing anywhere.
select is(pg_temp.turn('$e3', 'reserve', 'cap3', '{}', pg_temp.g('d0.member')), '{"state": "reserved", "thread": "$u1root"}'::jsonb, 'T3 reserve: a closing turn does not block the next one');
select set_config('u1.holds', (select count(*)::text from ledger.holds where principal = pg_temp.g('d0.company')), false);
select is(pg_temp.mreserve('cap1', 'late', 100), '{"state": "denied", "reason": "turn_closed"}'::jsonb, 'a delayed call from turn 1 is refused');
select is((select count(*)::int from atum_private.company_turn_calls where reservation = (pg_temp.trow('$e3')).id) || '|' ||
  ((select count(*)::text from ledger.holds where principal = pg_temp.g('d0.company')) = current_setting('u1.holds'))::text,
  '0|true', 'zero allocation under turn 3 and zero new hold');
select is(pg_temp.mreserve('cap3', 'b1', 300)->'remainingMicroProtons', '700'::jsonb, 'turn 3''s remaining budget is unchanged by the refused call');
-- A late positive charge inside the window replaces the ceiling, and only then does turn 1 settle.
select is(pg_temp.mcharge('$e1', 'k2', 111)->>'state', 'charged', 'a late positive charge inside the call window is accepted');
select is((select concat_ws('|', state, charged, released, settle_key = 'company-turn-settle:' || id::text, disposition) from pg_temp.trow('$e1')),
  'settled|361|639|t|reply', 'T1 settles at its real usage once every call is charged; publication is untouched');
select is((select h.state || '|' || h.charged || '|' || fr.charged from pg_temp.trow('$e1') t join ledger.holds h on h.id = t.hold
  join atum_private.company_funding_reservations fr on fr.id = t.funding_reservation), 'settled|361|361',
  'the parent hold is settled once, and the daily reader''s charged amount is written');
select is(pg_temp.mcharge('$e1', 'k2', 111), '{"state": "denied", "reason": "reservation_closed"}'::jsonb, 'a charge after settlement is refused');
select set_config('u1.money', pg_temp.money_digest('$e1'), false);
select is(pg_temp.err(format($$select atum.company_funding_settle(%L, 361)$$, (pg_temp.trow('$e1')).funding_reservation)) || '|' ||
  pg_temp.err(format($$select atum.company_funding_settle(%L, 500)$$, (pg_temp.trow('$e1')).funding_reservation)), 'matrix_denied|matrix_denied',
  'after the turn settled, the legacy settle refuses at the charged amount and at another');
select is((atum_private.company_turn_finish((pg_temp.trow('$e1')).id)).state || '|' || (pg_temp.money_digest('$e1') = current_setting('u1.money'))::text,
  'settled|true', 'a duplicate settlement changes nothing');
-- A policy-only change: spending closes, publication is untouched.
update atum_private.company_funding_policy set revision = revision + 1 where company = pg_temp.g('d0.company');
select is(pg_temp.shape('$e3'), 'closing|pending|-|funding_unavailable|-', 'a policy change during a pending turn closes spending only');
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 2, 3, pg_temp.dig('c'))), '{"state": "checked", "thread": "$u1root"}'::jsonb,
  'a policy change after settle: the reply is still published');
select is(pg_temp.mreserve('cap3', 'b2', 1), '{"state": "denied", "reason": "turn_closed"}'::jsonb, 'no allocation after a policy change');
select is(pg_temp.turn('$e3', 'settle', 'cap3', '{"answered": true}', pg_temp.g('d0.member')), '{"state": "settled", "publication": "reply"}'::jsonb,
  'T3: the pending turn still publishes its reply');
select is(pg_temp.turn('$e3', 'check', 'cap3', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a')), pg_temp.g('d0.member')),
  '{"state": "checked", "thread": "$u1root"}'::jsonb, 'T3: its chunk is allowed');
-- With no charge, the call costs its ceiling, marked uncertain, at the call deadline; the turn does not settle before it.
select is((atum.company_turns_sweep()->>'settled') || '|' || pg_temp.shape('$e3'), '0|closing|reply|-|funding_unavailable|-',
  'the sweep does not settle a turn with an uncharged call before the call deadline');
update atum_private.company_turns set expires_at = clock_timestamp() - interval '1 second' where event = '$e3';
select is((atum.company_turns_sweep()->>'closing') || '|' || pg_temp.shape('$e3'), '0|closing|reply|-|funding_unavailable|-',
  'the turn deadline on a reply row changes nothing');
update atum_private.company_turns set call_deadline = clock_timestamp() - interval '1 second' where event = '$e3';
select is(atum.company_turns_sweep()->'settled', '1'::jsonb, 'the sweep settles at the call deadline');
select is((select concat_ws('|', t.state, t.charged, c.charged, c.uncertain) from pg_temp.trow('$e3') t
  join atum_private.company_turn_calls c on c.reservation = t.id), 'settled|300|300|t', 'an uncharged call costs its ceiling, marked uncertain');
-- Windows end.
update atum_private.company_turns set window_expires_at = clock_timestamp() - interval '1 second' where event = '$e1';
select is(pg_temp.turn('$e1', 'check', 'cap1', pg_temp.chunk('reply', 2, 3, pg_temp.dig('c'))), '{"state": "closed"}'::jsonb, 'a chunk after the window is refused');
select is(pg_temp.shape('$e1'), 'settled|complete|-|settled|-', 'an ended window is complete');
select is(pg_temp.turn('$e1', 'settle', 'cap1', '{"answered": true}'), '{"state": "settled", "publication": "none"}'::jsonb, 'a complete row publishes nothing more');
update atum_private.company_turns set window_expires_at = clock_timestamp() - interval '1 second' where event in ('$e2', '$e3');
select is(atum.company_turns_sweep()->'windowsEnded', '2'::jsonb, 'the sweep completes ended windows');

-- Turn 4: a lost finalizer. The deadline yields exactly one fixed line and no reply chunk is ever allowed.
select is(pg_temp.turn('$e4', 'reserve', 'cap4')->>'state', 'reserved', 'T4 reserve');
select is(pg_temp.mreserve('cap4', 'c1', 200)->>'state', 'reserved', 'T4: one call allocated');
update atum_private.company_turns set expires_at = clock_timestamp() - interval '1 second' where event = '$e4';
select is(pg_temp.mreserve('cap4', 'c2', 100), '{"state": "denied", "reason": "turn_closed"}'::jsonb,
  'a model reserve reaching the row after the ten-minute deadline is refused when the lock is granted');
select is(pg_temp.shape('$e4'), 'closing|notice|interrupted|expired|-', 'a lost finalizer: at the deadline a pending row becomes the interrupted notice');
select is(pg_temp.turn('$e4', 'check', 'cap4', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a'))), '{"state": "closed"}'::jsonb, 'no reply chunk is ever allowed after the deadline');
select is(pg_temp.turn('$e4', 'check', 'cap4', pg_temp.chunk('notice', 0, 1, pg_temp.notice('interrupted'))),
  '{"state": "checked", "thread": "$u1root"}'::jsonb, 'exactly the one fixed interrupted line is allowed');
select is(pg_temp.turn('$e4', 'settle', 'cap4', '{"answered": true}'), '{"state": "settled", "publication": "notice", "noticeKind": "interrupted"}'::jsonb,
  'a late settle cannot turn the notice into a reply');
select is(pg_temp.mcharge('$e4', 'c1', 50)->>'state', 'charged', 'a charge after expiry, inside the call deadline, is accepted');
select is((select state || '|' || charged from pg_temp.trow('$e4')), 'settled|50', 'T4 settles at its usage');

-- Turn 5: answered=false, then a charge after the call deadline.
select is(pg_temp.turn('$e5', 'reserve', 'cap5')->>'state', 'reserved', 'T5 reserve');
select is(pg_temp.mreserve('cap5', 'd1', 100)->>'state', 'reserved', 'T5: one call allocated');
select is(pg_temp.turn('$e5', 'settle', 'cap5', '{"answered": false}'), '{"state": "settled", "publication": "notice", "noticeKind": "interrupted"}'::jsonb,
  'settle without an answer authorizes the interrupted line');
update atum_private.company_turns set call_deadline = clock_timestamp() - interval '1 second' where event = '$e5';
select is(pg_temp.mcharge('$e5', 'd1', 10), '{"state": "denied", "reason": "reservation_closed"}'::jsonb, 'a charge after the call deadline is refused');
select is((select concat_ws('|', t.state, t.charged, c.uncertain) from pg_temp.trow('$e5') t join atum_private.company_turn_calls c on c.reservation = t.id),
  'settled|100|t', 'and the close is completed at the ceiling: an upper bound the company already paid');

-- Turn 6: a pause after settle and a resume before chunk 2 (the S2 pause branch).
create function pg_temp.configure(p_enabled boolean) returns jsonb language sql as $$
  select atum.company_ai_configure(pg_temp.g('d0.owner'), pg_temp.g('d0.company'), jsonb_build_object('schemaVersion', 1,
    'requestId', gen_random_uuid(), 'expectedRevision', (select revision from atum_private.company_ai_agents where agent = pg_temp.g('d0.agent')),
    'enabled', p_enabled)) $$;
select is(pg_temp.turn('$e6', 'reserve', 'cap6')->>'state', 'reserved', 'T6 reserve');
select is(pg_temp.turn('$e6', 'settle', 'cap6', '{"answered": true}')->>'publication', 'reply', 'T6 settle');
select is(pg_temp.shape('$e6'), 'settled|reply|-|settled|-', 'T6: a turn with no model call settles at once, at zero');
select is(pg_temp.turn('$e6', 'check', 'cap6', pg_temp.chunk('reply', 0, 2, pg_temp.dig('a')))->>'state', 'checked', 'T6 chunk 1');
select set_config('u1.revision', (select revision::text || '|' || assignment_epoch::text from atum_private.company_ai_agents where agent = pg_temp.g('d0.agent')), false);
select lives_ok($$select pg_temp.configure(false)$$, 'the S2 pause branch accepts a pause for a serving agent');
select is(pg_temp.shape('$e6'), 'settled|cancelled|-|settled|paused', 'the pause cancels the outstanding window in the same transaction');
select is((select a.enabled::text || '|' || a.state || '|' || (a.revision::text || '|' || a.assignment_epoch::text <> current_setting('u1.revision'))::text
    || '|' || e.state || '|' || (select count(*) from atum_private.company_ai_channel_memberships m where m.agent = a.agent and m.desired)
  from atum_private.company_ai_agents a join atum_private.cloud_enrollments e on e.executor = a.executor where a.agent = pg_temp.g('d0.agent')),
  'false|ready|true|revoked|0', 'pause: disabled, still ready, revision and epoch advanced, enrollment untouched, no channel desired');
select is(pg_temp.state(), 'paused', 'the display state is paused');
select is(pg_temp.err($$select pg_temp.turn('$e6p', 'reserve', 'cap6p')$$), 'matrix_denied', 'a paused agent admits nothing');
select lives_ok($$select pg_temp.configure(true)$$, 'resume');
select is((select string_agg(case when channel = pg_temp.g('d0.channel') then 'default' else 'other' end || '=' || desired::text, ',' order by desired desc)
  from atum_private.company_ai_channel_memberships where agent = pg_temp.g('d0.agent')), 'default=true,other=false',
  'site 4 (pause writer): resume desires the partition channel only');
select is(pg_temp.turn('$e6', 'check', 'cap6', pg_temp.chunk('reply', 1, 2, pg_temp.dig('b'))), '{"state": "closed"}'::jsonb,
  'pause after settle, resume before chunk 2, same placement and generation: chunk 2 is refused');
select is(pg_temp.shape('$e6'), 'settled|cancelled|-|settled|paused', 'and the row is cancelled for good');
select is(pg_temp.turn('$e6', 'settle', 'cap6', '{"answered": true}'), '{"state": "settled", "publication": "none"}'::jsonb, 'a cancelled row publishes nothing');

-- Turn 7: a failed proof at check is a loss of publication authority.
select is(pg_temp.turn('$e7', 'reserve', 'cap7')->>'state', 'reserved', 'T7 reserve');
select is(pg_temp.turn('$e7', 'settle', 'cap7', '{"answered": true}')->>'publication', 'reply', 'T7 settle');
select is(pg_temp.turn('$e7', 'check', 'cap7', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a')), null, false), '{"state": "closed"}'::jsonb,
  'a failed room proof at check answers closed');
select is(pg_temp.shape('$e7'), 'settled|cancelled|-|settled|check_proof_failed', 'and cancels the row');
select is(pg_temp.turn('$e7', 'check', 'cap7', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a'))), '{"state": "closed"}'::jsonb, 'a cancelled row is terminal');

-- Changes that end spending and publication, each observed on its own branch from one open turn (turn 8).
select is(pg_temp.turn('$e8', 'reserve', 'cap8', '{}', pg_temp.g('d0.member'))->>'state', 'reserved', 'T8 reserve (member)');
select is(pg_temp.mreserve('cap8', 'f1', 100)->>'state', 'reserved', 'T8: one call allocated');
create function pg_temp.t8_after(p_setup text) returns text language sql as $$ select pg_temp.probe(p_setup, $q$select pg_temp.shape('$e8')$q$) $$;
select is(pg_temp.t8_after($$update atum_private.company_memberships set state = 'removed' where member = pg_temp.g('d0.member')$$),
  'closing|cancelled|-|membership_revoked|membership_revoked', 'a member removal closes and cancels that member''s turn');
select is(pg_temp.t8_after($$update atum_private.company_memberships set admission_epoch = admission_epoch + 1 where member = pg_temp.g('d0.member')$$),
  'closing|cancelled|-|membership_revoked|membership_revoked', 'a membership epoch change closes and cancels that member''s turn');
select is(pg_temp.t8_after($$update atum_private.company_memberships set admission_epoch = admission_epoch + 1 where member = pg_temp.g('d0.owner')$$),
  'open|pending|-|-|-', 'another member''s epoch change does not touch it');
select is(pg_temp.t8_after($$insert into atum_private.hermes_payer_stops(payer, reason) values (pg_temp.g('d0.company'), 'u1')$$),
  'closing|pending|-|payer_stopped|-', 'a payer stop closes spending only');
select is(pg_temp.t8_after($$update atum_private.company_funding_policy set enabled = false where company = pg_temp.g('d0.company')$$),
  'closing|pending|-|funding_unavailable|-', 'a disabled funding policy closes spending only');
select is(pg_temp.t8_after($$update atum_private.company_s2_policy set shared = false where company = pg_temp.g('d0.company')$$),
  'closing|cancelled|-|cohort_off|cohort_off', 'switching the cohort off closes and cancels');
select is(pg_temp.t8_after($$select atum_private.company_s2_context_advance(pg_temp.g('d0.agent'))$$),
  'closing|cancelled|-|context_epoch|context_epoch', 'a context-epoch advance closes and cancels');
select is(pg_temp.t8_after($$update atum_private.company_ai_agents set state = 'attention' where agent = pg_temp.g('d0.agent')$$),
  'closing|cancelled|-|attention|attention', 'attention closes and cancels');
select is(pg_temp.t8_after($$update atum_private.company_workspaces set retired_at = clock_timestamp() where principal = pg_temp.g('d0.company')$$),
  'closing|cancelled|-|company_retired|company_retired', 'company retirement closes and cancels');
select is(pg_temp.t8_after($$select pg_temp.report(jsonb_build_array(pg_temp.room(), '!extra:company-host.invalid'))$$),
  'closing|cancelled|-|partition_breached|partition_breached', 'a health report with a room outside the partition closes and cancels');
select is(pg_temp.t8_after($$select pg_temp.report(null, '[]', true, clock_timestamp() + interval '1 second')$$),
  'closing|cancelled|-|container_restarted|container_restarted', 'a container start after the turn opened closes and cancels it: the capability died');
select is(pg_temp.t8_after($$select pg_temp.report()$$), 'open|pending|-|-|-', 'a report from the same container leaves the turn open');
select is(pg_temp.t8_after($$select pg_temp.mreserve('cap8', 'f2', 1, 'nhat-thuc')$$), 'closing|pending|-|model_refused|-',
  'a model outside the company alias closes spending for this turn');
select is(pg_temp.probe($$update atum_private.company_ai_agents set enabled = false where agent = pg_temp.g('d0.agent')$$,
  $$select pg_temp.mreserve('cap8', 'f2', 1)::text || '|' || pg_temp.shape('$e8')$$),
  '{"state": "denied", "reason": "turn_closed"}|closing|cancelled|-|paused|paused', 'a direct disable closes and cancels through the trigger');
select is(pg_temp.probe($$update atum_private.agent_runtime set desired = 'stopped' where agent = pg_temp.g('d0.agent')$$,
  $$select pg_temp.mreserve('cap8', 'f2', 1)::text || '|' || pg_temp.shape('$e8')$$),
  '{"state": "denied", "reason": "authority_lost"}|closing|cancelled|-|authority_lost|authority_lost',
  'lost placement authority at a model reserve closes and cancels this turn');
select is(pg_temp.probe(format($$select atum.company_s2_restart_request(%L, %L)$$, pg_temp.g('d0.company'), pg_temp.g('d0.agent')),
  $$select (restart_pending_at is null)::text || '|' || pg_temp.shape('$e8') from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.agent')$$),
  'true|open|pending|-|-|-', 'a restart is never marked while a turn is open');
select is(atum.company_s2_restart_request(pg_temp.g('d0.company'), pg_temp.g('d0.agent')), '{"schemaVersion": 1, "restartPending": false, "reason": "turn_open"}'::jsonb,
  'the restart request names the open turn');
select is(pg_temp.turn('$e8', 'settle', 'cap8', '{"answered": true}', pg_temp.g('d0.member'))->>'publication', 'reply', 'T8 settle');
select is(pg_temp.mcharge('$e8', 'f1', 40)->>'state', 'charged', 'T8 charged; the turn settles');
-- The fenced between-turn restart.
select is(atum.company_s2_restart_request(pg_temp.g('d0.company'), pg_temp.g('d0.agent')), '{"schemaVersion": 1, "restartPending": true}'::jsonb,
  'with no open turn the restart is marked');
select is(pg_temp.shape('$e8'), 'settled|cancelled|-|settled|restart_pending', 'the restart mark cancels outstanding windows: the old process must not publish');
select is(pg_temp.turn('$e9', 'reserve', 'cap9'), '{"state": "busy", "noticeKind": "busy"}'::jsonb, 'reserve answers busy while the restart is pending');
select is(pg_temp.state(), 'preparing', 'state: restart pending is preparing');
select is(pg_temp.report()->'restartPending', 'true'::jsonb, 'a report from the old container does not clear the mark');
select is(pg_temp.report(null, '[]', true, clock_timestamp() + interval '1 second')->'restartPending', 'false'::jsonb, 'the first report from a later start clears it');

-- Refusals that write the one fixed line.
select is(pg_temp.probe($$insert into atum_private.hermes_payer_stops(payer, reason) values (pg_temp.g('d0.company'), 'u1')$$,
  $$select pg_temp.turn('$r1', 'reserve', 'capr1')::text || '|' || pg_temp.shape('$r1')$$),
  '{"state": "payer_stopped", "noticeKind": "unavailable"}|none|notice|unavailable|-|-', 'reserve: payer stopped');
select is(pg_temp.probe($$update atum_private.company_funding_policy set enabled = false where company = pg_temp.g('d0.company')$$,
  $$select pg_temp.turn('$r1', 'reserve', 'capr1')::text$$), '{"state": "policy_refused", "noticeKind": "unavailable"}', 'reserve: funding disabled');
select is(pg_temp.probe($$update atum_private.matrix_model_catalog set active = false where alias = 'nguyet-thuc'$$,
  $$select pg_temp.turn('$r1', 'reserve', 'capr1')::text$$), '{"state": "policy_refused", "noticeKind": "unavailable"}', 'reserve: the model is no longer an allowed alias');
select is(pg_temp.probe($$update atum_private.company_funding_policy set task_limit = 90000000, company_daily_limit_micro_protons = 9000000000,
    requester_daily_limit_micro_protons = 9000000000 where company = pg_temp.g('d0.company')$$,
  $$select pg_temp.turn('$r1', 'reserve', 'capr1')::text || '|' || (select count(*) from atum_private.company_funding_reservations fr
    join atum_private.company_turns t on t.funding_reservation = fr.id where t.event = '$r1')$$),
  '{"state": "insufficient_funds", "noticeKind": "insufficient_funds"}|0', 'reserve: an empty wallet is insufficient_funds, with no reservation');

-- ── Acceptance 5: one cohort total ───────────────────────────────────────────────────────────────────────────
create function pg_temp.used(p_member text) returns bigint language sql as $$
  select requester_used from atum_private.company_funding_usage_0395(pg_temp.g('d0.company'), pg_temp.g(p_member)) $$;
create function pg_temp.company_used() returns bigint language sql as $$
  select company_used from atum_private.company_funding_usage_0395(pg_temp.g('d0.company'), pg_temp.g('d0.owner')) $$;
select is(pg_temp.used('d0.owner'), (select sum(charged)::bigint from atum_private.company_turns where member = pg_temp.g('d0.owner') and admitted) + 200,
  'the shared daily reader counts every settled v2 turn of the requester, with the legacy reservation');
select is(pg_temp.company_used(), (select sum(charged)::bigint from atum_private.company_turns where admitted) + 200,
  'and one company total across legacy and v2');
create function pg_temp.caps(p_company bigint, p_requester bigint) returns text language sql as $$
  select format('update atum_private.company_funding_policy set company_daily_limit_micro_protons = %s, requester_daily_limit_micro_protons = %s
    where company = pg_temp.g(''d0.company'')', p_company, p_requester) $$;
select is(pg_temp.probe(pg_temp.caps(1000000, pg_temp.used('d0.owner') + 1000), $$select pg_temp.turn('$c1', 'reserve', 'capc1')->>'state'$$),
  'reserved', 'the last requester unit admits a v2 turn');
select is(pg_temp.probe(pg_temp.caps(1000000, pg_temp.used('d0.owner') + 999), $$select pg_temp.turn('$c1', 'reserve', 'capc1')::text$$),
  '{"state": "daily_limit", "noticeKind": "daily_limit"}', 'one unit short of the requester cap is daily_limit');
select is(pg_temp.probe(pg_temp.caps(pg_temp.company_used() + 1000, 1000000), $$select pg_temp.turn('$c1', 'reserve', 'capc1')->>'state'$$),
  'reserved', 'the last company unit admits a v2 turn');
select is(pg_temp.probe(pg_temp.caps(pg_temp.company_used() + 999, 1000000), $$select pg_temp.turn('$c1', 'reserve', 'capc1')->>'state'$$),
  'daily_limit', 'one unit short of the company cap is daily_limit');
select is(pg_temp.probe(pg_temp.caps(1000000, pg_temp.used('d0.owner') + 1000) || $$; select pg_temp.legacy_reservation('native_turn', 1000, 'u1-legacy-first')$$,
  $$select pg_temp.turn('$c1', 'reserve', 'capc1')->>'state'$$), 'daily_limit',
  'a reservation no turn owns (the legacy and pilot shape) first, at the last unit: the v2 turn is refused');
select is(pg_temp.probe(pg_temp.caps(1000000, pg_temp.used('d0.owner') + 1000) || $$; select pg_temp.turn('$c1', 'reserve', 'capc1')$$,
  $$select atum_private.company_daily_budget_available(pg_temp.g('d0.company'), pg_temp.g('d0.owner'), 1)::text$$), 'false',
  'v2 turn first, at the last unit: the legacy reader refuses the next legacy reserve');
select is(pg_temp.probe(pg_temp.caps(pg_temp.company_used() + 1000, 1000000) || $$; select pg_temp.turn('$c1', 'reserve', 'capc1')$$,
  $$select atum_private.company_daily_budget_available(pg_temp.g('d0.company'), pg_temp.g('d0.member'), 1)::text$$), 'false',
  'v2 turn first, at the last company unit: legacy growth by another requester is refused');
select is(pg_temp.probe(pg_temp.caps(pg_temp.company_used() + 1000, 1000000) || $$; select pg_temp.turn('$c1', 'reserve', 'capc1'); select pg_temp.turn('$c1', 'settle', 'capc1', '{"answered": true}')$$,
  $$select atum_private.company_daily_budget_available(pg_temp.g('d0.company'), pg_temp.g('d0.member'), 1000)::text$$), 'true',
  'a v2 turn settled at zero gives its ceiling back to the one total');

-- ── Pairs: cutover (acceptance 8, pair rows), binding, reader set and member turns ───────────────────────────
select is(pg_temp.err(format($$select atum.company_runtime_cutover_plan(%L, %L)$$, pg_temp.g('d0.company'), pg_temp.g('d0.pair'))),
  'cutover_not_in_cohort', 'a pair cannot be planned while the pairs switch is off');
insert into atum_private.company_s2_markers(marker) values ('g1');
update atum_private.company_s2_policy set pairs = true where company = pg_temp.g('d0.company');
select is(pg_temp.shape('$e8'), 'settled|cancelled|-|settled|restart_pending', 'switching pairs on does not touch the shared agent''s turns');
select set_config('u1.pair_blockers', (pg_temp.cut('plan', null, 'd0.pair')#>'{inventory,blockers}')::text, false);
select ok(current_setting('u1.pair_blockers')::jsonb @> '["legacy_session_missing", "welcome_unpublished"]'::jsonb
  and not current_setting('u1.pair_blockers')::jsonb ? 'legacy_recovery_lineage_missing',
  'pair plan: needs an owned session and a published greeting; the shared-agent recovery lineage is not asked of a pair');
select is((select kind || '|' || (member = pg_temp.g('d0.member'))::text || '|' || (membership_incarnation is not null)::text
  from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.pair')), 'member|true|true', 'pair plan records the member and the incarnation');
delete from atum_private.agent_routines where agent = pg_temp.g('d0.pair');
delete from atum.assistants where principal = pg_temp.g('d0.pair');
update atum_private.company_private_cos_pairs set greeting_state = 'published' where member = pg_temp.g('d0.member') and company = pg_temp.g('d0.company');
update atum.matrix_executors set state = 'active', session_id = 'U1PAIRSESSION', expires_at = clock_timestamp() + interval '1 hour'
  where id = pg_temp.g('u1.pair_executor');
insert into atum_private.company_ai_session_operations(executor, action, assignment_epoch, home_epoch, store_generation, state, session_id, expires_at)
  values (pg_temp.g('u1.pair_executor'), 'create', 1, 1, 1, 'committed', 'U1PAIRSESSION', clock_timestamp() + interval '1 hour');
select is(pg_temp.cut('plan', null, 'd0.pair')#>'{inventory,blockers}', '[]'::jsonb, 'pair re-plan: no blocker');
select is(pg_temp.prepare('d0.pair')#>'{partition}', jsonb_build_object('channelId', null, 'room', '!d0pair:company-host.invalid'),
  'pair prepare: the partition is the pair room');
insert into atum_private.company_ai_leases(executor, assignment_epoch, home_epoch, holder, token, generation, acquired_at, expires_at)
  values (pg_temp.g('u1.pair_executor'), 1, 1, gen_random_uuid(), repeat('p', 40), 1, clock_timestamp(), clock_timestamp() + interval '5 minutes');
select is(pg_temp.err($$select pg_temp.cut('quiesce', null, 'd0.pair')$$), 'cutover_lease_live', 'a pair''s lease is found through the executor registry');
update atum_private.company_ai_leases set acquired_at = clock_timestamp() - interval '2 minutes', expires_at = clock_timestamp() - interval '1 second'
  where executor = pg_temp.g('u1.pair_executor');
select is(pg_temp.cut('quiesce', null, 'd0.pair')->>'state', 'quiesced', 'pair quiesce');
select is(pg_temp.cut('begin', null, 'd0.pair')->>'state', 'begun', 'pair begin');
select is(pg_temp.cut('legacy_revoking', null, 'd0.pair')->>'state', 'session_revoking', 'pair revocation, step 5a');
create function pg_temp.pair_after_abort() returns text language sql as $$
  select c.state || '|' || coalesce(c.blocked_reason, '-') || '|' || coalesce(c.partition_room, 'none') || '|' || x.state || '|' || x.session_id || '|' ||
      (select row(runtime, state, desired)::text from atum_private.agent_runtime r where r.agent = c.agent) || '|' ||
      (atum.company_private_cos_identity_plan(pg_temp.g('d0.controller'), repeat('c', 64), c.executor,
        jsonb_build_object('schemaVersion', 1, 'membershipIncarnation', c.membership_incarnation))->>'state')
    from atum_private.company_runtime_cutovers c join atum.matrix_executors x on x.id = c.executor where c.agent = pg_temp.g('d0.pair') $$;
select is(pg_temp.probe($$select pg_temp.cut('abort', '{"sessionId":"U1PAIRSESSION","revokeReadbackVerified":true}', 'd0.pair')$$, $$select pg_temp.pair_after_abort()$$),
  'aborted_recovery_needed|-|none|revoked|U1PAIRSESSION|(controller,active,running)|recover',
  'pair abort from session_revoking: the pair''s identity plan answers recover');
select is(pg_temp.cut('legacy_revoked', '{"sessionId":"U1PAIRSESSION","revokeReadbackVerified":true}', 'd0.pair')->>'state', 'session_revoked', 'pair revocation, step 5c');
select is(pg_temp.probe($$select pg_temp.cut('abort', null, 'd0.pair')$$, $$select pg_temp.pair_after_abort()$$),
  'aborted_recovery_needed|-|none|revoked|U1PAIRSESSION|(controller,active,running)|recover',
  'pair abort from session_revoked: the pair''s identity plan answers recover');
select is(pg_temp.cut('finish', pg_temp.fence((select retained_digest from atum_private.company_runtime_cutovers where agent = pg_temp.g('d0.pair'))), 'd0.pair')->>'state',
  'serving', 'pair finish');
select is((select coalesce(session_id, 'none') from atum.matrix_executors where id = pg_temp.g('u1.pair_executor')), 'none',
  'pair finish clears the legacy session id, as the pair teardown completion does');
select pg_temp.issue('d0-pair-runtime', 'd0.pair');
select is(atum.company_s2_health_report('d0-pair-runtime', jsonb_build_object('schemaVersion', 1,
  'healthy', true, 'pluginRevision', 'u1-plugin', 'imageLabel', true,
  'joinedRooms', jsonb_build_array('!d0pair:company-host.invalid'), 'pendingInvites', '[]'::jsonb,
  'containerStartedAt', clock_timestamp() - interval '1 minute'))->>'outsidePartition', 'false',
  'the pair host reports a healthy, single-room generation before admission');
select is(atum.company_host_binding('d0-pair-runtime') - 'generation', current_setting('d0.pair_binding')::jsonb - 'generation',
  'the pair cohort binding carries the predecessor''s authority facts');
-- Actual 0572 erasure relations, independent of the usual pair-retirement and runtime-stop paths.
select is(pg_temp.probe(setup, $$select atum_private.company_runtime_eligible(pg_temp.g('d0.company'),pg_temp.g('d0.pair'))::text
    || '|' || pg_temp.binding_after('', 'd0-pair-runtime')$$), 'false|ERR:matrix_denied',
  'both snapshot and binding deny a still-ready pair with ' || cause)
from (values
  ('an authorized erasure', $$insert into atum_private.company_private_cos_erasure_intents
    (membership_incarnation, company, member, agent, executor, home, placement_revision, home_epoch, object_prefix)
    select b.membership_incarnation,b.company,b.member,b.agent,b.executor,b.home,h.placement_revision,h.home_epoch,
      'v1/'||b.company::text||'/'||b.agent::text||'/'
    from atum_private.company_private_cos_bindings b join atum_private.agent_home_placements h on h.home_id=b.home
    where b.agent=pg_temp.g('d0.pair')$$),
  ('a home tombstone', $$insert into atum_private.agent_home_tombstones
    (home_id,erasure_id,owner_principal,agent_principal,erase_epoch,requested_locations,status)
    select home,gen_random_uuid(),company,agent,1,'[]','pending_offline'
    from atum_private.company_private_cos_bindings where agent=pg_temp.g('d0.pair')$$)
) cases(cause,setup);
select is(pg_temp.binding_after($$update atum_private.company_ai_agents set enabled = false where agent = pg_temp.g('d0.agent')$$, 'd0-pair-runtime'),
  'ERR:matrix_denied', 'a pause of the shared agent stops the pair too');
select is(pg_temp.binding_after($$update atum_private.company_s2_policy set pairs = false where company = pg_temp.g('d0.company')$$, 'd0-pair-runtime'),
  'ERR:matrix_denied', 'the pairs switch off stops the pair');
select is(pg_temp.binding_after($$update atum_private.company_s2_policy set pairs = false where company = pg_temp.g('d0.company')$$),
  current_setting('d0.agent'), 'and leaves the shared agent serving');
select is(pg_temp.binding_after($$update atum_private.company_memberships set admission_epoch = admission_epoch + 1 where member = pg_temp.g('d0.member')$$, 'd0-pair-runtime'),
  'ERR:matrix_denied', 'a changed membership epoch stops the pair');
select is((select a->>'companyRole' || '|' || (a->>'audienceUserId') || '|' || (a->>'ownerRoom') || '|' || (a#>>'{homeIdentity,membershipIncarnation}' is not null)::text
  from (select atum.agent_runtime_host_account(r.computer, r.incarnation, current_setting('u1.host_digest'), r.owner, r.agent, r.generation) a
    from atum_private.agent_runtime r where r.agent = pg_temp.g('d0.pair')) v),
  'member-pair|@d0member:company-host.invalid|!d0pair:company-host.invalid|true', 'pair projection: member-pair, its one human, its room, its incarnation');
select is(atum.agent_runtime_matrix_session('d0-pair-runtime') - 'generation' - 'computer' - 'incarnation',
  jsonb_build_object('companyRole', 'member-pair', 'owner', pg_temp.g('d0.company'), 'agent', pg_temp.g('d0.pair'), 'masUser', 'D0PAIR',
    'deviceId', 'ATUM_HERMES_' || replace(current_setting('d0.pair'), '-', ''),
    'membershipIncarnation', current_setting('d0.pair_binding')::jsonb->>'membershipIncarnation'), 'pair Matrix session');
select is(atum.company_turn_readers('d0-pair-runtime', '!d0pair:company-host.invalid') - 'pairState', jsonb_build_object('schemaVersion', 1,
    'audience', 'member', 'room', '!d0pair:company-host.invalid', 'agentUserId', '@d0pair:company-host.invalid',
    'memberUserId', '@d0member:company-host.invalid', 'historyVisibility', 'joined', 'joinRule', 'invite', 'roomType', 'io.atum.assistant'),
  'pair readers: exactly the agent and its one member, invite-only, joined history');
select is((atum.company_turn_readers('d0-pair-runtime', '!d0pair:company-host.invalid')->'pairState') - 'attemptId', jsonb_build_object('v', 1,
    'classification', 'company_private_cos', 'companyId', pg_temp.g('d0.company'),
    'membershipIncarnation', current_setting('d0.pair_binding')::jsonb->>'membershipIncarnation', 'executorId', pg_temp.g('u1.pair_executor')),
  'pair readers: the incarnation marker Shell must find in the room');
create function pg_temp.pturn(p_event text, p_phase text, p_cap text, p_more jsonb default '{}', p_source jsonb default null) returns jsonb
language sql as $$
  select atum.company_turn('d0-pair-runtime', '!d0pair:company-host.invalid', p_event, coalesce(p_source, pg_temp.psrc()), p_phase,
    jsonb_build_object('capabilityDigest', pg_temp.dig(p_cap)) || p_more) $$;
select is(pg_temp.err($$select pg_temp.pturn('$p0', 'reserve', 'capp0', '{}', pg_temp.psrc(false))$$), 'matrix_denied',
  'pair reserve: a failed live proof (third member, extra invitee, wrong marker, join rule or history off plan) is refused');
select is(pg_temp.err(format($$select pg_temp.pturn('$p0', 'reserve', 'capp0', '{}', %L)$$,
  pg_temp.psrc() || jsonb_build_object('memberPrincipal', pg_temp.g('d0.owner')))), 'matrix_denied', 'pair reserve: anyone but the pair''s member is refused');
select is(pg_temp.err(format($$select atum.company_turn('d0-pair-runtime', %L, '$p0', %L, 'reserve', %L)$$, pg_temp.room(), pg_temp.psrc(),
  jsonb_build_object('capabilityDigest', pg_temp.dig('capp0')))), 'matrix_denied', 'pair reserve: the company room is not the pair''s partition');
select is(pg_temp.err(format($$select pg_temp.pturn('$p0', 'reserve', 'capp0', '{}', %L)$$, pg_temp.csrc(pg_temp.g('d0.member')))), 'matrix_denied',
  'pair reserve: a channel-shaped proof is refused');
-- The pair allowance unit (the legacy private path's rule), then a turn.
select is(pg_temp.probe(format($$insert into atum_private.company_private_cos_allowances(company, member, allowance_micro_protons, updated_by)
    values (%L, %L, %s, %L)$$, pg_temp.g('d0.company'), pg_temp.g('d0.member'), pg_temp.used('d0.member') + 999, pg_temp.g('d0.owner')),
  $$select pg_temp.pturn('$p0', 'reserve', 'capp0')::text$$), '{"state": "daily_limit", "noticeKind": "daily_limit"}', 'one unit short of the pair allowance is daily_limit');
select is(pg_temp.probe(format($$insert into atum_private.company_private_cos_allowances(company, member, allowance_micro_protons, updated_by)
    values (%L, %L, %s, %L)$$, pg_temp.g('d0.company'), pg_temp.g('d0.member'), pg_temp.used('d0.member') + 1000, pg_temp.g('d0.owner')),
  $$select pg_temp.pturn('$p0', 'reserve', 'capp0')::text$$), '{"state": "reserved"}', 'the last pair-allowance unit admits the turn');
select is(pg_temp.pturn('$p1', 'reserve', 'capp1'), '{"state": "reserved"}'::jsonb, 'pair reserve: reserved, with no thread');
select is((select audience || '|' || (proof ? 'membershipIncarnation')::text from pg_temp.trow('$p1')), 'member|true', 'the pair turn stores its incarnation proof');
select is(pg_temp.turn('$e10', 'reserve', 'cap10')->>'state', 'reserved', 'the pair''s open turn does not make the shared agent busy');
-- Match 0395: the pair requires exactly 30 days between retirement and purge.
select is(pg_temp.probe($$update atum_private.company_private_cos_pairs set state = 'retired', retired_at = statement_timestamp(), purge_at = statement_timestamp() + interval '30 days'
    where member = pg_temp.g('d0.member') and company = pg_temp.g('d0.company')$$, $$select pg_temp.shape('$p1') || '/' || pg_temp.shape('$e10')$$),
  'closing|cancelled|-|pair_retired|pair_retired/open|pending|-|-|-', 'retiring the pair closes and cancels the pair''s turn only');
select is(pg_temp.probe($$update atum_private.company_ai_agents set enabled = false where agent = pg_temp.g('d0.agent')$$,
  $$select pg_temp.shape('$p1') || '/' || pg_temp.shape('$e10')$$),
  'closing|cancelled|-|paused|paused/closing|cancelled|-|paused|paused', 'a pause closes and cancels the shared agent''s and every pair''s turn');
select is(pg_temp.pturn('$p1', 'settle', 'capp1', '{"answered": true}'), '{"state": "settled", "publication": "reply"}'::jsonb, 'pair settle');
select is(pg_temp.pturn('$p1', 'check', 'capp1', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a'))), '{"state": "checked"}'::jsonb, 'pair chunk: checked, no thread');
select is(pg_temp.pturn('$p1', 'check', 'capp1', pg_temp.chunk('reply', 0, 1, pg_temp.dig('a')), pg_temp.psrc(false)), '{"state": "closed"}'::jsonb,
  'pair chunk: a failed pair-room proof cancels');
select is(pg_temp.shape('$p1'), 'settled|cancelled|-|settled|check_proof_failed', 'the pair row is cancelled');
select is(pg_temp.turn('$e10', 'settle', 'cap10', '{"answered": false}')->>'noticeKind', 'interrupted', 'T10 settled');

-- ── The Friends engine stays off for company agents ──────────────────────────────────────────────────────────
select is(pg_temp.err(format($$insert into atum_private.audience_state(owner, agent) values (%L, %L)$$, pg_temp.g('d0.company'), pg_temp.g('d0.agent'))),
  'matrix_denied', 'Friends: audience state is refused for a cut-over agent');
select is(pg_temp.err(format($$insert into atum_private.guest_contacts(owner, agent, mxid, room, monthly_micro_usd) values (%L, %L, '@guest:x.invalid', '!g:x.invalid', 1)$$,
  pg_temp.g('d0.company'), pg_temp.g('d0.pair'))), 'matrix_denied', 'Friends: a guest contact is refused for a cut-over pair');
select is(pg_temp.err(format($$insert into atum_private.agent_public_access(agent, owner) values (%L, %L)$$, pg_temp.g('d0.agent'), pg_temp.g('d0.company'))),
  'matrix_denied', 'Friends: public access is refused for a cut-over agent');
select isnt(pg_temp.err(format($$insert into atum_private.agent_public_access(agent, owner) values (%L, %L)$$, gen_random_uuid(), pg_temp.g('d0.owner'))),
  'matrix_denied', 'Friends: an owner with no cutover row is not refused by this trigger');

-- ── Final invariants ─────────────────────────────────────────────────────────────────────────────────────────
select is((select count(*)::int from atum_private.company_turns where state in ('open', 'closing')), 0, 'every admitted turn of the suite reached settlement');
select is((select count(*)::int from atum_private.company_turns t join ledger.holds h on h.id = t.hold where h.state <> 'settled' or h.charged <> t.charged), 0,
  'every turn hold was settled exactly at the turn''s charged amount');
select is((pg_temp.wallet()->>'held')::bigint, 0::bigint, 'the company wallet holds nothing');
select is((pg_temp.wallet()->>'available')::bigint, current_setting('u1.available')::bigint - (select sum(charged)::bigint from atum_private.company_turns where admitted),
  'the wallet paid exactly the charged usage of the turns: no double charge, no leak');
select is((select count(*)::int from atum_private.company_turns where not admitted and (hold is not null or state is not null or disposition = 'reply')), 0,
  'no refused row ever held money or authorized a reply');

select * from finish();
rollback;
